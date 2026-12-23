#!/usr/bin/env python3
"""scripts/dep_audit.py - every locked package of every mix project is free of known security advisories and not retired.

DATA. The signed Hex registry, `GET https://repo.hex.pm/packages/<name>`: the data `mix hex.audit` reads. A response is a
gzip of a `Signed` protobuf message (payload + RSA signature); the payload is a `Package` message: its releases (each with an
optional `retired` status and the indexes of the security advisories that affect it), its name, its repository and the
advisory records. Schema and signature scheme: hex_core as bundled in Hex 2.5.0 (`hex_registry.proto`: Signed, Package,
Release, RetirementStatus, SecurityAdvisory, enum RetirementReason; `hex_registry:verify/3` = RSA PKCS#1 v1.5 over the payload
with SHA-512). The public key is committed next to this script (dep_audit_hexpm_public_key.pem): it is byte-identical (modulo
the trailing newline) to the key shipped inside the Hex 2.5.0 archive (`hex_core:default_config()`, `repo_public_key`) and to
what https://repo.hex.pm/public_key serves, both compared on 2026-12-01. The signature is checked with `openssl dgst -sha512
-verify`; a missing openssl is a failure.

WHY NOT `mix hex.audit`. It loads the project, so it needs every dependency on disk, and Hex <= 2.5.x fails open: with the
registry unreachable it prints "Failed to fetch record ... (using cache instead)" and then "No retired or security advisory
packages found", exit 0 (reproduced with 2.5.0, cold and warm cache; fixed in Hex 2.6.0). This script reads the lockfiles
directly, so a clean checkout with no deps/ and no _build is audited, and it audits every lockfile in one pass.

FAIL HONEST. Any package whose registry data could not be fetched, decoded and verified (network error, status other than 200, a
redirect to another host or to http, gunzip or protobuf error, a bad or missing signature, a payload for another package or
repository, a locked release the registry does not list, an advisory index out of range, a missing required field), a lock that
is not in the exact shape Mix writes, a non-hexpm package, a project with neither a lock nor an empty `deps` list, or no tracked
mix.exs at all, FAILS the step. Only a public package name and a generic client name are sent.
A request the network or the registry's own failure (5xx) stopped is made again, twice at most; an answer is judged once, whatever it says.

  SAMEN_DEP_AUDIT_REPO      audit this repository instead of the one the script lives in
  SAMEN_DEP_AUDIT_REGISTRY  registry base URL instead of https://repo.hex.pm
  Both are test-only seams of scripts/ci_test.sh, refused unless SAMEN_CI_SELFTEST=ci_test.sh (which only that script sets
  and the driver strips from every step).
"""
import gzip
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

DEFAULT_REGISTRY = "https://repo.hex.pm"
UA = "dependency-audit-script"
RETRY_WAITS_S = (1, 4)
TRANSIENT = ("registry unreachable", "HTTP 5")
WORKERS = 8
TIMEOUT_S = 30
MAX_BODY = 32 * 1024 * 1024
HERE = os.path.dirname(os.path.abspath(__file__))
KEY = os.path.join(HERE, "dep_audit_hexpm_public_key.pem")

for _seam in ("SAMEN_DEP_AUDIT_REPO", "SAMEN_DEP_AUDIT_REGISTRY"):
    if os.environ.get(_seam) and os.environ.get("SAMEN_CI_SELFTEST") != "ci_test.sh":
        sys.stderr.write("DEP_AUDIT: %s is a test-only seam of scripts/ci_test.sh and is refused outside it\n" % _seam)
        sys.exit(2)
ROOT = os.environ.get("SAMEN_DEP_AUDIT_REPO") or os.path.abspath(os.path.join(HERE, ".."))
REGISTRY = os.environ.get("SAMEN_DEP_AUDIT_REGISTRY") or DEFAULT_REGISTRY

