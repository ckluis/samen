#!/usr/bin/env python3
"""scripts/vendor_report - what an app added to, changed in or took out of its own copy of Samen (upgrade steps A3 and D86).

  vendor_report <copy> [--base REV] [--to REV]

<copy> is the directory of the app that holds samen_core. Run it from a checkout of Samen with its history: every file is
compared with the texts that file ever had there, so the release the copy was made from need not be known. It is found, as
the commit the copy differs least from, and named; --base states another one.

  ADDED          Samen never had a file of this name
  CHANGED        no version of Samen has this text
  OTHER VERSION  the text of Samen, from another commit than the copy as a whole: nothing of the app's own
  REMOVED        in Samen at that commit, and not in the copy
  WHERE          the directories the added files are in, the fullest first
  BOTH SIDES     with --to, the release to take: what the copy and Samen both changed since that commit, so what a merge has to join

Exit 0: the copy is Samen's own text. 1: something is ADDED, CHANGED or REMOVED. 2: no answer (a wrong path, a checkout
without its history). Nothing is written. Python 3.9 stdlib only.
"""
import hashlib
import os
import subprocess
import sys

REPO = os.path.abspath(os.environ.get("SAMEN_VENDOR_REPORT_REPO") or os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
SKIP_DIRS = {".git", "_build", "deps", "cover", "doc", "node_modules", ".elixir_ls", "plts", "_ci"}
SKIP_FILES = {".DS_Store", "erl_crash.dump"}
REGISTRY = "samen_core/priv/abbrev_registry.json"


class Refused(Exception):
    pass


def git(*args):
    p = subprocess.run(["git", "-C", REPO] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise Refused("git %s: %s" % (" ".join(args[:2]), p.stderr.decode(errors="replace").strip()[:300]))
    return p.stdout.decode("utf-8", "surrogateescape")


def blob(path):
    if os.path.islink(path):
        data = os.fsencode(os.readlink(path))
    else:
        with open(path, "rb") as f:
            data = f.read()
    return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()


def files_of(copy):
    out = {}
    for d, dirs, names in os.walk(copy):
        links = [n for n in dirs if os.path.islink(os.path.join(d, n))]
        dirs[:] = sorted(n for n in dirs if n not in SKIP_DIRS and n not in links)
        for n in names + links:
            if n not in SKIP_FILES:
                p = os.path.join(d, n)
                out[os.path.relpath(p, copy)] = blob(p)
    return out


def history():
    """[(commit, [(path, blob or None)])], oldest first, along the first parents."""
    commits, entries = [], git("log", "--first-parent", "-m", "--reverse", "--raw", "--no-abbrev", "--no-renames", "-z", "--format=%x01%H", "HEAD").split("\0")
    i = 0
    while i < len(entries):
        e = entries[i].lstrip("\n")
        if e.startswith("\x01"):
            commits.append((e[1:41], []))
            e = e[41:].lstrip("\n")
        if e.startswith(":"):
            new, status = e.split(" ")[3], e.split(" ")[4]
            commits[-1][1].append((entries[i + 1], None if status == "D" else new))
            i += 1
        i += 1
    return commits


def all_texts():
    """{path: set of blobs} over every commit any branch or tag of the checkout reaches."""
    texts, entries = {}, git("log", "--all", "-m", "--raw", "--no-abbrev", "--no-renames", "-z", "--format=").split("\0")
    for i, e in enumerate(entries):
        e = e.lstrip("\n")
        if e.startswith(":") and i + 1 < len(entries):
            texts.setdefault(entries[i + 1], set()).add(e.split(" ")[3])
    return texts


def tree(rev):
    out = {}
    for line in git("ls-tree", "-r", "-z", rev).split("\0"):
        if line:
            meta, path = line.split("\t", 1)
            out[path] = meta.split(" ")[2]
    return out


def closest(copy, tops):
    """The commit the copy differs least from, the newest of equals: files of the copied directories that differ or are on one side only."""
    held, off, best = {}, len(copy), None
    for commit, changes in history():
        for path, new in changes:
            if path.split("/")[0] not in tops:
                continue
            for now, sign in ((held.get(path), -1), (new, 1)):
                mine = copy.get(path)
                # what this path adds to the difference with `now` in Samen, against Samen without the file
                if now is not None:
                    off += sign * ((now != mine) - (mine is not None))
            if new is None:
                held.pop(path, None)
            else:
                held[path] = new
        if best is None or off <= best[0]:
            best = (off, commit)
    return best[1]


def ignored(paths):
    """Those Samen's own .gitignore files leave out: build output the copy may hold."""
    if not paths:
        return set()
    p = subprocess.run(["git", "-C", REPO, "check-ignore", "--no-index", "-z", "--stdin"], input="\0".join(paths).encode("utf-8", "surrogateescape"),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode not in (0, 1):
        raise Refused("git check-ignore: %s" % p.stderr.decode(errors="replace").strip()[:300])
    return {x for x in p.stdout.decode("utf-8", "surrogateescape").split("\0") if x}


def where(added, texts):
    """[(directory, files, whether Samen has it)] of the added files, the fullest first: the topmost directory Samen never had, else the one beside its files."""
    known = {p[:i] for p in texts for i, c in enumerate(p) if c == "/"}
    out = {}
    for p in added:
        dirs = [p[:i] for i, c in enumerate(p) if c == "/"]
        d = next((d for d in dirs if d not in known), dirs[-1])
        out[d] = out.get(d, 0) + 1
    return sorted(((d, n, d in known) for d, n in out.items()), key=lambda x: (-x[1], x[0]))


def both_sides(copy, then, release):
    """The files that differ from `then` in the copy and in the release, and are not the same in both."""
    return sorted(p for p in set(copy) | set(then) | set(release) if copy.get(p) != then.get(p) != release.get(p) != copy.get(p))


def commit_of(rev):
    try:
        return git("rev-parse", "--verify", "--quiet", rev + "^{commit}").strip()
    except Refused:
        raise Refused("this checkout of Samen has no %s: git fetch --tags" % rev)


def report(copy_dir, base, to=None):
    if not os.path.isfile(os.path.join(copy_dir, "samen_core", "mix.exs")):
        raise Refused("%s holds no samen_core/mix.exs: name the directory that holds samen_core" % copy_dir)
    if git("rev-parse", "--is-shallow-repository").strip() == "true":
        raise Refused("this checkout of Samen has not its whole history: git fetch --unshallow --tags")
    copy = files_of(copy_dir)
    texts = all_texts()
    # beside samen_core the copy may hold files of the app: only a directory that Samen has, too, is part of the copy
    tops = {p.split("/")[0] for p in copy if "/" in p} & {p.split("/")[0] for p in texts if "/" in p}
    beside = sorted({p.split("/")[0] for p in copy} - tops)
    copy = {p: b for p, b in copy.items() if p.split("/")[0] in tops}
    rev = commit_of(base) if base else closest(copy, tops)
    then = {p: b for p, b in tree(rev).items() if p.split("/")[0] in tops}
    release = {p: b for p, b in tree(commit_of(to)).items() if p.split("/")[0] in tops} if to else None
    unknown = [p for p in copy if p not in texts]
    build = ignored(unknown)
    added = sorted(p for p in unknown if p not in build)
    copy = {p: b for p, b in copy.items() if p not in build}
    changed = sorted(p for p, b in copy.items() if p in texts and b not in texts[p])
    other = sorted(p for p, b in copy.items() if p in texts and b in texts[p] and then.get(p) != b)
    removed = sorted(p for p in then if p not in copy)
    print("%s is closest to %s of Samen (%s)." % (copy_dir, rev[:12], git("log", "-1", "--format=%cs, %s", rev).strip()))
    print("Compared: %s. %d files, %d of them as they are there." % (", ".join(sorted(tops)), len(copy), sum(1 for p, b in copy.items() if then.get(p) == b)))
    if beside:
        print("Not compared, because Samen has no such directory: %s." % ", ".join(beside))
    for title, paths, what in (
            ("ADDED", added, "move each into the app, under a namespace of the app's own"),
            ("CHANGED", changed, "decide one by one: a newer Samen does it already, it belongs into Samen, or the app needs a seam"),
            ("REMOVED", removed, "the tag brings each back: make sure the app does without"),
            ("OTHER VERSION", other, "text of Samen itself, nothing to do")):
        if paths:
            print("\n%s (%d): %s" % (title, len(paths), what))
            for p in paths:
                print("  %s%s" % (p, "   (rows of the app: step D85 took them into the app's own file)" if p == REGISTRY and title == "CHANGED" else ""))
            if title == "ADDED":
                print("\nWHERE (%d): the added files by directory" % len(where(added, texts)))
                for d, n, has in where(added, texts):
                    print("  %d in %s/%s" % (n, d, ", beside files of Samen" if has else ""))
    if release is not None:
        both = both_sides(copy, then, release)
        print("\nBOTH SIDES (%d): changed in the copy, and in Samen between %s and %s; a merge has to join each" % (len(both), rev[:12], to))
        for p in both:
            print("  %s%s" % (p, "" if p in copy and p in release else "   (not in the copy)" if p in release else "   (not in %s)" % to))
    left = len(added) + len(changed) + len(removed)
    print("\nVENDOR REPORT: " + ("%d file(s) to decide" % left if left else "nothing of the app's own: the copy can become the tag"))
    return 1 if left else 0


def main(argv):
    base, to, args = None, None, []
    it = iter(argv)
    for a in it:
        if a in ("-h", "--help"):
            print(__doc__)
            return 0
        if a == "--base":
            base = next(it, None)
            if not base:
                raise Refused("--base needs a commit or a tag of Samen")
        elif a == "--to":
            to = next(it, None)
            if not to:
                raise Refused("--to needs the tag of a release of Samen")
        elif a.startswith("-"):
            raise Refused("unknown option %s" % a)
        else:
            args.append(a)
    if len(args) != 1:
        raise Refused("usage: scripts/vendor_report <copy> [--base REV] [--to REV]")
    return report(args[0].rstrip("/") or "/", base, to)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (Refused, OSError) as e:
        print("vendor_report: %s" % e, file=sys.stderr)
        sys.exit(2)
