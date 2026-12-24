#!/usr/bin/env python3
"""The container drill of the key store: the commands an operator copies from the documentation, run on Linux.

Called by scripts/kms_container_drill.sh with the Docker build context of a freshly generated `--deploy` app
(samen_core/priv/gen_kms_drill_app.exs). It

  1. reads the commands between the `<!-- drill:kms-container:<name> begin/end -->` markers of
     docs/upgrade/from-v0.1.0.md and of the generated app's docs/runbooks/deploy.md; after the placeholders are filled in,
     the two documents must give byte-identical commands;
  2. builds the generated Dockerfile and starts a throwaway Postgres (TLS, no published port);
  3. runs the documented commands as they are written, and checks what each one says it does;
  4. runs the copy-in once more WITHOUT its owner change: the key directory check must then refuse. A drill that passes
     whatever the commands do proves nothing.

The key directories are Docker volumes of this run and hold throwaway keys. The generated passwords, the endpoint secret and
the key material are never printed. Every container, volume and image of the run carries its own prefix and is removed at the end.

`--check-docs GUIDE RUNBOOK APP MODULE PORT` does part 1 alone (no Docker).
"""
import http.client
import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

BLOCKS = ("prepare", "create", "copy-in", "check", "start", "export", "new-release", "accounts", "bind")
# the image of the CI service container, from the same mirror
POSTGRES = "mirror.gcr.io/pgvector/pgvector:0.8.0-pg16@sha256:a132765ec351c65111b5b675928a3a0515a466a40f97277329db8b8209ad8bc9"
BUILDKIT = "moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c"
KEY_DIR = "/keys"
APP_UID = 65534
FOREIGN_UID = 4321
READY_SECONDS = 90
PLACEHOLDER = re.compile(r"<(?!%)/?[A-Za-z][A-Za-z_-]*>")


class DrillError(Exception):
    pass


# --- the documents ----------------------------------------------------------------------------------------------------

def extract_blocks(text, source):
    """{name: [command, ...]} of the marked blocks. Every known block exactly once, nothing else between the markers."""
    out = {}
    marker = re.compile(r"^<!-- drill:kms-container:([a-z-]+) (begin|end) -->$")
    name, lines = None, []
    for number, line in enumerate(text.split("\n"), 1):
        m = marker.match(line)
        if "drill:kms-container" in line and not m:
            raise DrillError("%s:%d: a malformed drill marker" % (source, number))
        if not m:
            if name is not None:
                lines.append((number, line))
            continue
        block, edge = m.groups()
        if edge == "begin":
            if name is not None or block in out:
                raise DrillError("%s:%d: block %s begins twice or inside another" % (source, number, block))
            name, lines = block, []
            continue
        if name != block:
            raise DrillError("%s:%d: block %s ends without its begin" % (source, number, block))
        commands = []
        for at, content in lines:
            if content == "":
                continue
            if not content.startswith("    ") or content[4:5] in ("", " "):
                raise DrillError("%s:%d: only commands indented by four spaces stand between the markers" % (source, at))
            commands.append(content[4:])
        if not commands:
            raise DrillError("%s:%d: block %s holds no command" % (source, number, block))
        out[block], name = commands, None
    if name is not None:
        raise DrillError("%s: block %s has no end marker" % (source, name))
    if sorted(out) != sorted(BLOCKS):
        raise DrillError("%s: the marked blocks are %s, expected %s" % (source, sorted(out), sorted(BLOCKS)))
    return out


def names(blocks, app, module, port):
    """The app's names filled in (the generated runbook already has them); every other placeholder is kept."""
    fill = {"<app>": app, "<App>": module, "<port>": str(port)}
    return {k: [substitute(line, fill, partial=True) for line in v] for k, v in blocks.items()}


def substitute(line, values, partial=False):
    out = PLACEHOLDER.sub(lambda m: values.get(m.group(0), m.group(0)), line)
    if not partial and PLACEHOLDER.search(out):
        raise DrillError("a placeholder of the documented command has no value in the drill: %s" % line)
    return out


