#!/usr/bin/env python3
"""The self-test of the upgrade rehearsal (scripts/upgrade_rehearsal.sh). It builds no app and needs no database.

    upgrade_rehearsal_test.py <case>      one of CASES, run by samen_core/test/upgrade_rehearsal_test.exs

The rehearsal decides by the checks of scripts/upgrade_rehearsal/lib.py. Each case gives a check what it has to pass and what it has
to refuse, so a check that says yes to everything fails here."""
import http.server
import os
import re
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "upgrade_rehearsal"))
import books  # noqa: E402
import first  # noqa: E402
import flow  # noqa: E402
import lib  # noqa: E402
import newest  # noqa: E402


def refuses(fn, needle=""):
    try:
        fn()
    except lib.Fail as e:
        return needle in str(e)
    return False


def steps():
    guide, done = lib.the_guide(), first.ORDER + first.ONE_SET + first.SUITES + first.LATER + flow.DONE
    assert len(lib.headings(guide)) > 70, "the steps of the guide were not found"
    missing, unknown = lib.uncovered(guide, done, first.NOT_HERE)
    assert not missing, "the guide has steps that the rehearsal neither does nor names with a reason: %s" % missing
    assert not unknown, "the rehearsal names steps that the guide does not have: %s" % unknown
    assert all(callable(getattr(first.Steps, s, None)) for s in first.ORDER + first.ONE_SET + first.SUITES + first.LATER), "a step without its function"
    assert all(len(reason.split()) > 2 for reason in first.NOT_HERE.values()), "a step is left out without a reason"
    more = guide.replace("\n### D40. ", "\n### D39. A step nobody rehearsed\n\n### D40. ", 1)
    assert lib.uncovered(more, done, first.NOT_HERE) == (["D39"], []), "a new step was not noticed"
    assert lib.uncovered(guide, done + ["D999"], first.NOT_HERE) == ([], ["D999"]), "a step that left the guide was not noticed"
    guide = lib.the_guide("0.9.0")
    assert lib.uncovered(guide, flow.FROM_NINE, flow.NOT_HERE) == ([], []), "the guide from 0.9.0 has a step that the rehearsal neither does nor names"
    assert lib.uncovered(guide + "\n### D60. A new step\n", flow.FROM_NINE, flow.NOT_HERE) == (["D60"], []), "a new step was not noticed"
    assert all(callable(getattr(newest, s, None)) for s in newest.STEPS), "a step without its function"


def order():
    """The rehearsal does the steps in the guide's order; B27 stands before B13, as the guide says."""
    place = {s: i for i, s in enumerate(lib.headings(lib.the_guide()))}
    place["B27"] = place["B13"] - 0.5
    seen = [place[s] for s in first.ORDER + first.ONE_SET]
    assert seen == sorted(seen), "out of the guide's order: %s" % [s for s, a, b in zip((first.ORDER + first.ONE_SET)[1:], seen, seen[1:]) if a > b]


def day():
    """The table of step D36: the site is down in the lines the rehearsal clocks as down, and in no other."""
    guide = lib.the_guide()
    rows = re.findall(r"^ +\| (\d+) \|(.*)\|([^|]*)\| (up|down|up again) \|$", guide, re.M)
    assert [int(r[0]) for r in rows] == list(range(1, len(rows) + 1)) and len(rows) > 8, "the table of the day was not found"
    down = [int(n) for n, _, _, site in rows if site == "down"]
    assert down and down == list(range(down[0], down[-1] + 1)) and rows[down[-1]][3] == "up again", "the site goes down once and comes up once"
    source = open(os.path.join(lib.HERE, "first.py"), encoding="utf-8").read()
    clocked = re.findall(r'self\.phase\("first: [^"]*", .*down=True\)', source[source.index("    def day("):source.index("    def records(")])
    assert len(clocked) == len(down) + 1, "the guide has %d lines with the site down and a start; the rehearsal clocks %d" % (len(down), len(clocked))


def statements():
    guide = lib.the_guide()
    sql = lib.statement(guide, "D26", "UPDATE pii_vault", {"abc_widget": "ldr_record", "abc_id": "ldr_id"})
    assert "FROM ldr_record" in sql and "abc_" not in sql
    dry, apply = lib.release_lines(guide, "B27", "account_connect", {"ada@example.com": "x@example.test", "<organisation id>": "ORG"})
    assert dry == '["x@example.test", "--org", "ORG"]', "the first line of B27 is the dry run"
    assert apply == '["x@example.test", "--org", "ORG", "--apply"]'
    assert refuses(lambda: lib.release_lines(guide, "B27", "member_add", {}), "no line that runs member_add")
    assert refuses(lambda: lib.release_lines(guide, "B27", "account_connect", {"another@name": "x"}), "is not there")
    assert refuses(lambda: lib.statement(guide.replace("UPDATE pii_vault", "UPDATE vault"), "D26", "UPDATE pii_vault", {}), "no statement")
    assert refuses(lambda: lib.statement(guide, "D26", "UPDATE pii_vault", {"another_name": "x"}), "is not there")