# a lock entry exactly as Mix writes it: `  "app": {:hex, :package, "version", "checksum", [:mix], [deps], "repo", "checksum"},` where a
# dependency is `{:name, "requirement", [hex: :name, repo: "repo", optional: false]}`; nothing else fits on the line
_DEP = r'\{:[A-Za-z0-9_]+, "[^"]*", \[hex: :[A-Za-z0-9_]+, repo: "[^"]*", optional: (?:true|false)\]\}'
LOCK_ENTRY = re.compile(r'^  "([A-Za-z0-9_]+)": \{:hex, :([A-Za-z0-9_]+), "([^"]+)", "[0-9a-f]+", '
                        r'\[(?::[a-z0-9_]+(?:, :[a-z0-9_]+)*)\], \[(?:' + _DEP + r'(?:, ' + _DEP + r')*)?\], "([^"]+)", "[0-9a-f]+"\},$')
RETIREMENT = {0: "other", 1: "invalid", 2: "security", 3: "deprecated", 4: "renamed"}
SEVERITY = {0: "UNRATED", 1: "LOW", 2: "MEDIUM", 3: "HIGH", 4: "CRITICAL"}


# ---- protobuf (proto2 wire format, strict) ------------------------------------------------------------------------------
def varint(b, i):
    r = s = 0
    while True:
        if i >= len(b) or s > 63:
            raise ValueError("truncated or oversized varint")
        x = b[i]
        i += 1
        r |= (x & 0x7F) << s
        s += 7
        if x < 0x80:
            return r, i


def fields(b):
    """-> [(field number, wire type, value)]; value is an int (varint) or bytes."""
    i, out = 0, []
    while i < len(b):
        k, i = varint(b, i)
        f, w = k >> 3, k & 7
        if f == 0:
            raise ValueError("field number 0")
        if w == 0:
            v, i = varint(b, i)
        elif w == 2:
            n, i = varint(b, i)
            if i + n > len(b):
                raise ValueError("truncated field %d" % f)
            v, i = b[i:i + n], i + n
        elif w in (1, 5):
            n = 8 if w == 1 else 4
            if i + n > len(b):
                raise ValueError("truncated field %d" % f)
            v, i = b[i:i + n], i + n
        else:
            raise ValueError("unsupported wire type %d" % w)
        out.append((f, w, v))
    return out


def text(v, w=2):
    if w != 2:
        raise ValueError("a string field is not length-delimited")
    return v.decode("utf-8")


def one(fs, num, required, what):
    vs = [(w, v) for f, w, v in fs if f == num]
    if len(vs) > 1:
        raise ValueError("%s appears more than once" % what)
    if not vs:
        if required:
            raise ValueError("%s is missing" % what)
        return None
    return vs[0]


def decode_package(payload):
    """Package{releases=1, name=2, repository=3, advisories=4} -> (name, repository, {version: (retired, [advisory index])}, advisories)."""
    top = fields(payload)
    name = text(*reversed(one(top, 2, True, "package name")))
    repo = text(*reversed(one(top, 3, True, "package repository")))
    advisories = []
    for f, w, v in top:
        if f != 4:
            continue
        if w != 2:
            raise ValueError("advisory is not a message")
        a = fields(v)
        aid = text(*reversed(one(a, 1, True, "advisory id")))
        summary = text(*reversed(one(a, 2, True, "advisory summary")))
        sev = one(a, 4, False, "advisory severity")
        if sev is not None and (sev[0] != 0 or sev[1] not in SEVERITY):
            raise ValueError("advisory %s has an unknown severity" % aid)
        advisories.append((aid, summary, SEVERITY[sev[1]] if sev else "UNRATED"))
    releases = {}
    for f, w, v in top:
        if f != 1:
            continue
        if w != 2:
            raise ValueError("release is not a message")
        r = fields(v)
        version = text(*reversed(one(r, 1, True, "release version")))
        one(r, 2, True, "release %s inner_checksum" % version)
        if version in releases:
            raise ValueError("release %s listed twice" % version)
        retired = None
        rs = one(r, 4, False, "release %s retirement" % version)
        if rs is not None:
            if rs[0] != 2:
                raise ValueError("retirement of %s is not a message" % version)
            rf = fields(rs[1])
            reason = one(rf, 1, True, "retirement reason of %s" % version)
            if reason[0] != 0 or reason[1] not in RETIREMENT:
                raise ValueError("retirement of %s has an unknown reason" % version)
            msg = one(rf, 2, False, "retirement message of %s" % version)
            retired = (RETIREMENT[reason[1]], text(*reversed(msg)) if msg else "")
        idx = []
        for f2, w2, v2 in r:
            if f2 != 6:
                continue
            if w2 == 0:
                idx.append(v2)
            elif w2 == 2:                       # packed form
                j = 0
                while j < len(v2):
                    n, j = varint(v2, j)
                    idx.append(n)
            else:
                raise ValueError("advisory index of %s has wire type %d" % (version, w2))
        for n in idx:
            if n >= len(advisories):
                raise ValueError("release %s names advisory %d of %d" % (version, n, len(advisories)))
        releases[version] = (retired, sorted(set(idx)))
    return name, repo, releases, advisories


