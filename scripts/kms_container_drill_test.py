#!/usr/bin/env python3
"""The self-test of the key store's container drill (scripts/kms_container_drill.py). No container runtime is needed.

The drill's commands go to a small model of Docker and of the release: volumes with owners and modes, and the key directory's
rules with their messages. The drill must pass on the documented commands, and must FAIL, for the reason named, on each
defect planted in the model or in the documents. What only Linux can show is shown by the drill itself, on Linux.
"""
import contextlib
import http.server
import io
import os
import re
import shlex
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True
import kms_container_drill as k  # noqa: E402

APP, MODULE = "kmsdrill_ka", "KmsdrillKA"
PASSWORD = "generated-secret-of-the-self-test"


def documents(change_guide=lambda t: t, change_runbook=lambda t: t):
    guide = open(os.path.join(ROOT, "docs/upgrade/from-v0.1.0.md"), encoding="utf-8").read()
    runbook = open(os.path.join(ROOT, "samen_core/priv/templates/deploy_runbook.eex"), encoding="utf-8").read()
    for name, value in (("otp_app", APP), ("module", MODULE), ("http_port", "4080")):
        runbook = runbook.replace("<%%= %s %%>" % name, value)
    return change_guide(guide), change_runbook(runbook)


class Model:
    """Docker and the release. A volume is {path: [uid, mode, content]}; "" is its root, a directory has content None."""

    def __init__(self, bug):
        self.bug, self.volumes, self.containers, self.images, self.log = bug, {}, {}, set(), []
        self.migrated, self.binding, self.password_file = False, None, ""
        self.server = None

    def call(self, command):
        self.log.append(command)
        words = shlex.split(command)
        if words[0] == "openssl":
            for flag in ("-keyout", "-out"):
                open(words[words.index(flag) + 1], "w").close()
            return 0, ""
        assert words[0] == "docker", command
        return getattr(self, "do_" + words[1])(words[2:])

    def do_build(self, args):
        self.images.add(args[args.index("-t") + 1])
        return (1, "no such base image") if self.bug == "image does not build" else (0, "built")

    def do_image(self, args):
        self.images.discard(args[-1])
        return 0, ""

    def do_volume(self, args):
        if args[0] == "create":
            self.volumes[args[1]] = {"": [0, 0o755, None]}
        else:
            self.volumes.pop(args[-1], None)
        return 0, ""

    def do_create(self, args):
        self.containers[args[args.index("--name") + 1]] = {}
        return 0, ""

    def do_cp(self, args):
        return 0, ""

    do_start = do_cp

    def do_logs(self, args):
        return 0, "password: %s\n" % PASSWORD

    def do_inspect(self, args):
        if args[0] == "-f":
            return 0, "172.17.0.2\n"
        return (0, "[]") if args[0] in self.containers else (1, "no such object")

    def do_rm(self, args):
        c = self.containers.pop(args[-1], None)
        if c and "server" in c:
            c["server"].shutdown()
            c["server"].server_close()
        return 0, ""

    def do_exec(self, args):
        name, command = args[0], args[1:]
        if command[0] == "pg_isready":
            return 0, ""
        if command[0] == "psql":
            return 0, self.sql(command[-1]) + "\n"
        c = self.containers[name]
        if command[0] == "diff":
            return (0, "") if c.get("copy") == c["mounts"][k.KEY_DIR] else (1, "Only in /keys/subjects: x.key")
        assert command[:2] == ["/app/bin/" + APP, "rpc"], command
        if command[2] == "IO.puts(Samen.Kms.FileBacked.key_dir())":
            return 0, k.KEY_DIR + "\n"
        assert command[2] == 'File.cp_r!(Samen.Kms.FileBacked.key_dir(), "/app/keys-final")', command
        c["copy"] = {} if self.bug == "export copies nothing" else dict(c["mounts"][k.KEY_DIR])
        return 0, ""

    def sql(self, statement):
        if statement == "select count(*) from schema_migrations":
            return "31" if self.migrated else "0"
        if statement == "select substr(store_id, 1, 8) from kms_store_binding":
            return self.binding or ""
        if statement == "select count(*) from kms_store_binding":
            return "1" if self.binding else "0"
        assert statement == "delete from kms_store_binding", statement
        self.binding = None
        return "DELETE 1"

    def do_run(self, args):
        user, mounts, env, detached, name, port, tmpfs = k.APP_UID, {}, {}, False, None, None, None
        i = 0
        while args[i].startswith("-"):
            flag = args[i]
            if flag in ("--rm", "-d"):
                detached = detached or flag == "-d"
                i += 1
                continue
            value = args[i + 1]
            i += 2
            if flag == "--user":
                user = 0 if value == "root" else int(value)
            elif flag == "-v":
                source, path = value.split(":")[:2]
                mounts[path] = self.volumes.setdefault(source, {"": [0, 0o755, None]})
            elif flag == "--env-file":
                env.update(line.rstrip("\n").split("=", 1) for line in open(value))
            elif flag == "-e":
                env.update([value.split("=", 1)])
            elif flag == "--name":
                name = value
            elif flag == "-p":
                port = int(value.split(":")[0])
            elif flag == "--tmpfs":
                tmpfs = value.split(":")[0]
            else:
                raise AssertionError(flag)
        assert args[i] in self.images, args[i]
        command = args[i + 1:]
        if detached:
            self.containers[name] = {"mounts": mounts, "server": serve(port, self.bug)}
            return 0, "0123456789ab\n"
        if command[:2] == ["sh", "-c"]:
            out = ""
            for part in command[2].split(" && "):
                code, text = self.inside(shlex.split(part), user, mounts, env, tmpfs)
                out += text
                if code != 0:
                    return code, out
            return 0, out
        return self.inside(command, user, mounts, env, tmpfs)

    def inside(self, command, user, mounts, env, tmpfs):
        def at(path):
            for root, files in mounts.items():
                if path == root or path.startswith(root + "/"):
                    return files, path[len(root):].strip("/").rstrip(".").rstrip("/")
            raise AssertionError("no mount holds %s" % path)

        head = command[0]
        if head == "id":
            return 0, "%d\n" % (0 if self.bug == "image runs as root" else user)
        if head == "cd":
            return 0, "digest %r\n" % sorted((p, f[2]) for p, f in next(iter(mounts.values())).items() if f[2] is not None)
        if head in ("mkdir", "find"):
            return 0, ""
        if head in ("chown", "chmod"):
            assert user == 0, "only root may do that"
            recursive = command[1] == "-R"
            value, paths = command[1 + recursive], command[2 + recursive:]
            for path in paths:
                files, rel = at(path)
                for p in list(files):
                    if p == rel or (recursive and (rel == "" or p.startswith(rel + "/"))):
                        files[p] = [int(value), files[p][1], files[p][2]] if head == "chown" else [files[p][0], int(value, 8), files[p][2]]
            return 0, ""
        if head == "cp":
            source, target = at(command[2])[0], at(command[3])[0]
            target.update({p: list(f) for p, f in source.items()})
            return 0, ""
        if head == "stat":
            out = []
            for path in command[3:]:
                f = at(path)[0][at(path)[1]]
                out.append("%d %o %d %s" % (len(f[2]) if f[2] is not None else 4096, f[1], f[0], path))
            return 0, "\n".join(out) + "\n"
        assert head in ("/app/bin/" + APP, "bin/" + APP) and command[1] == "eval", command
        return self.eval(command[2], user, mounts, env, tmpfs)

    def eval(self, code, user, mounts, env, tmpfs):
        if "DATABASE_URL" not in env and self.bug != "missing variables ignored":
            return 1, "** (RuntimeError) the release is missing the required secret environment variable DATABASE_URL\n"
        if tmpfs or k.KEY_DIR not in mounts:
            kind = "tmpfs" if tmpfs else "overlay"
            if self.bug == kind + " accepted":
                return 0, ""
            return 1, "Samen.Kms refuses to boot: The key directory /keys is on %s storage, which does not outlive the host or container.\n" % kind
        store = mounts[k.KEY_DIR]
        owner = store[""][0]
        prefix = "" if "create_master_key" in code else "Samen.Kms refuses to boot: "
        blind = (self.bug == "owner not checked" and owner == k.FOREIGN_UID) or (self.bug == "other user accepted" and user == 1234)
        if owner != user and not blind:
            return 1, "%sThe key directory /keys is owned by uid %d, but the app runs as uid %d. Set its owner to uid %d.\n" % (prefix, owner, user, user)
        if code == 'Samen.Kms.KeyDir.create_master_key!("/keys")':
            if "master.key" in store and self.bug != "second create replaces":
                return 1, "master.key already exists in /keys; it is never replaced.\n"
            # a counter stands in for the random bytes: it differs per store
            self.keys = getattr(self, "keys", 0) + 1
            content = ("%08x" % self.keys) * 4
            store["master.key"] = [user, 0o644 if self.bug == "key readable by others" else 0o600, content[:31] if self.bug == "short key" else content]
            store["subjects"] = [user, 0o700, None]
            return 0, ""
        if "master.key" not in store:
            return (0, "") if self.bug == "empty directory accepted" else (1, "Samen.Kms refuses to boot: The key directory /keys has not been initialised.\n")
        identity = store["master.key"][2][:8]
        if code == "Samen.Kms.assert_prod_adapter_ready!()":
            return 0, ""
        if code == MODULE + ".Release.migrate":
            self.migrated = True
            return 0, ""
        if re.fullmatch(MODULE + r"\.Release\.(operator|account)_create\(\[.*\]\)", code):
            self.binding = self.binding or identity
            return 0, "Created.\npassword: %s\n" % PASSWORD + ("password: again\n" if self.bug == "two passwords" else "")
        m = re.fullmatch(MODULE + r'\.Release\.kms_bind\(\[(?:"--count", "(\d+)")?\]\)', code)
        assert m, code
        if self.binding and self.binding != identity and self.bug != "foreign store accepted":
            return 1, "This key store belongs to another database: the database is bound to %s.\n" % self.binding
        if self.binding:
            return 0, "already bound to this key store (%s)\n" % identity
        if m.group(1) == "3":
            self.binding = identity if self.bug != "bind writes nothing" else None
            return 0, "bound this database to the key store %s\n" % identity
        if self.bug == "dry run writes":
            self.binding = identity
        return 1, "To bind it: bin/%s eval '%s.Release.kms_bind([\"--count\", \"3\"])'\n" % (APP, MODULE)