def rows():
    assert lib.lost({"a": 2, "b": 1}, {"a": 2, "b": 5, "c": 0}) == {}
    assert lib.lost({"a": 2}, {"a": 1}) == {"a": (2, 1)}, "a table that lost a row was not noticed"
    assert lib.lost({"a": 2}, {}) == {"a": (2, None)}, "a table that is gone was not noticed"
    assert lib.lost({"oban_peers": 1, "a": 2}, {"oban_peers": 0, "a": 1}) == {"a": (2, 1)}, "the leader of the queue is not a row of the app"


def chain():
    assert lib.chain_intact("%{failed: [], verified: 2, orgs: 2}")
    assert not lib.chain_intact('%{failed: [{"org", :hash_mismatch}], verified: 1, orgs: 2}'), "a broken chain passed"
    assert not lib.chain_intact("%{failed: [], verified: 0, orgs: 0}"), "a chain nobody verified passed"
    assert not lib.chain_intact("** (RuntimeError) verified: 2"), "an error passed"


def dry_run():
    line = 'run: bin/app eval \'App.Release.kms_import(["--count", "42", "--set", "ab12"])\''
    assert lib.confirmed(line, "kms_import") == '["--count", "42", "--set", "ab12"]'
    assert lib.confirmed(line, "kms_export") is None, "the line of another command was taken"
    assert lib.confirmed("already bound; nothing was changed", "kms_bind") is None
    assert lib.confirmed('kms_bind([])', "kms_bind") is None, "a dry run was taken for its result"


def one_set():
    """What the day of steps D80 to D83 decides by: the rows of two sets in one, the number of a dry run, and what a person reads on a page."""
    sets = [{"plan": "abp", "price": "abr"}, {"plan": "acp", "price": "acr"}]
    before = {"abp_plan": 2, "abr_price": 0, "acp_plan": 1, "acr_price": 4, "abx_other": 7}
    want = books.joined(before, sets)
    assert want == {"abp_plan": 3, "abr_price": 4, "abx_other": 7} and len(before) == 5
    assert lib.lost(want, {**want, "abp_plan": 2}) == {"abp_plan": (3, 2)}, "a row of the operator that was not copied went unnoticed"
    assert books.to_move("1 to move; nothing was changed. To move them, add --apply --count 1") == "1"
    assert books.to_move("2 to move; nothing was changed. To move them, add --apply --count 3") is None, "two numbers that differ were taken"
    assert books.to_move("no subscription to move") is None
    assert books.words("<head><title>x</title></head><p>MRR <b>$49</b>&nbsp;a&amp;b</p><script>var t = 'p'</script>") == "MRR $49 a&b"
    assert books.words("<p>MRR $49</p>") != books.words("<p>MRR $50</p>"), "two pages that say different things read the same"
    assert books.abbrevs('abbrevs: %{\n plan: "abp",\n price: "abr"}') == sets[0]


def edits():
    with tempfile.TemporaryDirectory() as d:
        app = lib.App(d, "demo")
        app.write("config/config.exs", "a: 1\nb: 2\n")
        app.sub("config/config.exs", "b: 2", "b: 3")
        assert app.read("config/config.exs") == "a: 1\nb: 3\n"
        assert refuses(lambda: app.sub("config/config.exs", "c: 1", "c: 2"), "is not there"), "a step that found nothing to change passed"
        assert app.read("config/config.exs") == "a: 1\nb: 3\n"


class Site(http.server.BaseHTTPRequestHandler):
    pages = {"/": (200, {}, "home"), "/private": (302, {"location": "/login"}, ""), "/moved": (302, {"location": "/"}, ""), "/broken": (500, {}, "error"),
             "/login": (200, {"set-cookie": "session=s1; path=/"}, '<form id="f" action="/post"><input name="token" value="t"></form>'), "/gone": (302, {"location": "/", "set-cookie": "session=; max-age=0"}, "")}

    def do_GET(self):
        code, headers, body = self.pages.get(self.path, (404, {}, "none"))
        self.send_response(code)
        for k, v in headers.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body.encode())

    def do_POST(self):
        sent = self.rfile.read(int(self.headers["content-length"])).decode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(("%s|%s" % (sent, self.headers.get("cookie"))).encode())

    def log_message(self, *a):
        pass


