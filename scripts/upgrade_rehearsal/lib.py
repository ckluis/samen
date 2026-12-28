"""Helpers of the upgrade rehearsal (scripts/upgrade_rehearsal.sh): the source trees, a throwaway Postgres with TLS, a packaged
release and its environment, a browser, and the checks whose answer decides the rehearsal."""
import glob
import html.parser
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PASSWORD = secrets.token_urlsafe(24)
SECRET = secrets.token_hex(48)


class Fail(Exception):
    pass


# ── the checks ──────────────────────────────────────────────────────────────────────────────────────────────────────

def check(what, ok, seen=""):
    """A rehearsal ends at the first thing that is not as the guide says."""
    if not ok:
        raise Fail("%s: NOT so. Seen: %s" % (what, str(seen)[-3000:]))
    print("  ok  " + what, flush=True)


def lost(before, after):
    """The tables that hold fewer rows than before, or are gone. The row of `oban_peers` does not count: it says which running release
    leads the queue, and goes with a release that stops."""
    return {t: (n, after.get(t)) for t, n in before.items() if t != "oban_peers" and after.get(t, 0) < n}


def chain_intact(answer):
    """`Samen.AuditChain.verify_all/0`, printed: it verified at least one organisation and none failed."""
    n = re.search(r"\bverified: (\d+)", answer)
    return bool(n) and int(n.group(1)) > 0 and re.search(r"\bfailed: \[\]", answer) is not None


def confirmed(text, command):
    """The line a dry run prints to be run next: its arguments, or None. A command that offers none has nothing to do."""
    m = re.search(command + r"\((\[[^\]]*\"--(?:count|set)[^\]]*\])\)", text.replace('\\"', '"'))
    return m.group(1) if m else None


def replace(text, old, new, where="", n=1):
    """An edit of a step. The text it changes has to be there: a step that finds nothing is a wrong guide or a stale rehearsal."""
    if old not in text:
        raise Fail("%s: %r is not there" % (where, old[:90]))
    return text.replace(old, new, n)


def headings(guide, groups="ABCD"):
    return re.findall(r"^### ([%s]\d+)\." % groups, guide, re.M)


def uncovered(guide, done, not_here):
    """(steps of the guide that the rehearsal neither does nor names with a reason, names the guide does not have)."""
    have, known = headings(guide), set(done) | set(not_here)
    return [s for s in have if s not in known], sorted(known - set(have))


def statement(guide, step, starts, names):
    """An SQL statement of a step as the guide prints it, with the app's names in place of the guide's."""
    m = re.search(r"^### %s\. .*?(?=^##)" % step, guide + "\n##", re.M | re.S)
    found = re.search(r"^ *(%s.*?);$(?=\n *```|\n\n)" % re.escape(starts), m.group(0), re.M | re.S) if m else None
    if not found:
        raise Fail("step %s of the guide has no statement that starts with %r" % (step, starts))
    text = found.group(1)
    for old, new in names.items():
        text = replace(text, old, new, "the statement of step " + step, -1)
    return text


def release_lines(guide, step, name, names):
    """The arguments of each `<App>.Release.<name>([...])` line of a step, in the guide's order, with the app's names in place of the guide's."""
    m = re.search(r"^### %s\. .*?(?=^##)" % step, guide + "\n##", re.M | re.S)
    found = re.findall(r"^ *bin/<app> eval '<App>\.Release\.%s\((\[.*\])\)'$" % name, m.group(0), re.M) if m else []
    if not found:
        raise Fail("step %s of the guide has no line that runs %s" % (step, name))
    for old, new in names.items():
        found = [replace(line, old, new, "a line of step " + step, -1) for line in found]
    return found


def the_guide(start="0.1.0"):
    with open("%s/docs/upgrade/from-v%s.md" % (ROOT, start), encoding="utf-8") as f:
        return f.read()


# ── processes and trees ─────────────────────────────────────────────────────────────────────────────────────────────

def sh(cmd, cwd=None, env=None, check=True, inp=None):
    e = dict(os.environ)
    for k, v in (env or {}).items():
        if v is None:
            e.pop(k, None)
        else:
            e[k] = v
    r = subprocess.run(cmd, cwd=cwd, env=e, input=inp, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, shell=isinstance(cmd, str))
    if check and r.returncode:
        raise Fail("%s\nexit %s\n%s" % (cmd, r.returncode, r.stdout[-6000:]))
    return r.returncode, r.stdout