def serve(port, bug):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            ok = not (bug == "readyz refuses" and self.path == "/readyz")
            self.send_response(200 if ok else 503)
            self.end_headers()
            self.wfile.write(b"ready")

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
    return server


class ModelledDrill(k.Drill):
    def __init__(self, blocks, port, bug):
        super().__init__(blocks, APP, MODULE, port, "/context")
        self.model = Model(bug)

    def sh(self, command, timeout=300):
        return self.model.call(command)


def free_port():
    import socket
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def conduct(bug=None, guide=lambda t: t, runbook=lambda t: t):
    """-> (exit code, everything printed, the drill or None)"""
    port, printed = free_port(), io.StringIO()
    with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(printed), contextlib.redirect_stderr(printed):
        paths = []
        for name, text in zip(("guide", "runbook"), documents(guide, runbook)):
            paths.append(os.path.join(tmp, name))
            with open(paths[-1], "w", encoding="utf-8") as f:
                f.write(text.replace("-p 4080:4080", "-p %d:%d" % (port, port)))
        try:
            blocks = k.documented(paths[0], paths[1], APP, MODULE, port)
        except k.DrillError as e:
            return 1, str(e), None
        drill = ModelledDrill(blocks, port, bug)
        code = drill.conduct()
    return code, printed.getvalue(), drill


