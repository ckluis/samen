#!/usr/bin/env python3
"""scripts/break_tiers.py - which break-the-code checks run before a merge, and which run after it (ADR-053 section 8).

  break_tiers.py sabotages (--changed REF | --merged-since REF)   one line per selected patch: <before|after> TAB <patch> TAB <why>
  break_tiers.py targets   (--changed REF | --merged-since REF)   reads watch-list paths on stdin, prints the selected ones:
                                                                  <before|after> TAB <path> TAB <why>
  break_tiers.py classify PATH...                                 the tier of each path, and why
  break_tiers.py check                                            lints ci/break_tiers.conf and prints what no line names

The selection (`--changed`: the change against REF; `--merged-since`: every path any merge since REF touched) is:
  touched  the patch edits a path the change touches (what `sabotage.sh --changed` always selected),
  patch    the patch file itself is added or edited,
  test     the change edits an owning test file (TEST_FILES) in a way that can reach a test the patch names (MUST_FAIL).
A mutant's target is selected when the change touches it (as `mutate.sh --changed` always did).

THE CONTRACTS (cases TIERLIST, TIERSEL, TIERTEST and TIERDEFER of scripts/ci_test.sh; do not weaken any of them):
  - unknown means security: a path no `after-merge` line covers, a file the change adds, a patch with no readable target;
  - a tier lowered by the change itself has no effect: the list of REF must agree;
  - `before` and `after` together are the whole selection: nothing is dropped, only labelled.

Python 3.9 stdlib only.
"""
import fnmatch
import os
import re
import subprocess
import sys

REPO = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
CONF = "ci/break_tiers.conf"
PATCHES = "scripts/sabotages"
KINDS = ("security", "after-merge", "security-content", "security-words")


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