def archive(rev, to):
    """The tree of a commit. The history must hold it: a shallow clone is not enough."""
    if subprocess.run(["git", "-C", ROOT, "cat-file", "-e", rev + "^{commit}"], capture_output=True).returncode:
        raise Fail("the commit %s is not in this clone; fetch the full history and the tags" % rev)
    os.makedirs(to)
    sh('git -C "%s" archive %s | tar -x -C "%s"' % (ROOT, rev, to))


# The first guide ends at 0.9.0. Until that tag is there, its tree is this commit: the last one with the engines and the commands of 0.9.0.
BEFORE_THE_TAG = "39140b9c6f2cba3acaf06cbddff0b685570338a2"


def nine():
    tag = subprocess.run(["git", "-C", ROOT, "cat-file", "-e", "v0.9.0^{commit}"], capture_output=True).returncode == 0
    return "v0.9.0" if tag else BEFORE_THE_TAG


def working_tree(to):
    """This tree as it is now, uncommitted files included. The rehearsal reserves names in its registry, never in ours."""
    for f in subprocess.run(["git", "-C", ROOT, "ls-files", "-z", "-co", "--exclude-standard"], capture_output=True, text=True, check=True).stdout.split("\0"):
        if f and os.path.isfile(os.path.join(ROOT, f)):
            os.makedirs(os.path.dirname(os.path.join(to, f)), exist_ok=True)
            shutil.copy2(os.path.join(ROOT, f), os.path.join(to, f))


def reserve(tree, host, rows, app=None):
    """New names, each through the allocator, one `mix` for all of them: into the file of `app`, or into the tree's own (a tree from before D85)."""
    where = ["--app-dir", app.path] if app else ["--host", host]
    call = 'for {abbrev, owner} <- [%s], do: Mix.Task.rerun("samen.abbrev.reserve", ["%s", "%s", "--abbrev", abbrev, "--owner", owner])'
    out = sh(["mix", "run", "--no-start", "-e", call % (", ".join('{"%s", "%s"}' % r for r in rows.items()), *where)], cwd=tree + "/samen_core", env=NO_LANE)[1]
    with open((app.path if app else tree + "/samen_core") + "/priv/abbrev_registry.json", encoding="utf-8") as f:
        have = json.load(f)
    have = have["abbrevs"] if app else have["hosts"].get(host, {})
    check("every new name is reserved", not {a for a, o in rows.items() if have.get(a) != o}, out)


def own_registry(tree, old, app):
    """D85, done as A4: the app's names out of the registry of the `old` tree, into a file of the app; the new tree's file stays as it is."""
    shared, own = tree + "/samen_core/priv/abbrev_registry.json", app.path + "/priv/abbrev_registry.json"
    with open(shared, "rb") as f:
        before = f.read()
    out = sh(["mix", "samen.abbrev.extract", "--from", old + "/samen_core/priv/abbrev_registry.json", "--owner", app.module, "--app-dir", app.path], cwd=tree + "/samen_core", env=NO_LANE)[1]
    app.sub("config/config.exs", "import Config\n", 'import Config\n\nconfig :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)\n')
    with open(old + "/samen_core/priv/abbrev_registry.json", encoding="utf-8") as f:
        want = json.load(f)["hosts"][app.name]
    with open(own, encoding="utf-8") as f:
        have = json.load(f)
    check("the app has its names, and no other", have["app"] == app.name and have["abbrevs"] == want, out)
    with open(shared, "rb") as f:
        check("the framework's registry is as it was", f.read() == before)


NO_LANE = {"MIX_ENV": "dev", "SAMEN_TEST_DB_SUFFIX": None, "SAMEN_LANES": None}


