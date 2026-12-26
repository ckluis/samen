#!/usr/bin/env python3
"""scripts/sabotage_rewrap.py — carry sabotage patches over a run of `mix samen.text.wrap`.

`mix samen.text.wrap` rewrites lines that a patch has in its hunk, so the patch stops applying, and `scripts/sabotage reanchor` finds a conflict there: both
sides changed the line. The change needs no judgement, so neither does the patch. For each patch that no longer applies, this takes the files as they were at
BASE, applies the patch, runs the same wrap on the result, and writes the difference between the working tree and that as the new patch. The header stays.

It refuses a patch when a file of it differs from what the wrap makes of BASE: somebody else changed it too, and the difference would carry that change. It
proves nothing about the tests; replay the numbers it prints with `scripts/sabotage.sh --range N-N`.

usage: scripts/sabotage_rewrap.py --base <commit> --backend <Module> [--wrap <command>]
       run in the repository, after the wrap and before its commit. <command> gets a directory; the default runs `mix samen.text.wrap` in samen_web.
exit:  0 every patch applies  ·  1 at least one was refused
"""
import argparse
import os
import re
import subprocess
import sys
import tempfile


def run(args, cwd, **kw):
    return subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kw)


def write(root, path, data):
    full = os.path.join(root, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "wb") as f:
        f.write(data)


def read(root, path):
    with open(os.path.join(root, path), "rb") as f:
        return f.read()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", required=True)
    parser.add_argument("--backend", required=True)
    parser.add_argument("--wrap")
    opts = parser.parse_args()
    repo = run(["git", "rev-parse", "--show-toplevel"], os.getcwd()).stdout.decode().strip()
    sabotages = os.path.join(repo, "scripts", "sabotages")

    stale = []
    for name in sorted(f for f in os.listdir(sabotages) if f.endswith(".patch")):
        if run(["git", "apply", "--check", os.path.join(sabotages, name)], repo).returncode != 0:
            stale.append(name)
    if not stale:
        print("every patch applies")
        return 0

    refused = []
    with tempfile.TemporaryDirectory(prefix="samen_rewrap_") as tmp:
        # One directory per patch, and `base` for the files without a patch: one run of the wrap changes them all.
        paths = {}
        for name in stale:
            text = read(sabotages, name)
            paths[name] = sorted({m.decode() for m in re.findall(rb"^--- a/(\S+)", text, re.M)})
            for path in paths[name]:
                old = subprocess.run(["git", "show", "%s:%s" % (opts.base, path)], cwd=repo, capture_output=True)
                if old.returncode != 0:
                    refused.append((name, "%s is not in %s" % (path, opts.base)))
                    break
                write(os.path.join(tmp, name), path, old.stdout)
                write(os.path.join(tmp, "base"), path, old.stdout)
            else:
                # Outside a repository `git apply` patches plain files; GIT_CEILING_DIRECTORIES keeps it from finding one above.
                env = dict(os.environ, GIT_CEILING_DIRECTORIES=tmp)
                applied = run(["git", "apply", os.path.join(sabotages, name)], os.path.join(tmp, name), env=env)
                if applied.returncode != 0:
                    refused.append((name, "it does not apply to %s either: %s" % (opts.base, applied.stdout.decode().strip())))

        wrap = opts.wrap.split() if opts.wrap else ["mix", "samen.text.wrap", "--backend", opts.backend]
        wrapped = run(wrap + [tmp], repo if opts.wrap else os.path.join(repo, "samen_web"))
        if wrapped.returncode != 0:
            sys.exit("the wrap failed:\n" + wrapped.stdout.decode())

        for name in (n for n in stale if n not in [r[0] for r in refused]):
            changed = [p for p in paths[name] if read(repo, p) != read(os.path.join(tmp, "base"), p)]
            if changed:
                refused.append((name, "%s is not what the wrap makes of %s" % (", ".join(changed), opts.base)))
                continue
            diff = b""
            for p in paths[name]:
                old, new = os.path.join(tmp, "base", p), os.path.join(tmp, name, p)
                diff += relabel(subprocess.run(["git", "diff", "--no-index", "--no-color", "--no-ext-diff", old, new], cwd=repo, capture_output=True).stdout, p)
            text = read(sabotages, name)
            header = text[: re.search(rb"^(diff --git|--- a/)", text, re.M).start()]
            if not diff:
                refused.append((name, "the wrap leaves nothing of its change"))
                continue
            write(sabotages, name, header + diff)
            print("%s: carried over" % name)

    for name, why in refused:
        print("REFUSED %s: %s" % (name, why))
    print("%d carried over, %d refused" % (len(stale) - len(refused), len(refused)))
    return 1 if refused else 0


def relabel(diff, path):
    """`git diff --no-index` names the two files by where they stand; a patch names the one in the repository."""
    lines = diff.split(b"\n")
    at = next((i for i, line in enumerate(lines) if line.startswith(b"@@")), None)
    if at is None:
        return b""
    name = path.encode()
    index = [line for line in lines[:at] if line.startswith(b"index ")]
    return b"\n".join([b"diff --git a/%s b/%s" % (name, name)] + index + [b"--- a/" + name, b"+++ b/" + name] + lines[at:])


if __name__ == "__main__":
    sys.exit(main())
