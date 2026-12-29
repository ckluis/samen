#!/usr/bin/env python3
"""scripts/release_check X.Y.Z - is this commit ready to be tagged vX.Y.Z (ADR-062 section 5)?

It proves everything a release is but the tag, and changes nothing. A person makes the tag and pushes it.

  tag         vX.Y.Z is free, and higher than every tag there is
  commit      the work tree is clean and the commit is on main (the last main this checkout fetched from origin)
  full run    the whole `scripts/ci full` is green on this very commit: here (_ci/last.json) or in the nightly workflow (`gh api`)
  version     every package has the number X.Y.Z, and no dependency on Ash, AshPostgres, Spark, Ecto or Oban is an exact version
  changelog   CHANGELOG.md has a dated section X.Y.Z, nothing is left under Unreleased, and the section names the schema version
              and the tested versions of those five
  guide       docs/upgrade has the guide from the release before and its prompt, and its README lists them
  names       no schema step and no name of the release before has changed
  promise     docs/compatibility.md and the list of each package say what X.Y.Z promises: frozen by X.Y.Z, or open for a
              pre-release of 1.0

Every line is printed, also after a failure. Exit 0: ready. 1: something is missing. 2: no answer. A state that cannot be read is
missing. Python 3.9 stdlib only; `gh` only when there is no full run here.
"""
import json
import os
import re
import subprocess
import sys

REPO = os.path.abspath(os.environ.get("SAMEN_RELEASE_CHECK_REPO") or os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
SEMVER = re.compile(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$")
RANGED = ["ash", "ash_postgres", "spark", "ecto", "ecto_sql", "oban"]
NAMED = {"ash": "Ash", "ash_postgres": "AshPostgres", "spark": "Spark", "ecto": "Ecto", "oban": "Oban"}
OPEN = "Until 1.0 is released, nothing on this page is promised yet."
STEPS = "samen_core/priv/samen/schema/"
STEP_MODULES = "samen_core/lib/samen/schema/"
NAMES = "samen_core/priv/samen/reserved_abbrevs.json"


class Unknown(Exception):
    pass


def git(*args, ok=(0,)):
    p = subprocess.run(["git", "-C", REPO] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode not in ok:
        raise Unknown("git %s: %s" % (" ".join(args[:2]), p.stderr.decode(errors="replace").strip()[:300]))
    return p.returncode, p.stdout.decode(errors="replace")


def read(rel):
    try:
        with open(os.path.join(REPO, rel), encoding="utf-8") as f:
            return f.read()
    except OSError:
        return None


def order(version):
    """The order of SemVer: numbers before words in a pre-release, and a pre-release before its release."""
    m = SEMVER.match(version)
    if not m:
        return None
    pre = m.group(4)
    ids = tuple((0, int(i), "") if i.isdigit() else (1, 0, i) for i in pre.split(".")) if pre else ()
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)), 0 if pre else 1, ids)


def packages():
    return sorted(p.split("/")[0] for p in git("ls-files", "--", "samen_*/mix.exs")[1].split("\n") if p.count("/") == 1)


def releases():
    tags = [t[1:] for t in git("tag", "--list", "v*")[1].split()]
    return sorted((t for t in tags if order(t)), key=order)


def check_tag(v):
    have = releases()
    if v in have:
        return ["the tag v%s is there already" % v]
    return ["v%s is there already and is higher" % have[-1]] if have and order(have[-1]) > order(v) else []


def check_commit(_v):
    bad = []
    if git("status", "--porcelain")[1].strip():
        bad.append("the work tree has changes that are not committed")
    if git("rev-parse", "--verify", "--quiet", "origin/main", ok=(0, 1))[0] != 0:
        bad.append("origin/main is not known here: git fetch origin main")
    elif git("merge-base", "--is-ancestor", "HEAD", "origin/main", ok=(0, 1))[0] != 0:
        bad.append("HEAD is not on origin/main")
    return bad