# ---- fetching and verifying ------------------------------------------------------------------------------------------------
class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect is followed only within the same scheme and host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        a, b = urllib.parse.urlsplit(req.full_url), urllib.parse.urlsplit(newurl)
        if (a.scheme, a.netloc) != (b.scheme, b.netloc):
            raise urllib.error.URLError("redirect to %s://%s refused" % (b.scheme, b.netloc))
        return super().redirect_request(req, fp, code, msg, headers, newurl)


OPENER = urllib.request.build_opener(SameOriginRedirect)


def verify_signature(payload, signature):
    openssl = shutil.which("openssl")
    if not openssl:
        raise ValueError("openssl is not installed, so the registry signature cannot be verified")
    with tempfile.TemporaryDirectory() as d:
        pf, sf = os.path.join(d, "payload"), os.path.join(d, "signature")
        open(pf, "wb").write(payload)
        open(sf, "wb").write(signature)
        r = subprocess.run([openssl, "dgst", "-sha512", "-verify", KEY, "-signature", sf, pf], capture_output=True, text=True)
    if r.returncode != 0 or "Verified OK" not in r.stdout:
        raise ValueError("the registry signature does not verify")


def identity_problem(pname, prepo, name):
    """The payload must be the package asked for, from the hexpm repository (a signed payload of another package or of an
    organization repository must never be read as this one)."""
    if (pname, prepo) != (name, "hexpm"):
        return "payload is for %s/%s, not hexpm/%s" % (prepo, pname, name)
    return None


def fetch_package(name):
    """-> (releases, advisories, None) or (None, None, reason). Anything unforeseen is a reason, never a traceback."""
    try:
        for wait in RETRY_WAITS_S:
            got = fetch_package_unchecked(name)
            if not (got[2] or "").startswith(TRANSIENT) or "redirect to" in got[2]:
                return got
            time.sleep(wait)
        return fetch_package_unchecked(name)
    except Exception as e:  # the worker boundary: one package must never take the whole step down with a traceback
        return None, None, "could not be processed (%s: %s)" % (type(e).__name__, e)


def fetch_package_unchecked(name):
    url = "%s/packages/%s" % (REGISTRY.rstrip("/"), name)
    if not url.startswith(("https://", "http://127.0.0.1:")):
        return None, None, "registry URL must be https"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Encoding": "identity"})
        with OPENER.open(req, timeout=TIMEOUT_S) as r:
            if r.status != 200:
                return None, None, "HTTP %d from the registry" % r.status
            body = r.read(MAX_BODY + 1)
        if len(body) > MAX_BODY:
            return None, None, "response is larger than %d bytes" % MAX_BODY
    except urllib.error.HTTPError as e:
        return None, None, "HTTP %d from the registry" % e.code
    except Exception as e:  # URLError, timeout, reset, refused redirect ...
        return None, None, "registry unreachable (%s)" % (getattr(e, "reason", None) or e)
    try:
        signed = fields(gzip.decompress(body))
        pw, payload = one(signed, 1, True, "signed payload")
        sw, signature = one(signed, 2, True, "signature")
        if pw != 2 or sw != 2:
            raise ValueError("the signed envelope has the wrong wire type")
        verify_signature(payload, signature)
        pname, prepo, releases, advisories = decode_package(payload)
        wrong = identity_problem(pname, prepo, name)
        if wrong:
            return None, None, wrong
    except (ValueError, OSError, EOFError) as e:          # gzip.BadGzipFile is an OSError
        return None, None, "registry response rejected: %s" % e
    return releases, advisories, None


