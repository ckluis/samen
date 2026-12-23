#!/usr/bin/env python3
"""scripts/break_tiers.py - which break-the-code checks run before a merge, and which run after it (ADR-053 section 8).

  break_tiers.py sabotages (--changed REF | --merged-since REF)   one line per selected patch: <before|after> TAB <patch> TAB <why>
  break_tiers.py targets   (--changed REF | --merged-since REF)   reads watch-list paths on stdin, prints the selected ones:
                                                                  <path> TAB <all | first-last,first-last... | none>, the lines
                                                                  whose mutants run before the merge

A change selects (as `sabotage.sh --changed` and `mutate.sh --changed` do) every sabotage and every watch-list mutant of a file it
touches. BEFORE the merge run those that meet what it touched:
  patch    the sabotage's own file is added or edited,
  test     the change alters the test the sabotage names (MUST_FAIL), or a helper, setup or tag that test uses,
  region   the sabotage edits, or the mutant sits in, a function or DSL block the change edits (scripts/break_regions.py).
Every other selected one runs AFTER it: `--merged-since` selects both, over every path any merge since REF touched.

THE CONTRACTS (cases TIERSEL, TIERREGION, TIERTEST and TIERDEFER of scripts/ci_test.sh; do not weaken any of them):
  - what cannot be decided counts as the whole file, so it runs before the merge;
  - `before` and `after` together are the whole selection: nothing is dropped, only labelled.

Python 3.9 stdlib only.
"""
import importlib.util
import os
import re
import subprocess
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
PATCHES = "scripts/sabotages"
_spec = importlib.util.spec_from_file_location("break_regions", os.path.join(REPO, "scripts", "break_regions.py"))
regions = importlib.util.module_from_spec(_spec)
sys.dont_write_bytecode = True
_spec.loader.exec_module(regions)


class TierError(Exception):
    pass