def check_full_run(_v):
    head = git("rev-parse", "HEAD")[1].strip()
    try:
        last = json.loads(read("_ci/last.json") or "null")
    except ValueError:
        last = None
    if isinstance(last, dict) and last.get("mode") == "full" and last.get("head") == head and last.get("verdict") == "PASS" \
            and not any(last.get(k) for k in ("only", "also", "not_run", "deferred", "interrupted")) and " --" not in str(last.get("final_line")):
        return []
    m = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?$", git("remote", "get-url", "origin", ok=(0, 2, 128))[1].strip())
    if not m:
        return ["no green `scripts/ci full` of %s here, and origin is not on GitHub" % head[:12]]
    path = "repos/%s/actions/workflows/nightly.yml/runs?head_sha=%s&status=completed&per_page=50" % (m.group(1), head)
    try:
        p = subprocess.run(["gh", "api", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        runs = json.loads(p.stdout.decode())["workflow_runs"] if p.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired, ValueError, KeyError, TypeError):
        runs = None
    if not isinstance(runs, list):
        return ["no green `scripts/ci full` of %s here, and the nightly runs cannot be read" % head[:12]]
    if any(r.get("head_sha") == head and r.get("conclusion") == "success" for r in runs if isinstance(r, dict)):
        return []
    return ["no green full run of %s, neither here nor in the nightly workflow" % head[:12]]


def check_version(v):
    bad = []
    for p in packages():
        text = read(p + "/mix.exs")
        m = re.search(r'(?:@version |version: )"([^"]+)"', text)
        if not m or m.group(1) != v:
            bad.append("%s/mix.exs has the version %s" % (p, m.group(1) if m else "of no line the check knows"))
        bad += ["%s/mix.exs takes %s in one exact version" % (p, d) for d in RANGED if re.search(r'\{:%s,\s*"==' % d, text)]
    return bad


def locked():
    text = read("samen_core/mix.lock") or ""
    return {d: m.group(1) for d in NAMED for m in [re.search(r'^  "%s": \{:hex, :%s, "([^"]+)"' % (d, d), text, re.M)] if m}


def schema_version():
    """The newest step of the framework's own schema. A step that only adds columns has no snapshot in STEPS, so its module counts."""
    d = os.path.join(REPO, STEP_MODULES)
    return max([int(m.group(1)) for n in (os.listdir(d) if os.path.isdir(d) else []) for m in [re.match(r"v(\d+)\.ex$", n)] if m] or [0])


def check_changelog(v):
    text = read("CHANGELOG.md") or ""
    parts = re.split(r"^## ", text, flags=re.M)[1:]
    unreleased = [p for p in parts if p.startswith("[Unreleased]")]
    bad = ["there are entries under Unreleased"] if any(p.split("\n", 1)[1].strip() for p in unreleased if "\n" in p) else []
    mine = [p for p in parts if p.startswith("[%s]" % v)]
    if not mine:
        return bad + ["CHANGELOG.md has no section [%s]" % v]
    head, body = (mine[0].split("\n", 1) + [""])[:2]
    if not re.match(r"\[%s\] \S+ \d{4}-\d{2}-\d{2}$" % re.escape(v), head.strip()):
        bad.append("the section [%s] has no date" % v)
    n = schema_version()
    if not re.search(r"\bschema version %d\b" % n, body, re.I):
        bad.append("the section does not say \"schema version %d\"" % n)
    have = locked()
    for d, name in NAMED.items():
        if d not in have:
            bad.append("samen_core/mix.lock has no %s" % d)
        elif not re.search(r"\b%s %s(?![\w.-]*\d)" % (name, re.escape(have[d])), body):
            bad.append("the section does not name the tested version \"%s %s\"" % (name, have[d]))
    return bad


def before(v):
    lower = [r for r in releases() if order(r) < order(v)]
    if not lower:
        raise Unknown("this checkout has no tag of a release before: git fetch --tags")
    return lower[-1]


def check_guide(v):
    guide = "from-v%s.md" % before(v)
    index = read("docs/upgrade/README.md") or ""
    bad = ["docs/upgrade/%s%s is missing" % (d, guide) for d in ("", "prompts/") if not (read("docs/upgrade/" + d + guide) or "").strip()]
    return bad + ["docs/upgrade/README.md does not list %s%s" % (d, guide) for d in ("", "prompts/") if "](%s%s)" % (d, guide) not in index]


def check_names(v):
    tag = "v" + before(v)
    bad = []
    for path in git("ls-tree", "-r", "--name-only", tag, "--", STEPS)[1].split("\n"):
        if path and read(path) != git("show", "%s:%s" % (tag, path))[1]:
            bad.append("%s is not as %s released it" % (path, tag))
    if git("ls-tree", "--name-only", tag, "--", NAMES)[1].strip():
        old, new = json.loads(git("show", "%s:%s" % (tag, NAMES))[1]), json.loads(read(NAMES) or "{}")
        for part in ("abbrevs", "kernel"):
            now = new.get(part) or {}
            bad += ["the name %s (%s) of %s is gone or has another owner" % (a, o, tag) for a, o in sorted((old.get(part) or {}).items()) if now.get(a) != o]
    return bad


def check_promise(v):
    bad = []
    page = read("docs/compatibility.md")
    if page is None:
        return ["docs/compatibility.md is missing"]
    released = order(v) >= order("1.0.0")
    if released == (OPEN in page):
        bad.append("docs/compatibility.md %s that nothing is promised yet" % ("still says" if released else "does not say any more"))
    frozen = released and "-" not in v
    for p in packages():
        first = (read(p + "/priv/samen/public_surface.txt") or "").split("\n", 1)[0]
        if not first:
            bad.append("%s has no priv/samen/public_surface.txt" % p)
        elif frozen and first != "# frozen " + v:
            bad.append("the list of %s is not frozen by %s: mix samen.surface --freeze" % (p, v))
        elif not frozen and not released and first.startswith("# frozen "):
            bad.append("the list of %s is frozen, and %s promises nothing" % (p, v))
    return bad


CHECKS = [("tag", check_tag), ("commit", check_commit), ("full run", check_full_run), ("version", check_version), ("changelog", check_changelog),
          ("guide", check_guide), ("names", check_names), ("promise", check_promise)]


def main(argv):
    if len(argv) != 1 or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0 if argv in (["-h"], ["--help"]) else 2
    v = argv[0]
    if order(v) is None:
        print("release_check: %r is no version: X.Y.Z or X.Y.Z-rc.N, without a v" % v, file=sys.stderr)
        return 2
    if not packages():
        raise Unknown("%s holds no package" % REPO)
    failed = 0
    for name, check in CHECKS:
        try:
            bad = check(v)
        except (Unknown, ValueError) as e:
            bad = ["cannot be read: %s" % e]
        failed += bool(bad)
        print("%-10s %s" % (name, "MISSING" if bad else "ok"))
        for b in bad:
            print("             " + b)
    if failed:
        print("RELEASE CHECK (%s): NOT READY - %d of %d" % (v, failed, len(CHECKS)))
        return 1
    print("RELEASE CHECK (%s): READY - a person tags %s: git tag -a v%s" % (v, git("rev-parse", "--short=12", "HEAD")[1].strip(), v))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Unknown as e:
        print("release_check: %s" % e, file=sys.stderr)
        sys.exit(2)
