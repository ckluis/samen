"""scripts/licenses.py - everything samen is made of may be used in a closed product: no GPL, LGPL, AGPL or the like.

  scripts/licenses           check
  scripts/licenses --write   add the packages that scripts/licenses.tsv lacks, with the licence their own metadata names

1. Every package in every tracked mix.lock has a row in scripts/licenses.tsv, and every licence of the row is in ALLOWED. A row no
   lock needs fails too. The list is committed, so the check needs no network and no deps/.
2. Where a package is on disk (`<project>/deps/<package>/hex_metadata.config`), its own metadata says what the row says.
3. No tracked file carries the text or the SPDX line of such a licence, and none installs or starts from ClamAV (GPL version 2): the
   person who runs an app may install it as a program of its own; samen neither ships nor fetches it.

SAMEN_LICENSES_REPO checks another tree (the fixture of scripts/ci_test.sh).
"""
import glob
import os
import re
import subprocess
import sys

ROOT = os.environ.get("SAMEN_LICENSES_REPO") or os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
LIST = "scripts/licenses.tsv"
ALLOWED = {"MIT", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "ISC", "0BSD"}
SAME = {"BSD 2-Clause": "BSD-2-Clause", "Apache 2.0": "Apache-2.0", "Apache 2": "Apache-2.0"}  # other spellings in package metadata
LOCKED = re.compile(r'^  "[A-Za-z0-9_]+": \{:hex, :([A-Za-z0-9_]+), ', re.M)
ENTRY = re.compile(r'^  "', re.M)
TEXT = re.compile(rb"GNU (?:LESSER |AFFERO |LIBRARY )?GENERAL PUBLIC LICENSE\s+Version|SPDX-License-Identifier:[^\n]*GPL")
CLAM = re.compile(rb"(?im)^[^\n#]*(?:apt-get|apk add|dnf|brew install)[^\n]*clam(?:av|d)|^\s*FROM\s+\S*clamav|^[\s-]*image:\s*\S*clamav")
# This checker and its self-test spell what they look for.
SELF = {"scripts/licenses", "scripts/licenses.py", "scripts/ci_test.sh"}


def tracked():
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], capture_output=True, check=True, env=env).stdout
    return [p for p in out.decode().split("\0") if p]


def read(rel):
    with open(os.path.join(ROOT, rel), encoding="utf-8") as fh:
        return fh.read()


def rows():
    found = {}
    for line in read(LIST).splitlines():
        if line and not line.startswith("#"):
            name, _, licences = line.partition("\t")
            found[name] = licences.split(" ") if licences else []
    return found


def on_disk():
    """package -> [(path, licences)] from the metadata Hex puts next to each fetched package"""
    found = {}
    for path in sorted(glob.glob(os.path.join(ROOT, "*", "deps", "*", "hex_metadata.config"))):
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read()
        name = re.search(r'\{<<"name">>,\s*<<"([^"]+)">>\}', text)
        named = re.search(r'\{<<"licenses">>,\s*\[(.*?)\]\}', text, re.S)
        licences = sorted(SAME.get(x, x) for x in re.findall(r'<<"([^"]*)"', named.group(1))) if named else []
        package = name.group(1) if name else os.path.basename(os.path.dirname(path))
        found.setdefault(package, []).append((os.path.relpath(path, ROOT), licences))
    return found


def main(argv):
    if argv not in ([], ["--write"]):
        sys.stderr.write("usage: scripts/licenses [--write]\n")
        return 2
    files = tracked()
    locks = [f for f in files if os.path.basename(f) == "mix.lock"]
    bad, locked = [], {}
    for lock in locks:
        text = read(lock)
        names = LOCKED.findall(text)
        if len(names) != len(ENTRY.findall(text)):
            bad.append(f"{lock}: an entry that is not a Hex package: its licence cannot be looked up")
        for name in names:
            locked.setdefault(name, lock)
    if not locked:
        bad.append("no locked package found (vacuous)")
    listed, disk = rows(), on_disk()

    if argv == ["--write"]:
        new = {n: disk[n][0][1] for n in locked if n not in listed and n in disk}
        kept = {n: listed[n] for n in listed if n in locked}
        head = [line for line in read(LIST).splitlines() if line.startswith("#")]
        with open(os.path.join(ROOT, LIST), "w", encoding="utf-8") as fh:
            fh.write("\n".join(head + [f"{n}\t{' '.join(l)}" for n, l in sorted({**kept, **new}.items())]) + "\n")
        listed = rows()

    for name, lock in sorted(locked.items()):
        if name not in listed:
            bad.append(f"{lock}: {name} is not in {LIST}: look at its licence, then run scripts/licenses --write")
        elif not listed[name] or set(listed[name]) - ALLOWED:
            bad.append(f"{LIST}: {name} is under `{' '.join(listed[name]) or 'no named licence'}`, which samen does not take ({', '.join(sorted(ALLOWED))})")
        for path, licences in disk.get(name, []):
            if name in listed and licences != sorted(listed[name]):
                bad.append(f"{path}: says `{' '.join(licences) or 'nothing'}`, {LIST} says `{' '.join(listed[name])}`")
    bad += [f"{LIST}: {name} is in no mix.lock: remove the row (scripts/licenses --write)" for name in sorted(set(listed) - set(locked))]

    for rel in files:
        if rel in SELF:
            continue
        try:
            with open(os.path.join(ROOT, rel), "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        if rel.startswith("scripts/sabotages/") and b"b/scripts/licenses.py" in data:
            continue  # a sabotage of this checker quotes its patterns
        if TEXT.search(data):
            bad.append(f"{rel}: carries the text of a GPL-like licence")
        if CLAM.search(data):
            bad.append(f"{rel}: installs ClamAV or starts from its image; the person who runs an app installs it, samen does not")

    for line in bad:
        print(line)
    if bad:
        print(f"LICENSES: FAILED - {len(bad)} finding(s)")
        return 1
    print(f"LICENSES: OK ({len(locked)} packages in {len(locks)} locks, {len(files)} tracked files)")
    return 0


sys.exit(main(sys.argv[1:]))