def without(line_part):
    def change(text):
        lines = text.split("\n")
        kept = [line for line in lines if line_part not in line]
        assert len(kept) == len(lines) - 1, line_part
        return "\n".join(kept)
    return change


def swap(old, new):
    def change(text):
        assert text.count(old) >= 1, old
        return text.replace(old, new, 1)
    return change


# a defect of the release, the image or the host -> the check that must catch it
BUGS = {
    "image does not build": "the generated Dockerfile builds",
    "image runs as root": "the image's app user has the uid",
    "missing variables ignored": "create without the environment file is refused",
    "empty directory accepted": "the check refuses a directory with no key yet",
    "key readable by others": "master.key has 32 bytes, mode 0600",
    "short key": "master.key has 32 bytes, mode 0600",
    "second create replaces": "a second create is refused",
    "two passwords": "each print one generated password",
    "readyz refuses": "the release (/healthz and /readyz) was not ready",
    "export copies nothing": "the copy the running release wrote equals its key directory",
    "owner not checked": "CONTROL: a copy-in without the owner change is refused",
    "foreign store accepted": "bind against another valid key store is refused",
    "dry run writes": "the dry run wrote no row",
    "bind writes nothing": "bind with that count binds the database",
    "overlay accepted": "in the container's own file system is refused",
    "tmpfs accepted": "a key directory on a tmpfs is refused",
    "other user accepted": "another user than the directory's owner is refused",
}
CHOWN_R = "chown -R 65534"
# a defect of the documents, in both of them unless said otherwise -> the message
DOCS = [
    ("the copy-in lost its owner change", without(CHOWN_R), without(CHOWN_R), "the check passes after the documented copy-in"),
    ("the prepare lost its owner change", without("<image> chown 65534 <key_dir>"), without("<image> chown 65534 <key_dir>"),
     "the check refuses a directory with no key yet; NOT FOUND"),
    ("the create runs as root", swap("run --rm --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/<app> eval 'Samen.Kms.KeyDir",
                                     "run --rm --user root --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/<app> eval 'Samen.Kms.KeyDir"),
     swap("run --rm --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/%s eval 'Samen.Kms.KeyDir" % APP,
          "run --rm --user root --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/%s eval 'Samen.Kms.KeyDir" % APP),
     "create on a new volume that still belongs to root is refused"),
    ("only the runbook changed", lambda t: t, swap(CHOWN_R, "chown -R 1000"), "block copy-in differs between the upgrade guide and the deploy runbook"),
    ("a marker is missing", without("<!-- drill:kms-container:bind end -->"), lambda t: t, "has no end marker"),
    ("prose between the markers", swap("<!-- drill:kms-container:check begin -->\n", "<!-- drill:kms-container:check begin -->\nRun this:\n"), lambda t: t,
     "only commands indented by four spaces"),
    ("an unknown placeholder", swap("chmod 600 <key_dir>/master.key", "chmod 600 <dir>/master.key"),
     swap("chmod 600 <key_dir>/master.key", "chmod 600 <dir>/master.key"), "has no value in the drill"),
]