class App:
    """The source of an app: the edits of the steps."""

    def __init__(self, path, name):
        self.path, self.name, self.module = path, name, name.capitalize()

    def read(self, p):
        with open(os.path.join(self.path, p), encoding="utf-8") as f:
            return f.read()

    def write(self, p, text):
        os.makedirs(os.path.dirname(os.path.join(self.path, p)), exist_ok=True)
        with open(os.path.join(self.path, p), "w", encoding="utf-8") as f:
            f.write(text)

    def sub(self, p, old, new, n=1):
        self.write(p, replace(self.read(p), old, new, p, n))

    def append(self, p, text):
        self.write(p, self.read(p).rstrip("\n") + "\n\n" + text)

    def between(self, p, start, end):
        s = self.read(p)
        i = replace(s, start, start, p) and s.index(start)
        return s[i:s.index(end, i)]

    def remove(self, p):
        os.remove(os.path.join(self.path, p))

    def migration(self, stamp, name, up, down, use="Ecto.Migration", attrs=""):
        module = "".join(x.capitalize() for x in name.split("_"))
        self.write("priv/repo/migrations/%s_%s.exs" % (stamp, name), "defmodule %s.Repo.Migrations.%s do\n  use %s\n%s\n  def up do\n    %s\n  end\n\n  def down do\n    %s\n  end\nend\n" % (self.module, module, use, attrs, up, down))

    def release(self, to=None):
        sh("mix deps.get --only prod && mix compile --warnings-as-errors && mix release --overwrite%s" % (" --path '%s'" % to if to else ""), cwd=self.path, env={**NO_LANE, "MIX_ENV": "prod"})
        return to or "%s/_build/prod/rel/%s" % (self.path, self.name)


# ── Postgres ────────────────────────────────────────────────────────────────────────────────────────────────────────

def pgbin(name):
    d = subprocess.run(["pg_config", "--bindir"], capture_output=True, text=True).stdout.strip() if shutil.which("pg_config") else ""
    for p in [os.path.join(d, name)] + sorted(glob.glob("/usr/lib/postgresql/*/bin/" + name), reverse=True) + [shutil.which(name) or ""]:
        if p and os.path.exists(p):
            return p
    raise Fail("%s was not found: the rehearsal needs the Postgres server programs and pgvector" % name)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Cluster:
    """A Postgres of its own with a certificate of its own CA, as a production database has."""

    def __init__(self, d):
        self.d, self.data, self.ca, self.port = d, d + "/data", d + "/ca.pem", free_port()
        self.user = os.environ.get("USER") or sh("id -un")[1].strip()
        os.makedirs(d)
        with open(d + "/ext.cnf", "w") as f:
            f.write("subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\n")
        for c in ["req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 9 -subj /CN=rehearsal-ca -addext basicConstraints=critical,CA:TRUE",
                  "req -newkey rsa:2048 -nodes -keyout key.pem -out csr.pem -subj /CN=localhost",
                  "x509 -req -in csr.pem -CA ca.pem -CAkey ca.key -CAcreateserial -out cert.pem -days 9 -extfile ext.cnf"]:
            sh("openssl " + c, cwd=d)
        os.chmod(d + "/key.pem", 0o600)
        sh([pgbin("initdb"), "-D", self.data, "-U", self.user, "--auth=trust", "-E", "UTF8", "--no-locale"])
        with open(self.data + "/postgresql.conf", "a") as f:
            f.write("\nlisten_addresses='localhost'\nport=%d\nunix_socket_directories=''\nssl=on\nssl_cert_file='%s/cert.pem'\nssl_key_file='%s/key.pem'\nfsync=off\nmax_connections=120\n" % (self.port, d, d))
        # its output goes to a file of its own: a pipe would stay open for as long as the server runs
        subprocess.run([pgbin("pg_ctl"), "start", "-w", "-D", self.data, "-l", d + "/pg.log"], env={**os.environ, "LC_ALL": "C"}, stdout=subprocess.DEVNULL, check=True)

    def stop(self):
        sh([pgbin("pg_ctl"), "stop", "-m", "fast", "-w", "-D", self.data], check=False)

    def args(self, db):
        return ["-h", "localhost", "-p", str(self.port), "-U", self.user, "-d", db]

    def sql(self, db, q):
        return sh([pgbin("psql")] + self.args(db) + ["-v", "ON_ERROR_STOP=1", "-AtF|", "-c", q])[1].strip()

    def rows(self, db, q):
        return [line.split("|") for line in self.sql(db, q).splitlines() if line]

    def create(self, db, template=None):
        self.drop(db)
        self.sql("postgres", 'create database "%s"%s' % (db, ' template "%s"' % template if template else ""))

    def drop(self, db):
        self.sql("postgres", 'drop database if exists "%s" with (force)' % db)

    def backup(self, db, to):
        sh([pgbin("pg_dump"), "-Fc", "-f", to] + self.args(db))

    def restore(self, db, source):
        self.create(db)
        sh([pgbin("pg_restore"), "--no-owner"] + self.args(db) + [source])

    def url(self, db):
        return "postgres://%s@localhost:%d/%s" % (self.user, self.port, db)

    def counts(self, db):
        tables = [t for t, in self.rows(db, "select tablename from pg_tables where schemaname='public'")]
        return {t: int(n) for t, n in self.rows(db, " union all ".join("select '%s', count(*) from \"%s\"" % (t, t) for t in tables))}