# -- the list ------------------------------------------------------------------------------------------------------------------
class Tiers(object):
    def __init__(self, text, where):
        self.security, self.after, rx, seen = [], [], {}, {}
        for n, line in enumerate(text.splitlines(), 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            kind, _, val = line.partition(" ")
            val = val.strip()
            at = "%s:%d" % (where, n)
            if kind not in KINDS or not val:
                raise TierError("%s: want `<%s> <value>`, got %r" % (at, "|".join(KINDS), line))
            if kind.startswith("security-"):
                if kind in rx:
                    raise TierError("%s: a second %s line" % (at, kind))
                try:
                    rx[kind] = re.compile(val)
                except re.error as e:
                    raise TierError("%s: %s: %s" % (at, kind, e))
                continue
            if " " in val:
                raise TierError("%s: one path per line, got %r" % (at, val))
            if val in seen:
                raise TierError("%s: %s is listed twice (line %d)" % (at, val, seen[val]))
            seen[val] = n
            if kind == "after-merge":
                # a deferral is always about named product code: never a glob, never scripts/ or ci/, never a whole app
                if re.search(r"[*?\[]", val) or not re.match(r"^[a-z_]+/lib/[^/]+/[^/]+", val):
                    raise TierError("%s: after-merge takes a file or a `dir/` below <app>/lib/<name>/, got %r" % (at, val))
                self.after.append((val, n))
            else:
                self.security.append((val, n))
        for k in ("security-content", "security-words"):
            if k not in rx:
                raise TierError("%s has no %s line" % (where, k))
        self.content, self.words = rx["security-content"], rx["security-words"]

    @staticmethod
    def hit(pat, path):
        if pat.endswith("/"):
            return path.startswith(pat)
        return fnmatch.fnmatchcase(path, pat) if re.search(r"[*?\[]", pat) else path == pat

    def named(self, path):
        """-> (tier or None, the line that says so). A security line wins over every after-merge line."""
        for pat, n in self.security:
            if self.hit(pat, path):
                return "before", "security line %d (%s)" % (n, pat)
        for pat, n in self.after:
            if self.hit(pat, path):
                return "after", "after-merge line %d (%s)" % (n, pat)
        return None, "no line names it: security"

    def path_tier(self, path, texts):
        tier, why = self.named(path)
        if tier != "after":
            return "before", why
        for t in texts:
            if t is not None and self.content.search(t):
                return "before", "its text matches security-content"
        return "after", why


class Classifier(object):
    """The tier of a path or a patch for a change against `base` (None: the list as it stands)."""

    def __init__(self, base=None):
        text = read_now(CONF)
        if text is None:
            raise TierError("%s is missing" % CONF)
        self.base, self.now, self.old, self.memo = base, Tiers(text, CONF), None, {}
        if base is not None:
            old = base.read(CONF)
            if old is not None:
                try:
                    self.old = Tiers(old, CONF + " at the base")
                except TierError:
                    self.old = None  # an unreadable base list defers nothing

    def path(self, path):
        if path not in self.memo:
            self.memo[path] = self._path(path)
        return self.memo[path]

    def _path(self, path):
        texts = [read_now(path)]
        if self.base is not None:
            if self.old is None:
                return "before", "the base has no readable %s: everything is security" % CONF
            if path not in self.base.paths:
                return "before", "the change adds it"
            texts.append(self.base.read(path) if self.now.named(path)[0] == "after" else None)
            tier, why = self.old.path_tier(path, texts)
            if tier == "before":
                return tier, why + " at the base"
        return self.now.path_tier(path, texts)

    def patch(self, p):
        if not p.targets:
            return "before", "no readable target"
        for t in p.targets:
            tier, why = self.path(t)
            if tier == "before":
                return tier, "%s: %s" % (t, why)
        for tiers in (self.now, self.old):
            m = tiers.words.search(p.words) if tiers else None
            if m:
                return "before", "its header says %r" % m.group(0)
        return "after", ", ".join(p.targets)


# -- the sabotages ---------------------------------------------------------------------------------------------------------------
class Patch(object):
    def __init__(self, name, text):
        self.name = name
        head, _, body = text.partition("\ndiff --git ")
        meta = lambda k: re.findall(r"^# %s: (.*)$" % k, head, re.M)
        paths = re.findall(r"^(?:\+\+\+ b|--- a)/([^\t\n]+)", text, re.M)
        self.targets = sorted(set(x.strip() for x in paths))
        app = (meta("APP") or [""])[0].strip()
        self.tests = [app + "/" + f for l in meta("TEST_FILES") for f in l.split()]
        self.must_fail = [m.strip() for m in meta("MUST_FAIL")]
        self.words = "\n".join([re.sub(r"^\d+-|\.patch$", "", name)] + meta("SABOTAGE") + self.must_fail)


def load_patches():
    d = os.path.join(REPO, PATCHES)
    names = sorted(n for n in os.listdir(d) if n.endswith(".patch")) if os.path.isdir(d) else []
    if not names:
        raise TierError("no patches in %s" % PATCHES)
    return [Patch(n, read_now(PATCHES + "/" + n)) for n in names]


# -- what an edit of a test file can reach ---------------------------------------------------------------------------------------
TEST_LINE = re.compile(r'^(\s*)(?:test|property)\s+"((?:[^"\\]|\\.)*)"')
DESCRIBE = re.compile(r'^(\s*)describe\s+"((?:[^"\\]|\\.)*)"')


def modules(text):
    """A test file -> ({top-level module: its lines}, the lines outside every module)."""
    mods, rest, cur = {}, [], None
    for line in text.splitlines():
        m = re.match(r"^defmodule\s+(\S+)", line)
        if cur is None and m:
            cur = m.group(1)
            mods.setdefault(cur, []).append(line)
        elif cur is None:
            if line.strip():
                rest.append(line)
        else:
            mods[cur].append(line)
            if re.match(r"^end\b", line):
                cur = None
    return mods, rest


def blocks(lines):
    """A module's lines -> ({full test name: its lines, with the attributes and comments right above it}, every other line)."""
    tests, rest, i, desc = {}, [], 0, None
    while i < len(lines):
        line = lines[i]
        d = DESCRIBE.match(line)
        if d:
            desc = (d.group(1), d.group(2))
        elif desc and re.match(r"^%send\b" % desc[0], line):
            desc = None
        m = TEST_LINE.match(line)
        if not m:
            if line.strip():
                rest.append(line)
            i += 1
            continue
        lead = []
        while rest and re.match(r"^\s*[@#]", rest[-1]):
            lead.insert(0, rest.pop())
        j = i
        if re.search(r"\bdo\s*$", line) or ("do:" not in line and not re.search(r"\bend\s*$", line)):
            while j + 1 < len(lines) and not re.match(r"^%send\b" % m.group(1), lines[j]):
                j += 1
        name = (desc[1] + " " if desc else "") + m.group(2)
        tests.setdefault(name, []).extend(lead + lines[i:j + 1])
        i = j + 1
    return tests, rest


def reached(old, new):
    """What the edit old -> new of a test file can change: None = every test of the file, else a predicate over a named test
    (a MUST_FAIL substring). A module that is only added reaches nothing that was there; an edit inside one test reaches that
    test; an edit of anything else in a module (setup, a helper, a tag of the module) reaches every test of the module; an edit
    of a module with no test of its own, or outside every module, reaches the whole file. A test nobody can find in the old
    file (a generated name) is always reached."""
    if old is None or new is None:
        return None
    om, orest = modules(old)
    nm, nrest = modules(new)
    if orest != nrest:
        return None
    every, hit = [], []
    for name, lines in om.items():
        ot, oc = blocks(lines)
        every += list(ot)
        if nm.get(name) == lines:
            continue
        if not ot:
            return None
        nt, nc = blocks(nm.get(name, []))
        hit += list(ot) if oc != nc else [t for t in ot if nt.get(t) != ot[t]]
    if any("#{" in t for t in hit):
        return None

    def test(must_fail):
        found = [t for t in every if must_fail in t]
        return not found or any(must_fail in t for t in hit)
    return test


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


def select_sabotages(patches, changed, base, read=read_now):
    reach = {}
    for p in patches:
        for f in p.tests:
            if f in changed and f not in reach:
                reach[f] = reached(base.read(f), read(f))
    out = []
    for p in patches:
        why = []
        if PATCHES + "/" + p.name in changed:
            why.append("patch")
        if any(t in changed for t in p.targets):
            why.append("touched")
        if any(f in reach and (reach[f] is None or not p.must_fail or any(reach[f](m) for m in p.must_fail)) for f in p.tests):
            why.append("test")
        if why:
            out.append((p, why))
    return out


def sabotages(base, merged):
    cl = Classifier(base)
    rows = []
    for p, why in select_sabotages(load_patches(), changed_paths(base, merged), base):
        tier, basis = ("before", "the change adds or edits the patch") if "patch" in why else cl.patch(p)
        rows.append((tier, p.name, "selected by %s; %s" % ("+".join(why), basis)))
    return rows


def targets(base, merged, paths):
    cl = Classifier(base)
    changed = changed_paths(base, merged)
    return [(cl.path(p)[0], p, cl.path(p)[1]) for p in paths if p in changed]


def check():
    tiers = Classifier().now
    files = [p for p in git("ls-files", "-z").split("\0") if p]
    files += [p for p in git("ls-files", "--others", "--exclude-standard", "-z").split("\0") if p]
    dead = ["line %d: %s" % (n, pat) for pat, n in tiers.security + tiers.after if not any(tiers.hit(pat, f) for f in files)]
    lib = [f for f in files if re.match(r"^[a-z_]+/lib/.*\.(ex|eex|heex)$", f)]
    after, unnamed = [], []
    for f in lib:
        kind = tiers.named(f)[0]
        if kind is None:
            unnamed.append(f)
        elif kind == "after":
            after.append((f, tiers.path_tier(f, [read_now(f)])[0]))
    cl = Classifier()
    tally = {"before": 0, "after": 0}
    for p in load_patches():
        tally[cl.patch(p)[0]] += 1
    if not lib or not tiers.security:
        raise TierError("the list or the lib sweep is empty: this check would prove nothing")
    print("BREAK TIERS: lib files covered by an after-merge line (%d; `security` = its text names a protected primitive):" % len(after))
    for f, t in after:
        print("  %-11s %s" % ("after-merge" if t == "after" else "security", f))
    print("BREAK TIERS: lib files no line names (%d): they count as security" % len(unnamed))
    for f in unnamed:
        print("  unnamed     %s" % f)
    print("BREAK TIERS: %d sabotages run before a merge that selects them, %d after it" % (tally["before"], tally["after"]))
    if dead:
        for d in dead:
            print("BREAK TIERS: %s %s matches no file" % (CONF, d))
        print("BREAK TIERS: FAILED - %d line(s) match nothing: a renamed file must be placed again" % len(dead))
        return 1
    print("BREAK TIERS: OK")
    return 0


def main(argv):
    try:
        if argv == ["check"]:
            return check()
        if len(argv) >= 2 and argv[0] == "classify":
            cl = Classifier()
            for p in argv[1:]:
                print("%s\t%s\t%s" % (cl.path(p)[0], p, cl.path(p)[1]))
            return 0
        if len(argv) == 3 and argv[0] in ("sabotages", "targets") and argv[1] in ("--changed", "--merged-since"):
            base, merged = Base(argv[2]), argv[1] == "--merged-since"
            rows = sabotages(base, merged) if argv[0] == "sabotages" else targets(base, merged, sys.stdin.read().split())
            sys.stdout.write("".join("%s\t%s\t%s\n" % r for r in rows))
            return 0
        sys.stderr.write(__doc__)
        return 2
    except TierError as e:
        sys.stderr.write("break_tiers: %s\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
