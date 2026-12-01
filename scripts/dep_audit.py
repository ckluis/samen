#!/usr/bin/env python3
"""scripts/dep_audit.py - every locked package of every mix project is free of known security advisories and not retired.

The data is Hex's own: GET <api>/packages/<name> of hex.pm (the same registry `mix hex.audit` reads) returns, per package,
`security_advisories` (each with the affected version ranges) and `retirements` (version -> reason). The lockfiles are
read directly, so nothing is fetched, compiled or loaded: the step needs no deps/ and no _build, and cannot race a step that
runs `mix deps.get` in the same directory. Why not `mix hex.audit`: it loads the project (so it needs every dependency on
disk) and FAILS OPEN - with hex.pm unreachable it prints "Failed to fetch record ... (using cache instead)" and then
"No retired or security advisory packages found", exit 0 (reproduced with Hex 2.5.0, cold and warm cache).

Fail honest: any package whose data could not be fetched fresh (network error, HTTP status other than 200, rate limit,
unparseable body, a body for another package, a registry that does not know the locked version), a lock entry this script
cannot read, a non-hexpm package, or a project with neither a lock nor an empty dependency list, FAILS the step.
Requests carry only a public package name and a generic client name. No retry: a rate limit is honoured by waiting for
the window the server announced BEFORE the next request; a response that is nonetheless an error is a failure.

  SAMEN_DEP_AUDIT_REPO  audit this repository instead of the one the script lives in (the self-test)
  SAMEN_DEP_AUDIT_API   registry base URL instead of https://hex.pm/api: a test-only seam, refused unless
                        SAMEN_CI_SELFTEST=ci_test.sh (which only scripts/ci_test.sh sets and the driver strips)
"""
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

DEFAULT_API = "https://hex.pm/api"
UA = "dependency-audit-script"
WORKERS = 4
TIMEOUT_S = 30
MAX_WAIT_S = 65

ROOT = os.environ.get("SAMEN_DEP_AUDIT_REPO") or os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
API = os.environ.get("SAMEN_DEP_AUDIT_API") or DEFAULT_API
if os.environ.get("SAMEN_DEP_AUDIT_API") and os.environ.get("SAMEN_CI_SELFTEST") != "ci_test.sh":
    sys.stderr.write("DEP_AUDIT: SAMEN_DEP_AUDIT_API is a test-only seam of scripts/ci_test.sh and is refused outside it\n")
    sys.exit(2)

ENTRY = re.compile(r'^\s+"[^"]+": \{', re.M)
HEX_ENTRY = re.compile(r'^\s+"([^"]+)": \{:hex, :([A-Za-z0-9_]+), "([^"]+)", "[0-9a-f]*", \[[^\]]*\], \[.*\], "([^"]+)"(?:, "[0-9a-f]*")?\},?\s*$',
                       re.M)
EMPTY_DEPS = re.compile(r'defp?\s+deps(?:\(\))?\s+do\s*\[\s*\]\s*end')


# ---- versions (semver precedence, as the advisory ranges use it) --------------------------------------------------------
def parse_version(s):
    m = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?', s.strip())
    if not m:
        raise ValueError("unreadable version %r" % s)
    pre = m.group(4)
    ids = None if pre is None else [(0, int(i)) if i.isdigit() else (1, i) for i in pre.split(".")]
    return (int(m.group(1)), int(m.group(2)), int(m.group(3))), ids


def cmp_version(a, b):
    (ca, pa), (cb, pb) = parse_version(a), parse_version(b)
    if ca != cb:
        return -1 if ca < cb else 1
    if pa is None and pb is None:
        return 0
    if pa is None:
        return 1          # a release is above its own pre-releases
    if pb is None:
        return -1
    if pa == pb:
        return 0
    return -1 if pa < pb else 1


def in_range(version, expr):
    """`>= 1.0.0 and < 1.2.3`: comparators joined by `and`. Anything else is an error, never a silent 'not affected'."""
    for part in expr.split(" and "):
        m = re.fullmatch(r'\s*(>=|<=|==|>|<)\s*(\S+)\s*', part)
        if not m:
            raise ValueError("unreadable affected range %r" % expr)
        op, bound = m.groups()
        c = cmp_version(version, bound)
        if not {">=": c >= 0, "<=": c <= 0, "==": c == 0, ">": c > 0, "<": c < 0}[op]:
            return False
    return True


# ---- the registry --------------------------------------------------------------------------------------------------------
class Pace:
    """Honour the rate-limit window the server announces (x-ratelimit-remaining / -reset) before the next request."""

    def __init__(self):
        self.lock = threading.Lock()
        self.remaining = None
        self.reset = None

    def before(self):
        with self.lock:
            if self.remaining is not None and self.remaining <= WORKERS and self.reset:
                wait = self.reset - time.time() + 1
                if wait > 0:
                    if wait > MAX_WAIT_S:
                        raise RuntimeError("rate-limit window of %ds exceeds %ds" % (wait, MAX_WAIT_S))
                    time.sleep(wait)
                self.remaining = None

    def after(self, headers):
        try:
            rem, reset = int(headers.get("x-ratelimit-remaining")), int(headers.get("x-ratelimit-reset"))
        except (TypeError, ValueError):
            return
        with self.lock:
            self.remaining = rem if self.remaining is None else min(self.remaining, rem)
            self.reset = reset


PACE = Pace()