def findings(name, version, releases, advisories):
    if version not in releases:
        raise ValueError("the registry does not list release %s" % version)
    retired, idx = releases[version]
    out = ["%s %s - %s (%s) %s" % (name, version, advisories[i][0], advisories[i][2], advisories[i][1]) for i in idx]
    if retired is not None:
        out.append("%s %s - retired (%s) %s" % (name, version, retired[0], retired[1]))
    return out


# ---- versions and requirements (only for the floor check) ------------------------------------------------------------------
def parse_version(s):
    m = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?', s.strip())
    if not m:
        raise ValueError("unreadable version %r" % s)
    pre = m.group(4)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3))), (None if pre is None else
                                                                 [(0, int(i), "") if i.isdigit() else (1, 0, i) for i in pre.split(".")])


def vkey(s):
    core, pre = parse_version(s)
    return core, (1,) if pre is None else (0, tuple(pre))


def lower_bound(req):
    """Lowest version a requirement string can allow (a lower bound is all the floor check needs). A requirement it cannot bound
    (a bare version, `!=`, anything else) is an error, never a guess."""
    best_or = None
    for alt in req.split(" or "):
        lo = (0, 0, 0)
        for part in alt.split(" and "):
            m = re.fullmatch(r'\s*(~>|>=|>|==|<=|<)\s*(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-\S+)?\s*', part)
            if not m:
                raise ValueError("requirement %r cannot be bounded by the floor check" % req)
            op, a, b, c = m.groups()
            if op in ("~>", ">=", ">", "=="):
                lo = max(lo, (int(a), int(b or 0), int(c or 0)))
        best_or = lo if best_or is None else min(best_or, lo)
    return best_or


# ---- the repository ---------------------------------------------------------------------------------------------------------
def clean_env():
    """git must see this repository and nothing a caller exported: every GIT_* variable (GIT_DIR, GIT_INDEX_FILE, ...) is dropped."""
    return {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}


def git(*args, stdin=None):
    return subprocess.run(["git", "-C", ROOT] + list(args), capture_output=True, text=True, env=clean_env(), input=stdin)


def project_dirs():
    """Every tracked mix.exs, cross-checked against the disk: a mix.exs under the repository that git neither tracks nor ignores
    (deps/, _build/, node_modules/ and .git are not searched) is a project nobody audits, so it fails the step."""
    r = git("ls-files", "--", "mix.exs", "*/mix.exs")
    if r.returncode != 0:
        print("DEP_AUDIT: FAILED - git ls-files failed: %s" % r.stderr.strip())
        sys.exit(1)
    tracked = sorted(re.sub(r'/?mix\.exs$', '', p) for p in r.stdout.split())
    on_disk = set()
    for d, dirs, files in os.walk(ROOT):
        dirs[:] = [x for x in dirs if x not in (".git", "deps", "_build", "node_modules")]
        if "mix.exs" in files:
            rel = os.path.relpath(d, ROOT)
            on_disk.add("" if rel == "." else rel.replace(os.sep, "/"))
    extra = sorted(on_disk - set(tracked))
    unlisted = []
    for x in extra:
        path = (x + "/mix.exs") if x else "mix.exs"
        if git("check-ignore", "-q", "--", path).returncode != 0:
            unlisted.append(path)
    return tracked, unlisted


def strip_comments(src):
    out = []
    for line in src.split("\n"):
        instr, esc, cut = False, False, len(line)
        for i, ch in enumerate(line):
            if instr:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    instr = False
            elif ch == '"':
                instr = True
            elif ch == "#":
                cut = i
                break
        out.append(line[:cut])
    return "\n".join(out)


def _match(s, i, open_, close):
    """index of the bracket closing the one at s[i], skipping strings"""
    depth, instr, esc = 0, False, False
    while i < len(s):
        ch = s[i]
        if instr:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                instr = False
        elif ch == '"':
            instr = True
        elif ch in "[{(":
            depth += 1
        elif ch in "]})":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise ValueError("unbalanced brackets in mix.exs")