def site():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, "http://127.0.0.1:%d" % server.server_port


def browser():
    server, base = site()
    w = lib.Web(base)
    assert w.open("/moved") == "home"
    assert refuses(lambda: w.open("/broken"), "500"), "a page with an error passed"
    assert refuses(lambda: w.open("/private"), "/login"), "the sign-in page in place of the page asked for passed"
    page = w.open("/login")
    assert w.cookies == {"session": "s1"}
    assert w.submit(page, "f", {"typed": "x"})[2] == "token=t&typed=x|session=s1"
    assert refuses(lambda: w.submit(page, "other"), "no form other")
    w.get("/gone")
    assert w.cookies == {}, "a cookie the site took away was kept"
    server.shutdown()


def visitor():
    server, base = site()

    class R:
        def __init__(self, base):
            self.base = base

    down = R("http://127.0.0.1:%d" % lib.free_port())
    v = lib.Visitor((down, R(base)), "/", {})
    time.sleep(0.5)
    assert v.leave() and v.calls > 1, "one release that answers is enough"
    for what, releases, path in (("nobody answers", (down,), "/"), ("the answer is an error", (R(base),), "/broken")):
        v = lib.Visitor(releases, path, {})
        time.sleep(0.5)
        assert not v.leave() and v.missed == v.calls, "a moment in which %s was not noticed" % what
    server.shutdown()


SERVE = """
import http.server, sys, threading, time

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()

    def log_message(self, *a):
        pass

server = http.server.HTTPServer(("localhost", int(sys.argv[1])), H)
threading.Thread(target=server.serve_forever, daemon=True).start()
time.sleep(float(sys.argv[2]))
sys.exit(int(sys.argv[3]))
"""


def release():
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(d + "/bin")
        os.makedirs(d + "/releases/1")
        with open(d + "/releases/1/env.sh", "w") as f:
            f.write('export RELEASE_DISTRIBUTION=name\nexport RELEASE_NODE="demo@127.0.0.1"\n')
        with open(d + "/bin/demo", "w") as f:
            f.write('#!/bin/sh\necho "refuses to boot: no key directory $SAMEN_REHEARSAL_SAID"\nexit 1\n')
        os.chmod(d + "/bin/demo", 0o755)
        r = lib.Release(d, "demo", {"SAMEN_REHEARSAL_SAID": "configured"}, d + "/tmp")
        assert refuses(lambda: r.start(5), "refuses to boot: no key directory configured"), "a release that did not start passed, or did not say why"
        assert refuses(lambda: r.eval("x"), "exit 1") and "refuses to boot" in r.eval("x", check=False)
        node = open(d + "/releases/1/env.sh").read()
        assert 'RELEASE_NODE="demo_%d@127.0.0.1"' % r.port in node and "RELEASE_DISTRIBUTION=name" in node
        assert r.refuses(5), "a release that ends at once with an error counts as started"
        # a release that answers for a moment before its check of the key store ends it, one that goes on, and one that ends without an error
        with open(d + "/serve.py", "w") as f:
            f.write(SERVE)
        for seconds, code, want in ((1, 1, True), (1, 0, False), (30, 1, None)):
            with open(d + "/bin/demo", "w") as f:
                f.write('#!/bin/sh\nif [ "$1" = stop ]; then kill "$(cat %s/pid)"; exit 0; fi\necho $$ > %s/pid\nexec python3 -I %s/serve.py $PORT %s %s\n' % (d, d, d, seconds, code))
            if want is None:
                assert refuses(lambda: r.refuses(3), "went on running"), "a release that goes on running counts as refused"
            else:
                assert r.refuses(20) is want, "answered for a moment, then ended with %s" % code


def verdict():
    assert refuses(lambda: lib.check("it holds", False, "what was seen"), "what was seen"), "a check that does not hold passed"
    assert refuses(lambda: lib.check("it holds", ""))
    lib.check("it holds", True)
    assert refuses(lambda: lib.archive("0" * 40, "/nonexistent"), "is not in this clone")


CASES = {f.__name__: f for f in (steps, order, day, statements, rows, chain, dry_run, one_set, edits, browser, visitor, release, verdict)}

if __name__ == "__main__":
    if sys.argv[1:2] == ["--list"]:
        print("\n".join(CASES))
        sys.exit(0)
    CASES[sys.argv[1]]()
    print("UPGRADE REHEARSAL SELF-TEST: %s passed" % sys.argv[1])