def git(*args, ok=(0,)):
    p = subprocess.run(["git", "-C", REPO] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode not in ok:
        raise TierError("git %s failed: %s" % (" ".join(args), p.stderr.decode(errors="replace").strip()))
    return p.stdout.decode(errors="surrogateescape")


def read_now(path):
    try:
        with open(os.path.join(REPO, path), errors="surrogateescape") as f:
            return f.read()
    except (OSError, IsADirectoryError):
        return None


class Base(object):
    """The files as REF has them (None for a path REF does not have)."""

    def __init__(self, ref):
        self.sha = git("rev-parse", "--verify", "-q", ref + "^{commit}", ok=(0, 1)).strip()
        if not self.sha:
            raise TierError("%s is not a commit in this clone" % ref)
        self.paths = set(p for p in git("ls-tree", "-r", "-z", "--name-only", self.sha).split("\0") if p)

    def read(self, path):
        return git("show", "%s:%s" % (self.sha, path)) if path in self.paths else None


# -- the sabotages ---------------------------------------------------------------------------------------------------------------
class Patch(object):
    def __init__(self, name, text):
        self.name, self.text = name, text
        head, _, body = text.partition("\ndiff --git ")
        meta = lambda k: re.findall(r"^# %s: (.*)$" % k, head, re.M)
        paths = re.findall(r"^(?:\+\+\+ b|--- a)/([^\t\n]+)", text, re.M)
        self.targets = sorted(set(x.strip() for x in paths))
        app = (meta("APP") or [""])[0].strip()
        self.tests = [app + "/" + f for l in meta("TEST_FILES") for f in l.split()]
        self.must_fail = [m.strip() for m in meta("MUST_FAIL")]


def load_patches():
    d = os.path.join(REPO, PATCHES)
    names = sorted(n for n in os.listdir(d) if n.endswith(".patch")) if os.path.isdir(d) else []
    if not names:
        raise TierError("no patches in %s" % PATCHES)
    return [Patch(n, read_now(PATCHES + "/" + n)) for n in names]


# -- the selection ---------------------------------------------------------------------------------------------------------------
def changed_paths(base, merged):
    """Tracked differences with REF and untracked files; with `merged` also every path a first-parent step since REF touched
    (a path one merge changed and the next changed back was still deferred by the first)."""
    s = set(git("diff", "--name-only", "--no-renames", "-z", base.sha).split("\0"))
    s |= set(git("ls-files", "--others", "--exclude-standard", "-z").split("\0"))
    if merged:
        if subprocess.run(["git", "-C", REPO, "merge-base", "--is-ancestor", base.sha, "HEAD"]).returncode != 0:
            raise TierError("--merged-since %s: it is not an ancestor of HEAD" % base.sha[:12])
        for sha in git("rev-list", "--first-parent", base.sha + "..HEAD").split():
            s |= set(git("diff", "--name-only", "--no-renames", "-z", sha + "^1", sha).split("\0"))
    s.discard("")
    return s


class Change(object):
    """The change against `base`: its paths, and what it reaches in each of them. `read` gives the text of a path as it is now."""

    def __init__(self, base, merged=False, read=read_now):
        self.base, self.read, self.paths = base, read, changed_paths(base, merged)
        self.diff = regions.split_diff(git("diff", "-U0", "--no-renames", "--no-ext-diff", "--no-color", base.sha))
        self.memo, self.tests = {}, {}

    def region(self, path):
        if path not in self.memo:
            self.memo[path] = regions.regions(path, self.base.read(path), self.read(path), regions.hunks_of(self.diff.get(path, [])))
        return self.memo[path]

    def alters(self, path, must_fail):
        if path not in self.tests:
            self.tests[path] = regions.reached_tests(self.base.read(path), self.read(path), regions.hunks_of(self.diff.get(path, [])))
        t = self.tests[path]
        return t is None or not must_fail or any(t(m) for m in must_fail)

    def meets(self, p):
        """The target whose changed part the patch edits (or may edit), or None."""
        for t in p.targets:
            if t in self.paths and regions.overlap(self.region(t), regions.patch_lines(p.text, t, self.read(t))):
                return t
        return None


def select_sabotages(patches, change):
    """[(tier, patch, why)] of every patch the change selects."""
    out = []
    for p in patches:
        touched = [t for t in p.targets if t in change.paths]
        if PATCHES + "/" + p.name in change.paths:
            out.append(("before", p, "the change adds or edits the sabotage"))
        elif any(f in change.paths and change.alters(f, p.must_fail) for f in p.tests):
            out.append(("before", p, "the change alters the test it names"))
        elif not p.targets:
            out.append(("before", p, "it has no readable target"))
        elif touched:
            t = change.meets(p)
            if t is None:
                out.append(("after", p, "the change edits another part of %s" % touched[0]))
            else:
                out.append(("before", p, "%s, %s" % (t, "the whole file" if change.region(t) is None else "the part the change edits")))
    return out


def sabotages(base, merged):
    return [(tier, p.name, why) for tier, p, why in select_sabotages(load_patches(), Change(base, merged))]


def targets(base, merged, paths):
    change = Change(base, merged)
    out = []
    for p in paths:
        if p in change.paths:
            r = change.region(p)
            out.append((p, "all" if r is None else ",".join("%d-%d" % x for x in r) or "none"))
    return out


def main(argv):
    try:
        if len(argv) == 3 and argv[0] in ("sabotages", "targets") and argv[1] in ("--changed", "--merged-since"):
            base, merged = Base(argv[2]), argv[1] == "--merged-since"
            rows = sabotages(base, merged) if argv[0] == "sabotages" else targets(base, merged, sys.stdin.read().split())
            sys.stdout.write("".join("\t".join(r) + "\n" for r in rows))
            return 0
        sys.stderr.write(__doc__)
        return 2
    except TierError as e:
        sys.stderr.write("break_tiers: %s\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