def main():
    k.READY_SECONDS = 0.2
    # the model has no BuildKit: a caller that keeps the image cache (CI) must not change what is tested
    os.environ.pop("SAMEN_KMS_DRILL_CACHE", None)
    failed = []

    def verdict(ok, what, text=""):
        print("%s %s" % ("ok  " if ok else "FAIL", what))
        if not ok:
            failed.append(what)
            print(text[-3000:])

    def clean(drill):
        m = drill.model
        return not m.volumes and not m.containers and not m.images and not os.path.exists(drill.tmp)

    code, out, drill = conduct()
    verdict(code == 0 and "KMS DRILL: ALL PASSED" in out, "the documented commands pass", out)
    verdict(drill is not None and clean(drill), "a passing drill leaves nothing behind")
    ran = " ".join(drill.model.log) if drill else ""
    verdict(PASSWORD not in out and all(h not in out for h in drill.hidden) and len(drill.hidden) >= 4, "no generated password or secret is printed", out)
    verdict(drill is not None and all(h not in ran for h in drill.hidden), "no secret stands on a command line")
    for bug, needle in BUGS.items():
        code, out, drill = conduct(bug)
        last = out.strip().split("KMS DRILL: FAILED")[-1]
        verdict(code == 1 and needle in last and "ALL PASSED" not in out and clean(drill) and PASSWORD not in out, "caught: %s" % bug, out)
    for what, guide, runbook, needle in DOCS:
        code, out, _ = conduct(None, guide, runbook)
        verdict(code == 1 and needle in out, "caught: %s" % what, out)

    # no container runtime: a failure that says so, never a skip
    with tempfile.TemporaryDirectory() as tmp:
        docker = os.path.join(tmp, "docker")
        with open(docker, "w") as f:
            f.write("#!/bin/sh\nexit 1\n")
        os.chmod(docker, 0o755)
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"])
        p = subprocess.run([os.path.join(HERE, "kms_container_drill.sh")], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        text = p.stdout.decode()
        verdict(p.returncode == 1 and "no container runtime answers" in text and "PASSED" not in text, "without a container runtime the drill fails and says so", text)

    print("KMS DRILL SELF-TEST: %s" % ("FAILED (%d)" % len(failed) if failed else "ALL PASSED"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