def fetch_package(name):
    """-> (data, None) or (None, reason). Only a 200 JSON body that is about THIS package and has the shape we read counts."""
    url = "%s/packages/%s" % (API.rstrip("/"), name)
    try:
        PACE.before()
        req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/json", "Cache-Control": "no-cache"})
        with urllib.request.urlopen(req, timeout=TIMEOUT_S) as r:
            PACE.after(r.headers)
            status, body = r.status, r.read()
    except urllib.error.HTTPError as e:
        PACE.after(e.headers)
        return None, "HTTP %d from the registry" % e.code
    except Exception as e:  # URLError, timeout, reset, ...
        return None, "registry unreachable (%s)" % (getattr(e, "reason", None) or e)
    if status != 200:
        return None, "HTTP %d from the registry" % status
    try:
        d = json.loads(body)
    except ValueError:
        return None, "unparseable response"
    if not isinstance(d, dict) or d.get("name") != name:
        return None, "response is not about package %s" % name
    if not isinstance(d.get("security_advisories"), list) or not isinstance(d.get("retirements"), dict) \
            or not isinstance(d.get("releases"), list):
        return None, "response lacks security_advisories / retirements / releases"
    return d, None


def findings(name, version, data):
    """Everything wrong with name@version according to `data`; raises on a record it cannot read."""
    if version not in {r.get("version") for r in data["releases"] if isinstance(r, dict)}:
        raise ValueError("the registry does not list release %s" % version)
    out = []
    for a in data["security_advisories"]:
        if a.get("withdrawn_at"):
            continue
        if any(in_range(version, expr) for expr in a["affected"]):
            out.append("%s %s - %s (%s) %s" % (name, version, a["id"], str(a.get("cvss_rating") or "unrated").upper(),
                                              a.get("summary", "")))
    ret = data["retirements"].get(version)
    if ret is not None:
        out.append("%s %s - retired (%s) %s" % (name, version, ret.get("reason"), ret.get("message") or ""))
    return out


# ---- the repository -------------------------------------------------------------------------------------------------------
def project_dirs():
    r = subprocess.run(["git", "-C", ROOT, "ls-files", "--", "mix.exs", "*/mix.exs"], capture_output=True, text=True)
    if r.returncode != 0:
        print("DEP_AUDIT: FAILED - git ls-files failed: %s" % r.stderr.strip())
        sys.exit(1)
    return sorted(re.sub(r'/?mix\.exs$', '', p) for p in r.stdout.split())


def read_project(p):
    """-> ([(package, version)], problem or None)."""
    d = os.path.join(ROOT, p)
    lock = os.path.join(d, "mix.lock")
    if not os.path.isfile(lock):
        try:
            src = open(os.path.join(d, "mix.exs"), encoding="utf-8").read()
        except OSError as e:
            return [], "cannot read mix.exs (%s)" % e
        if EMPTY_DEPS.search(src):
            return [], None
        return [], "no mix.lock, and mix.exs does not declare an empty dependency list: nothing to audit"
    try:
        text = open(lock, encoding="utf-8").read()
    except OSError as e:
        return [], "cannot read mix.lock (%s)" % e
    entries = []
    for m in HEX_ENTRY.finditer(text):
        _, pkg, ver, repo = m.groups()
        if repo != "hexpm":
            return [], 'locked package %s comes from repository "%s", which this check cannot audit' % (pkg, repo)
        entries.append((pkg, ver))
    n = len(ENTRY.findall(text))
    if n != len(entries):
        return [], "mix.lock has %d entries but %d are hex packages this check can read (git or path entries, or a format it does not know)" % (n, len(entries))
    return entries, None


def main():
    projects = project_dirs()
    if not projects:
        print("DEP_AUDIT: FAILED - no tracked mix.exs found under the repository (nothing to audit is not a pass)")
        return 1
    locked, problems = {}, {}
    for p in projects:
        entries, problem = read_project(p)
        locked[p] = entries
        if problem:
            problems[p] = [problem]
    names = sorted({pkg for es in locked.values() for pkg, _ in es})
    with ThreadPoolExecutor(max_workers=WORKERS) as ex:
        results = dict(zip(names, ex.map(fetch_package, names)))
    unfetched = {n: why for n, (d, why) in results.items() if d is None}
    failed = 0
    for p in projects:
        msgs = list(problems.get(p, []))
        for pkg, ver in locked[p]:
            data, why = results[pkg]
            if data is None:
                msgs.append("%s %s - could not be audited: %s" % (pkg, ver, why))
                continue
            try:
                msgs.extend(findings(pkg, ver, data))
            except ValueError as e:
                msgs.append("%s %s - could not be audited: %s" % (pkg, ver, e))
        label = p or "."
        if msgs:
            failed += 1
            print("DEP_AUDIT: %s - FAILED" % label)
            for m in sorted(set(msgs)):
                print("    " + m)
        elif not locked[p]:
            print("DEP_AUDIT: %s - ok (declares no dependencies)" % label)
        else:
            print("DEP_AUDIT: %s - ok (%d locked packages)" % (label, len(locked[p])))
    if failed:
        print("DEP_AUDIT: FAILED - %d of %d mix projects have an advisory, a retired package, or could not be audited" % (failed, len(projects)))
        return 1
    print("DEP_AUDIT: OK - %d mix projects, %d locked packages, no advisories, no retired packages" % (
        len(projects), sum(len(e) for e in locked.values())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