def _split_top(s):
    parts, depth, instr, esc, cur = [], 0, False, False, ""
    for ch in s:
        if instr:
            cur += ch
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                instr = False
            continue
        if ch == '"':
            instr = True
        elif ch in "[{(":
            depth += 1
        elif ch in "]})":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        parts.append(cur.strip())
    return parts


def parse_deps(src):
    """The entries of the `deps` function of a mix.exs, comments stripped: [{name, req, counts, override}]. `counts` is False for an
    entry whose requirement does not reach dependents (only:, targets:, optional: true), `own_counts` is False for one that does not bound the
    project's own lock (only:, targets:; an `optional: true` requirement does bound it) and `req` None for a path/git dependency.
    A deps function this cannot read (not exactly one, not a literal list of tuples) is an error."""
    s = strip_comments(src)
    if not re.search(r'\bdeps:\s*deps\(\)', s):
        raise ValueError("project/0 does not use `deps: deps()`")
    defs = list(re.finditer(r'\bdefp?\s+deps(?:\(\))?\s+do\b', s))
    if len(defs) != 1:
        raise ValueError("expected one `deps` function, found %d" % len(defs))
    i = defs[0].end()
    while i < len(s) and s[i].isspace():
        i += 1
    if i >= len(s) or s[i] != "[":
        raise ValueError("the deps function is not a literal list")
    j = _match(s, i, "[", "]")
    if not re.match(r'\s*end\b', s[j + 1:]):
        raise ValueError("the deps function is not only a literal list")
    entries = []
    for el in _split_top(s[i + 1:j]):
        if not (el.startswith("{") and el.endswith("}")):
            raise ValueError("a deps entry is not a tuple: %s" % el[:40])
        parts = _split_top(el[1:-1])
        m = re.fullmatch(r':([a-z_0-9]+)', parts[0]) if parts else None
        if not m:
            raise ValueError("a deps entry has no atom name: %s" % el[:40])
        req = None
        if len(parts) > 1 and parts[1].startswith('"') and parts[1].endswith('"'):
            req = parts[1][1:-1]
        opts = " ".join(parts[2 if req is not None else 1:])
        counts = req is not None and not re.search(r'\bonly:|\btargets:|\boptional:\s*true', opts)
        own_counts = req is not None and not re.search(r'\bonly:|\btargets:', opts)
        entries.append({"name": m.group(1), "req": req, "counts": counts, "own_counts": own_counts,
                        "override": bool(re.search(r'\boverride:\s*true', opts))})
    return entries


def read_mix(path):
    return open(path, encoding="utf-8").read()


def read_project(p):
    """-> ([(package, version)], problem or None). The lock must be exactly the file Mix writes."""
    d = os.path.join(ROOT, p)
    try:
        mix = read_mix(os.path.join(d, "mix.exs"))
        deps = parse_deps(mix)
    except (OSError, UnicodeDecodeError, ValueError) as e:
        return [], "mix.exs cannot be read for audit (%s)" % e
    lock = os.path.join(d, "mix.lock")
    if not os.path.isfile(lock):
        if not deps:
            return [], None
        return [], "no mix.lock, and mix.exs declares dependencies: nothing to audit"
    try:
        lines = open(lock, encoding="utf-8").read().split("\n")
    except (OSError, UnicodeDecodeError) as e:
        return [], "cannot read mix.lock (%s)" % e
    if len(lines) < 3 or lines[0] != "%{" or lines[-2] != "}" or lines[-1] != "":
        return [], "mix.lock is not in the shape Mix writes (`%{`, one entry per line, `}`), so it cannot be audited"
    entries, seen = [], set()
    for ln in lines[1:-2]:
        m = LOCK_ENTRY.match(ln)
        if not m:
            return [], "mix.lock line cannot be audited (a git or path entry, or a shape Mix does not write): %s" % ln.strip()[:90]
        app, pkg, ver, repo = m.groups()
        if repo != "hexpm":
            return [], 'locked package %s comes from repository "%s", which this check cannot audit' % (pkg, repo)
        if app in seen:
            return [], "mix.lock lists %s twice" % app
        seen.add(app)
        entries.append((pkg, ver))
    if not entries and deps:
        return [], "mix.lock has no entries but mix.exs declares dependencies"
    return entries, None