def documented(guide, runbook, app, module, port):
    with open(guide, encoding="utf-8") as f:
        g = names(extract_blocks(f.read(), "the upgrade guide"), app, module, port)
    with open(runbook, encoding="utf-8") as f:
        r = names(extract_blocks(f.read(), "the deploy runbook"), app, module, port)
    for block in BLOCKS:
        if g[block] != r[block]:
            raise DrillError("block %s differs between the upgrade guide and the deploy runbook:\n  guide:   %s\n  runbook: %s"
                             % (block, "\n           ".join(g[block]), "\n           ".join(r[block])))
    return g


# --- running ------------------------------------------------------------------------------------------------------------

class Drill:
    def __init__(self, blocks, app, module, port, context):
        self.blocks, self.app, self.module, self.port, self.context = blocks, app, module, port, context
        self.id = "samen-kms-drill-%s" % secrets.token_hex(4)
        self.image = self.id + ":app"
        self.tmp = tempfile.mkdtemp(prefix="samen_kms_drill.")
        os.chmod(self.tmp, 0o700)
        self.env_file = os.path.join(self.tmp, "app.env")
        self.volumes, self.containers = [], []
        self.hidden = []
        self.passed = 0

    # -- commands

    def sh(self, command, timeout=300):
        """One command line, as a shell runs it. -> (exit code, output)"""
        p = subprocess.run(["bash", "-c", command], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        return p.returncode, p.stdout.decode("utf-8", "replace")

    def docker(self, *args, **kw):
        code, out = self.sh("docker " + " ".join(shlex.quote(a) for a in args), **kw)
        return code, out

    def need(self, *args, **kw):
        """A step of the drill itself (not a documented command) that has to work."""
        code, out = self.docker(*args, **kw)
        if code != 0:
            raise DrillError("docker %s failed (exit %d):\n%s" % (args[0], code, self.redact(out)))
        return out.strip()

    def values(self, volume, extra=None):
        v = {"<image>": self.image, "<volume>": volume, "<key_dir>": KEY_DIR, "<env_file>": self.env_file,
             "<keys-final>": self.id + "-keys-final"}
        v.update(extra or {})
        return v

    def lines(self, block, volume, extra=None):
        return [substitute(line, self.values(volume, extra)) for line in self.blocks[block]]

    def run_line(self, line, volume):
        """A documented line. `docker ...` runs as it stands; a `bin/<app> ...` line runs in the image, in its /app directory."""
        if line.startswith("docker "):
            return self.sh(line)
        if line.startswith("bin/%s " % self.app):
            return self.docker("run", "--rm", "--env-file", self.env_file, "-v", "%s:%s" % (volume, KEY_DIR), self.image, "sh", "-c", line)
        raise DrillError("a documented command starts with neither `docker` nor `bin/%s`: %s" % (self.app, line))

    def run_block(self, block, volume, extra=None):
        """Every line of the block, each exits 0. -> the outputs"""
        outs = []
        for line in self.lines(block, volume, extra):
            code, out = self.run_line(line, volume)
            self.expect(code == 0, "%s: %s" % (block, line), code, out, quiet=True)
            outs.append(out)
        return outs

    # -- verdicts

    def redact(self, text):
        text = re.sub(r"(?m)^(password: ).*$", r"\1[redacted]", text)
        for value in self.hidden:
            text = text.replace(value, "[redacted]")
        return text

    def expect(self, ok, what, code=None, out="", quiet=False):
        if not ok:
            raise DrillError("NOT AS DOCUMENTED: %s%s\n%s" % (what, "" if code is None else " (exit %d)" % code, self.redact(out)[-4000:]))
        self.passed += 1
        if not quiet:
            print("KMS DRILL: ok - %s" % what, flush=True)

    def refused(self, what, code, out, *needles):
        missing = [n for n in needles if n not in out]
        self.expect(code != 0 and not missing, "%s%s" % (what, "; NOT FOUND in the message: %s" % missing if missing else ""), code, out)

    # -- resources

    def volume(self, suffix):
        name = "%s-%s" % (self.id, suffix)
        self.volumes.append(name)
        self.need("volume", "create", name)
        return name

    def as_root(self, volume, *command):
        return self.need("run", "--rm", "--user", "root", "-v", "%s:%s" % (volume, KEY_DIR), self.image, *command)

    def stat(self, volume, *paths):
        return self.as_root(volume, "stat", "-c", "%s %a %u %n", *["%s/%s" % (KEY_DIR, p) if p else KEY_DIR for p in paths]).split("\n")

    def digest(self, volume):
        """A digest of every file name and content of the directory (computed in the container, no key byte leaves it)."""
        return self.as_root(volume, "sh", "-c", "cd %s && find . -type f | LC_ALL=C sort | xargs sha256sum | sha256sum" % KEY_DIR)

    def cleanup(self):
        for c in self.containers:
            self.docker("rm", "-f", "-v", c)
        for v in self.volumes:
            self.docker("volume", "rm", "-f", v)
        self.docker("image", "rm", "-f", self.image)
        shutil.rmtree(self.tmp, ignore_errors=True)

    # -- the phases

    def build(self):
        t = time.time()
        dockerfile = os.path.join(self.context, self.app, "Dockerfile")
        cache = os.environ.get("SAMEN_KMS_DRILL_CACHE", "")
        base = ["-f", dockerfile, "-t", self.image, self.context]
        if not cache:
            code, out = self.docker("build", *base, timeout=2400)
        else:
            # the dependency stage travels between CI runs in a local BuildKit cache
            builder = self.id
            self.need("buildx", "create", "--name", builder, "--driver", "docker-container", "--driver-opt", "image=" + BUILDKIT)
            try:
                source = ["--cache-from", "type=local,src=" + cache] if os.path.exists(os.path.join(cache, "index.json")) else []
                fresh = cache.rstrip("/") + ".new"
                shutil.rmtree(fresh, ignore_errors=True)
                code, out = self.docker("buildx", "build", "--builder", builder, "--target", "deps", *source,
                                        "--cache-to", "type=local,mode=max,dest=" + fresh, "-f", dockerfile, self.context, timeout=2400)
                if code == 0:
                    print("KMS DRILL: dependency stage ready after %.0f s (%s)" % (time.time() - t, "cache found" if source else "no cache"), flush=True)
                    shutil.rmtree(cache, ignore_errors=True)
                    if os.path.isdir(fresh):
                        os.rename(fresh, cache)
                    code, out = self.docker("buildx", "build", "--builder", builder, "--load", *base, timeout=2400)
            finally:
                self.docker("buildx", "rm", "-f", builder)
        self.expect(code == 0, "the generated Dockerfile builds", code, out)
        print("KMS DRILL: image built in %.0f s" % (time.time() - t), flush=True)
        user = self.need("run", "--rm", self.image, "id", "-u")
        self.expect(user == str(APP_UID), "the image's app user has the uid the commands name (%d)" % APP_UID, 0, user)

    def database(self):
        key, cert = os.path.join(self.tmp, "db.key"), os.path.join(self.tmp, "db.crt")
        code, out = self.sh("openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=drill-db -keyout %s -out %s" % (shlex.quote(key), shlex.quote(cert)))
        if code != 0:
            raise DrillError("openssl could not make the throwaway database certificate:\n" + out)
        db = self.id + "-db"
        self.containers.append(db)
        start = ("install -o postgres -g postgres -m 600 /certs/db.key /var/lib/postgresql/db.key && "
                 "install -o postgres -g postgres -m 644 /certs/db.crt /var/lib/postgresql/db.crt && "
                 "exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/var/lib/postgresql/db.crt -c ssl_key_file=/var/lib/postgresql/db.key")
        db_password = secrets.token_hex(16)
        db_env = os.path.join(self.tmp, "db.env")
        self.write_env(db_env, {"POSTGRES_PASSWORD": db_password, "POSTGRES_DB": "drill"})
        self.need("create", "--name", db, "--env-file", db_env, "--entrypoint", "sh", POSTGRES, "-c", start, timeout=600)
        certs = os.path.join(self.tmp, "certs")
        os.mkdir(certs)
        for f in (key, cert):
            os.rename(f, os.path.join(certs, os.path.basename(f)))
        self.need("cp", certs, db + ":/certs")
        self.need("start", db)
        self.db = db
        # the entrypoint first runs a server on the socket alone: ready means the one that listens on TCP
        self.wait(lambda: self.docker("exec", db, "pg_isready", "-h", "127.0.0.1", "-U", "postgres", "-d", "drill")[0] == 0, 90, "the throwaway Postgres", db)
        ip = self.need("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", db)
        secret = secrets.token_hex(48)
        self.hidden += [db_password, secret]
        # DATABASE_SSL_VERIFY=none: the drill's database has a certificate nobody signed (verified TLS is the flagship probe's subject)
        self.write_env(self.env_file, {"DATABASE_URL": "ecto://postgres:%s@%s:5432/drill" % (db_password, ip), "DATABASE_SSL_VERIFY": "none",
                                       "SECRET_KEY_BASE": secret, "PHX_HOST": "drill.example.test", "MAIL_PROVIDER": "none",
                                       "SAMEN_KMS_KEY_DIR": KEY_DIR})

    def write_env(self, path, env):
        with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
            f.write("".join("%s=%s\n" % kv for kv in env.items()))

    def wait(self, ready, seconds, what, container):
        end = time.time() + seconds
        while not ready():
            if time.time() > end:
                raise DrillError("%s was not ready after %d s:\n%s" % (what, seconds, self.redact(self.docker("logs", "--tail", "60", container)[1])))
            time.sleep(1)

    def sql(self, statement):
        return self.need("exec", self.db, "psql", "-U", "postgres", "-d", "drill", "-Atc", statement)

    def new_deployment(self):
        """A new volume: refused while it is root's, created once by the app's user, never twice."""
        v = self.volume("new")
        create, = self.lines("create", v)
        check, = self.lines("check", v)
        code, out = self.sh(create)
        self.refused("create on a new volume that still belongs to root is refused, naming both uids", code, out,
                     "is owned by uid 0, but the app runs as uid %d" % APP_UID)
        self.run_block("prepare", v)
        without = create.replace("--env-file %s " % self.env_file, "")
        if without == create:
            raise DrillError("the documented create does not pass the environment file")
        code, out = self.sh(without)
        self.refused("create without the environment file is refused, naming the first missing variable", code, out, "DATABASE_URL")
        code, out = self.sh(check)
        self.refused("the check refuses a directory with no key yet", code, out, "Samen.Kms refuses to boot", "has not been initialised")
        code, out = self.sh(create)
        self.expect(code == 0, "create runs as the app's user on the prepared volume", code, out)
        want = ["32 600 %d %s/master.key" % (APP_UID, KEY_DIR)]
        got = self.stat(v, "master.key")
        self.expect(got == want, "master.key has 32 bytes, mode 0600 and the app's owner", 0, "\n".join(got))
        got = [line.split(" ", 1)[1] for line in self.stat(v, "", "subjects")]
        self.expect(got == ["700 %d %s" % (APP_UID, KEY_DIR), "700 %d %s/subjects" % (APP_UID, KEY_DIR)],
                    "the key directory and subjects/ have mode 0700 and the app's owner", 0, "\n".join(got))
        before = self.digest(v)
        code, out = self.sh(create)
        self.refused("a second create is refused", code, out, "master.key already exists in %s; it is never replaced" % KEY_DIR)
        self.expect(self.digest(v) == before, "the refused create changed nothing")
        code, out = self.sh(check)
        self.expect(code == 0, "the check passes on the created directory", code, out)
        self.other = v

    def release(self):
        """The release's own commands against the database, then the running release."""
        v = self.volume("main")
        self.main = v
        self.run_block("prepare", v)
        self.run_block("new-release", v)
        self.expect(int(self.sql("select count(*) from schema_migrations")) > 0, "bin/%s creates the key and migrates the database" % self.app)
        outs = self.run_block("accounts", v)
        printed = [re.findall(r"(?m)^password: (.+)$", o) for o in outs]
        self.hidden += [p for ps in printed for p in ps]
        self.expect(all(len(p) == 1 for p in printed), "the operator and the account command each print one generated password", 0, "\n".join(outs))
        self.bound = self.sql("select substr(store_id, 1, 8) from kms_store_binding")
        self.expect(re.fullmatch(r"[0-9a-f]{8}", self.bound), "the first key bound the database to its key store", 0, self.bound)

        self.containers.append(self.app)
        if self.docker("inspect", self.app)[0] == 0:
            self.containers.remove(self.app)
            raise DrillError("a container named %s exists already; remove it first (this drill did not make it)" % self.app)
        self.run_block("start", v)
        answers = {}

        def ready():
            for path in ("/healthz", "/readyz"):
                try:
                    c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
                    c.request("GET", path, headers={"Host": "drill.example.test", "X-Forwarded-Proto": "https"})
                    r = c.getresponse()
                    answers[path] = (r.status, r.read().decode("utf-8", "replace"))
                except (OSError, http.client.HTTPException) as e:
                    answers[path] = (0, str(e))
            return all(s == 200 for s, _ in answers.values())

        self.wait(ready, READY_SECONDS, "the release (/healthz and /readyz)", self.app)
        self.expect(True, "the release starts on the volume and answers /healthz and /readyz with 200")
        outs = self.run_block("export", v)
        self.expect(KEY_DIR in outs[0].split("\n"), "the running release names its key directory", 0, outs[0])
        code, out = self.docker("exec", self.app, "diff", "-r", "-q", KEY_DIR, "/app/keys-final")
        self.expect(code == 0, "the copy the running release wrote equals its key directory", code, out)
        self.need("rm", "-f", "-v", self.app)
        self.containers.remove(self.app)

    def copy_in(self):
        """An existing deployment's copy, owned by another user, on a new volume."""
        final = self.volume("keys-final")
        self.need("run", "--rm", "--user", "root", "-v", "%s:/from:ro" % self.main, "-v", "%s:/to" % final, self.image,
                  "sh", "-c", "cp -a /from/. /to/ && chown -R %d /to" % FOREIGN_UID)
        good = self.volume("copied")
        self.run_block("prepare", good)
        self.run_block("copy-in", good)
        check, = self.lines("check", good)
        code, out = self.sh(check)
        self.expect(code == 0, "the check passes after the documented copy-in", code, out)
        self.expect(self.digest(good) == self.digest(self.main), "the copy holds the same keys")
        code, out = self.run_line(self.lines("bind", good, {"<n>": "1"})[0], good)
        self.expect(code == 0 and "already bound to this key store (%s)" % self.bound in out, "the copy is the key store the database is bound to", code, out)

        # the control: the same block without its owner change
        lines = self.lines("copy-in", "@")
        owner = [i for i, line in enumerate(lines) if " chown -R %d " % APP_UID in line]
        if len(owner) != 1:
            raise DrillError("the copy-in block does not hold exactly one recursive owner change")
        bad = self.volume("unowned")
        self.run_block("prepare", bad)
        for i, line in enumerate(self.lines("copy-in", bad)):
            if i != owner[0]:
                code, out = self.sh(line)
                self.expect(code == 0, "copy-in without its owner change: %s" % line, code, out, quiet=True)
        code, out = self.sh(self.lines("check", bad)[0])
        self.refused("CONTROL: a copy-in without the owner change is refused, naming both uids", code, out,
                     "Samen.Kms refuses to boot", "is owned by uid %d, but the app runs as uid %d" % (FOREIGN_UID, APP_UID))

    def bind(self):
        """`kms_bind`, on a database that predates its binding, and against another valid key store."""
        dry, _ = self.lines("bind", self.other, {"<n>": "1"})
        code, out = self.run_line(dry, self.other)
        self.refused("bind against another valid key store is refused, naming the store the database is bound to", code, out, self.bound)
        self.sql("delete from kms_store_binding")
        code, out = self.run_line(self.lines("bind", self.main, {"<n>": "1"})[0], self.main)
        m = re.search(r'kms_bind\(\["--count", "(\d+)"\]\)', out)
        self.expect(code == 1 and m, "bind without a count changes nothing and prints the exact line", code, out)
        self.expect(self.sql("select count(*) from kms_store_binding") == "0", "the dry run wrote no row")
        line = self.lines("bind", self.main, {"<n>": m.group(1)})[1]
        self.expect(line in out, "the line it prints is the documented one with the number filled in", 0, out)
        code, out = self.run_line(line, self.main)
        self.expect(code == 0 and self.sql("select substr(store_id, 1, 8) from kms_store_binding") == self.bound,
                    "bind with that count binds the database to the same key store", code, out)

    def storage_rules(self):
        """The rules only Linux can show: the container's own file system, a tmpfs, another user."""
        call = "/app/bin/%s eval 'Samen.Kms.assert_prod_adapter_ready!()'" % self.app
        code, out = self.docker("run", "--rm", "--user", "root", "--env-file", self.env_file, self.image, "sh", "-c", "mkdir -m 700 %s && %s" % (KEY_DIR, call))
        self.refused("a key directory in the container's own file system is refused", code, out, "%s is on overlay storage" % KEY_DIR)
        code, out = self.docker("run", "--rm", "--tmpfs", "%s:uid=%d,mode=0700" % (KEY_DIR, APP_UID), "--env-file", self.env_file, self.image, "sh", "-c", call)
        self.refused("a key directory on a tmpfs is refused", code, out, "%s is on tmpfs storage" % KEY_DIR)
        # RELEASE_TMP: the release writes its evaluated configuration there, and /app belongs to the image's own user
        code, out = self.docker("run", "--rm", "--user", "1234", "-e", "RELEASE_TMP=/tmp/release", "--env-file", self.env_file,
                                "-v", "%s:%s" % (self.main, KEY_DIR), self.image, "sh", "-c", call)
        self.refused("another user than the directory's owner is refused, naming both uids", code, out,
                     "is owned by uid %d, but the app runs as uid 1234" % APP_UID)

    def run(self):
        for phase in (self.build, self.database, self.new_deployment, self.release, self.copy_in, self.bind, self.storage_rules):
            phase()

    def conduct(self):
        """The whole drill: its verdict line, no secret in it, nothing left behind. -> exit code"""
        try:
            self.run()
        except (DrillError, subprocess.TimeoutExpired) as e:
            print("KMS DRILL: FAILED - %s" % self.redact(str(e)), file=sys.stderr)
            return 1
        finally:
            self.cleanup()
        print("KMS DRILL: ALL PASSED (%d checks)" % self.passed)
        return 0


def main(argv):
    if argv[:1] == ["--check-docs"] and len(argv) == 6:
        documented(argv[1], argv[2], argv[3], argv[4], int(argv[5]))
        print("KMS DRILL DOCS: OK (%d blocks, the same commands in both documents)" % len(BLOCKS))
        return 0
    if len(argv) != 2:
        print("usage: kms_container_drill.py CONTEXT GUIDE | --check-docs GUIDE RUNBOOK APP MODULE PORT", file=sys.stderr)
        return 2
    context, guide = argv
    if shutil.which("docker") is None or subprocess.run(["docker", "info"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
        print("KMS DRILL: FAILED - no container runtime answers (`docker info`). Start one (Docker, or `colima start`) and run it again; "
              "it is never skipped.", file=sys.stderr)
        return 1
    with open(os.path.join(context, "drill.json")) as f:
        d = json.load(f)
    try:
        blocks = documented(guide, os.path.join(context, d["app"], "docs/runbooks/deploy.md"), d["app"], d["module"], d["port"])
    except DrillError as e:
        print("KMS DRILL: FAILED - %s" % e, file=sys.stderr)
        return 1
    return Drill(blocks, d["app"], d["module"], d["port"], context).conduct()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