# ── a browser ───────────────────────────────────────────────────────────────────────────────────────────────────────

class Forms(html.parser.HTMLParser):
    """The forms of a page: id, action, and the fields they send."""

    def __init__(self, page):
        super().__init__()
        self.all, self.f = [], None
        self.feed(page)

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "form":
            self.f = {"id": a.get("id"), "action": a.get("action"), "fields": {}}
            self.all.append(self.f)
        elif tag in ("input", "select", "textarea") and self.f is not None and a.get("name") and a.get("type") not in ("submit", "checkbox"):
            self.f["fields"][a["name"]] = a.get("value") or ""

    def handle_endtag(self, tag):
        if tag == "form":
            self.f = None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a):
        return None


class Web:
    """A browser with its own cookies. It says that it came over TLS, as a proxy in front of the app does."""

    def __init__(self, base, cookies=None):
        self.base, self.cookies = base, dict(cookies or {})

    def req(self, method, path, form=None, headers=None):
        h = {"x-forwarded-proto": "https", **(headers or {})}
        if self.cookies:
            h["cookie"] = "; ".join("%s=%s" % kv for kv in self.cookies.items())
        data = urllib.parse.urlencode(form).encode() if form is not None else None
        r = urllib.request.Request(self.base + path, data=data, method=method, headers=h)
        try:
            x = urllib.request.build_opener(NoRedirect).open(r, timeout=60)
        except urllib.error.HTTPError as e:
            x = e
        for c in x.headers.get_all("set-cookie") or []:
            k, v = c.split(";")[0].split("=", 1)
            if v and "max-age=0" not in c.lower():
                self.cookies[k] = v
            else:
                self.cookies.pop(k, None)
        return x.code, {k.lower(): v for k, v in x.headers.items()}, x.read().decode("utf-8", "replace")

    def get(self, path, **headers):
        return self.req("GET", path, headers=headers)

    def open(self, path):
        """Follows up to four redirects. A page that is not a 200 is a failure, and so is the sign-in page in place of another."""
        asked = path
        for _ in range(5):
            c, h, b = self.get(path)
            if c not in (301, 302, 303):
                break
            path = h["location"].replace(self.base, "")
        if c != 200 or (path.startswith("/login") and not asked.startswith("/login")):
            raise Fail("GET %s ended at %s with %s: %s" % (asked, path, c, b[:300]))
        return b

    def submit(self, page, form_id, values=None, action=None):
        forms = Forms(page).all
        for f in forms:
            if f["id"] == form_id:
                return self.req("POST", action or f["action"], form={**f["fields"], **(values or {})})
        raise Fail("no form %s on the page (forms: %s)" % (form_id, [f["id"] for f in forms]))

    def login(self, email, password=PASSWORD):
        c, h, _ = self.submit(self.open("/login"), "login-form", {"login[email]": email, "login[password]": password}, "/login")
        if c != 302 or h.get("location", "").startswith("/login"):
            raise Fail("sign-in answered %s %s" % (c, h.get("location")))
        return self


# ── a release ───────────────────────────────────────────────────────────────────────────────────────────────────────