def floor_problems(projects, locked, data):
    """For every package that has ANY advisory in the registry, or a release retired for security, and is locked by a project that
    ships (not a spike), the requirements that reach that project must keep it above the first release without one: the first
    non-retired release after the last affected or security-retired release. A requirement reaches a project when it is the project's
    own (an `override: true` one replaces all others; an `optional: true` one counts, for the project's own lockfile only), or one of
    samen_core's / samen_web's that does not stop at them (`only:`, `targets:`, `optional: true`), the latter two only when the project
    has a dep tuple for them. Else a host could resolve an
    affected release that today's lock happens not to hold."""
    out = {}
    cache = {}

    def deps_of(proj):
        if proj not in cache:
            cache[proj] = parse_deps(read_mix(os.path.join(ROOT, proj, "mix.exs")))
        return cache[proj]

    for p in projects:
        if p.startswith("spikes/") or not locked.get(p):
            continue
        try:
            own = deps_of(p)
            names = {e["name"] for e in own}
            inherited = []
            if p != "samen_core" and "samen_core" in names:
                inherited.append(deps_of("samen_core"))
            if p != "samen_web" and "samen_web" in names:
                inherited.append(deps_of("samen_web"))
            for pkg, ver in locked[p]:
                releases, advisories = data[pkg]
                hit = [v for v, (ret, idx) in releases.items() if idx or (ret is not None and ret[0] == "security")]
                if not hit:
                    continue
                last = max(hit, key=vkey)
                fixed = [v for v, (ret, _) in releases.items() if vkey(v) > vkey(last) and ret is None]
                if not fixed:
                    continue
                first_fixed = min(fixed, key=vkey)
                mine = [e for e in own if e["name"] == pkg and e["req"] is not None]
                override = [e for e in mine if e["override"]]
                if override:
                    reqs = override
                else:
                    reqs = [e for e in mine if e["own_counts"]] + [e for ds in inherited for e in ds
                                                                if e["name"] == pkg and e["req"] is not None and e["counts"]
                                                                and not e["override"]]
                lo = max([lower_bound(e["req"]) for e in reqs], default=(0, 0, 0))
                if (lo, (1,)) < (parse_version(first_fixed)[0], (1,)):
                    out.setdefault(p, []).append(
                        "%s has advisories or security retirements up to %s and no requirement that reaches this project keeps it "
                        "at or above %s (lowest allowed: %s)" % (pkg, last, first_fixed, ".".join(map(str, lo))))
        except (ValueError, OSError, UnicodeDecodeError) as e:
            out.setdefault(p, []).append("the floor check cannot read this project's requirements: %s" % e)
    return out


def main():
    projects, unlisted = project_dirs()
    if not projects:
        print("DEP_AUDIT: FAILED - no tracked mix.exs found under the repository (nothing to audit is not a pass)")
        return 1
    if unlisted:
        print("DEP_AUDIT: FAILED - a mix.exs on disk that git neither tracks nor ignores is not audited: %s" % ", ".join(unlisted))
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
    data = {n: (r, a) for n, (r, a, why) in results.items() if why is None}
    failed = 0
    floors = floor_problems(projects, locked, data) if not any(why for _, _, why in results.values()) else {}
    for p in projects:
        msgs = list(problems.get(p, [])) + floors.get(p, [])
        for pkg, ver in locked[p]:
            releases, advisories, why = results[pkg]
            if why is not None:
                msgs.append("%s %s - could not be audited: %s" % (pkg, ver, why))
                continue
            try:
                msgs.extend(findings(pkg, ver, releases, advisories))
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
        print("DEP_AUDIT: FAILED - %d of %d mix projects have an advisory, a retired package, a missing floor, or could not be audited"
              % (failed, len(projects)))
        return 1
    print("DEP_AUDIT: OK - %d mix projects, %d locked packages, no advisories, no retired packages (root %s)" % (
        len(projects), sum(len(e) for e in locked.values()), ROOT))
    return 0


if __name__ == "__main__":
    sys.exit(main())