class Release:
    """One built release and the production environment it runs in."""

    def __init__(self, root, app, env, tmp):
        self.app, self.module, self.port = app, app.capitalize(), free_port()
        self.bin, self.log, self.p, self.base = "%s/bin/%s" % (root, app), tmp + "/app.log", None, "http://localhost:%d" % self.port
        os.makedirs(tmp, exist_ok=True)
        # two releases of one app on one machine need two node names; the packaged env.sh names one
        for f in glob.glob(root + "/releases/*/env.sh"):
            with open(f, encoding="utf-8") as h:
                text = h.read()
            with open(f, "w", encoding="utf-8") as h:
                h.write(re.sub(r"(?m)^export RELEASE_NODE=.*$", 'export RELEASE_NODE="%s_%d@127.0.0.1"' % (app, self.port), text))
        self.env = {"PORT": str(self.port), "TMPDIR": tmp, "MIX_ENV": None, "SAMEN_TEST_DB_SUFFIX": None, "SAMEN_LANES": None, **env}

    def start(self, wait=90):
        e = {k: v for k, v in {**os.environ, **self.env}.items() if v is not None}
        with open(self.log, "a") as log:
            self.p = subprocess.Popen([self.bin, "start"], env=e, stdout=log, stderr=subprocess.STDOUT)
        for _ in range(wait * 5):
            if self.p.poll() is not None:
                raise Fail("%s did not start (exit %s)\n%s" % (self.bin, self.p.returncode, self.said()))
            try:
                if Web(self.base).get("/healthz")[0] == 200:
                    return self
            except OSError:
                pass
            time.sleep(0.2)
        raise Fail("%s did not answer in %s s\n%s" % (self.bin, wait, self.said()))

    def refuses(self, wait=60):
        """The start ends by itself with an error. The check of the key store runs after the tree has started, so an answer before it says nothing."""
        try:
            self.start(wait)
            code = self.p.wait(wait)
        except subprocess.TimeoutExpired:
            self.stop()
            raise Fail("%s started and went on running\n%s" % (self.bin, self.said()))
        except Fail as e:
            if "did not start" not in str(e):
                raise
            code = self.p.returncode
        self.p = None
        return code != 0

    def said(self):
        with open(self.log, encoding="utf-8", errors="replace") as f:
            return f.read()[-5000:]

    def stop(self):
        if self.p and self.p.poll() is None:
            sh([self.bin, "stop"], env=self.env, check=False)
            try:
                self.p.wait(60)
            except subprocess.TimeoutExpired:
                self.p.kill()
                self.p.wait()
        self.p = None

    def eval(self, expr, check=True, inp=None):
        return sh([self.bin, "eval", expr], env=self.env, check=check, inp=inp)[1]

    def command(self, name, args, check=True, inp=None):
        """`bin/<app> eval '<App>.Release.<name>(<args>)'`. `args` is the text of a list."""
        return self.eval("%s.Release.%s(%s)" % (self.module, name, args), check, inp)

    def with_repo(self, expr, check=True):
        return self.eval("Application.load(:%s); Ecto.Migrator.with_repo(%s.Repo, fn repo -> _ = repo; %s end)" % (self.app, self.module, expr), check)

    def rpc(self, expr, check=True):
        return sh([self.bin, "rpc", expr], env=self.env, check=check)[1].strip()

    def chain(self):
        return self.rpc("IO.inspect(Samen.AuditChain.verify_all())")


SCHEMA_STATUS = "Samen.Schema.Status.dry_run(repo) |> Samen.Schema.Status.format() |> Enum.each(&IO.puts/1)"


class Visitor(threading.Thread):
    """Somebody who uses the app the whole time. A call that no release answers is a moment the site is down."""

    def __init__(self, releases, path, headers):
        super().__init__(daemon=True)
        self.releases, self.path, self.headers, self.going, self.calls, self.missed = releases, path, headers, True, 0, 0
        self.start()

    def run(self):
        while self.going:
            answered = False
            for r in self.releases:
                try:
                    answered = answered or Web(r.base).get(self.path, **self.headers)[0] == 200
                except OSError:
                    pass
            self.calls += 1
            self.missed += not answered
            time.sleep(0.1)

    def leave(self):
        self.going = False
        self.join(90)
        return self.calls > 0 and self.missed == 0


class Clock:
    """What each phase took, for the report at the end."""

    def __init__(self):
        self.phases = []

    def __call__(self, name, fn, down=False):
        print("==> " + name, flush=True)
        t = time.time()
        r = fn()
        self.phases.append((name, time.time() - t, down))
        print("  %.1f s" % self.phases[-1][1], flush=True)
        return r

    def report(self):
        for name, s, down in self.phases:
            print("UPGRADE REHEARSAL: %7.1f s  %-4s  %s" % (s, "down" if down else "", name))
        print("UPGRADE REHEARSAL: %7.1f s  the site was down" % sum(s for _, s, down in self.phases if down))
