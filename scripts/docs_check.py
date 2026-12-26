#!/usr/bin/env python3
"""scripts/docs_check — ADR-053 P4. CLAUDE.md and docs/ci.md name commands, step ids and files; every one of
them rots silently the day a subcommand is renamed, a step is split or a script moves. This resolves them
mechanically (it is the `docs_check` step of quick, pr and full):

    scripts/docs_check [FILE…]       default: CLAUDE.md docs/ci.md (repo-relative)
    SAMEN_DOCS_REPO=<dir>            check another tree (the self-test's fixtures)

Per line, outside ```ini fences (config examples may name things that do not exist):
  * `scripts/ci <word>`              <word> must be a subcommand in `scripts/ci --help` (`actions <word>` too);
                                     a word starting with - < [ $ ( is a flag or placeholder and is skipped
  * `--flags` on a scripts/ci call   must appear in `scripts/ci --help`
  * `explain X` / `--only-steps X`   X must be a [step] in ci/steps.conf; `--only X` / `--also X`: a step or group
                                     (comma lists; a [i/n] shard suffix is stripped; <placeholders> are skipped)
  * a backticked snake_case token whose first word starts some step id (dialyzer_*, double_*, apply_*, …) must be
    a step, group, app or Actions job in the manifest (samen_* is skipped: app names, databases, roles)
  * every scripts/…, ci/…, docs/…, .github/… path (also as ./scripts/…) must exist (a glob must match something;
    a path followed by < or { or containing NNN is a template and is skipped)
And: docs/ci.md must exist, CLAUDE.md must point at it, and a file with no resolvable command or path at all
FAILS (a check that finds nothing to check is a check that cannot go red).

The upgrade guides (every docs/upgrade/from-*.md, run on a default `scripts/docs_check`) carry steps a person does on the
running deployment, and the agent prompt (docs/upgrade/prompts/<same name>) hands them back. Per guide:
  * every `### <ID>. <heading>` step is either an agent step (no marker) or carries ONE marker as the first line under its
    heading: `**Operator step.** <sentence>`, `**Operator part.** <sentence>` (code part for the agent, operator part for a
    person) or `**Not an operator step.** <reason>` (an explicit opt-out, counted and listed)
  * the section `## Steps a person does on the running deployment` lists each Operator step / Operator part, in order, as
    `- **<ID>** <heading> — <sentence>`, exactly the marked set (a missing, extra, reordered or reworded entry fails)
  * a step that is not marked but names a deployment-side term (DEPLOY_TERMS below) fails: the guard against the next
    operator step added without its marker
  * every step has ONE line `<!-- applies: <conditions> -->`, and the guide one line `<!-- upgrade: X.Y.Z to X.Y.Z -->`: with them
    `mix samen.upgrade` lists the steps for an app (samen_core/lib/samen/upgrade/guide.ex says what a condition is, and its test reads
    those of every guide)
  * the prompt names the section by its exact title and carries every PROMPT_ANCHORS phrase (whitespace-insensitive)
"""
import glob
import os
import re
import subprocess
import sys

REPO = os.path.abspath(os.environ.get("SAMEN_DOCS_REPO") or os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DEFAULT_FILES = ["CLAUDE.md", "docs/ci.md"]
CMD = re.compile(r"(?<![\w/.-])scripts/ci[ \t]+(\S+)")
PATH = re.compile(r"(?<![\w./~-])(?:\./)?((?:scripts|ci|docs|\.github)/[A-Za-z0-9_./*-]+)")  # `./scripts/x` too
SPAN = re.compile(r"`([^`\n]+)`")
STEPLIKE = re.compile(r"[a-z][a-z0-9]*(?:_[a-z0-9]+)+(?:\[\d+/\d+\])?")
# Upgrade guides: the marker lines, the index section and the prompt anchors.
INDEX_TITLE = "Steps a person does on the running deployment"
MARKER = re.compile(r"\*\*(Operator step|Operator part|Not an operator step)\.\*\*(?: (.*))?$")
APPLIES = re.compile(r"<!-- applies: \S.* -->$")
BETWEEN = re.compile(r"^<!-- upgrade: \d+\.\d+\.\d+ to \d+\.\d+\.\d+ -->$", re.M)
STEP_HEAD = re.compile(r"### ([A-Z][0-9]+)\. (.+?)\s*$")
INDEX_LINE = re.compile(r"- \*\*([A-Z][0-9]+)\*\* ")
# Deployment-side terms. A step whose text names one of these must carry a marker (operator step, operator part, or the
# explicit `Not an operator step.` opt-out with its reason): this is where to add a term when a new kind of deployment-side
# action appears. Matched case-insensitively, whitespace-insensitively.
DEPLOY_TERMS = ["SECRET_KEY_BASE", "SAMEN_KMS_KEY_DIR", "master.key", "running release", "before you deploy"]
# Phrases the agent prompt must carry (whitespace-insensitive); each is the stable anchor of one rule.
PROMPT_ANCHORS = [
    ("key-material rule", "Never create, copy, move, delete or overwrite key material"),
    ("refused-start rule", "report the refusal message verbatim and stop"),
    ("operator steps in the final report", "the operator steps I must do, in order"),
]
ARGREF = re.compile(r"(?:(?<![\w-])(explain)|(--only-steps)|(--only)(?![-\w])|(--also))[ \t]+(\S+)")


def load_manifest():
    path = os.path.join(REPO, "ci", "steps.conf")
    try:
        text = open(path, encoding="utf-8").read()
    except OSError:
        raise SystemExit("docs_check: cannot read %s" % path)
    steps = set(re.findall(r"^\[step ([^\]\s]+)\]", text, re.M))
    groups = set(re.findall(r"^\[group ([^\]\s]+)\]", text, re.M))
    groups |= set(re.findall(r"^group\s*=\s*(\S+)", text, re.M))
    groups |= set(re.findall(r"^actions_job\s*=\s*(\S+)", text, re.M))
    apps = set(re.findall(r"^\[app ([^\]\s]+)\]", text, re.M))
    if not steps:
        raise SystemExit("docs_check: no [step …] stanzas in %s" % path)
    return steps, groups, apps


def load_help():
    p = subprocess.run(["bash", os.path.join(REPO, "scripts", "ci"), "--help"], cwd=REPO,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    text = p.stdout
    subs = set()
    for m in re.finditer(r"scripts/ci ([a-z][a-z|]*)", text):
        subs.update(m.group(1).split("|"))
    actions = set(re.findall(r"scripts/ci actions ([a-z]+)", text))
    flags = set(re.findall(r"--[a-z][a-z-]*", text)) | {"--help"}
    if "quick" not in subs or not flags:
        raise SystemExit("docs_check: could not read the subcommands out of `scripts/ci --help`:\n" + text[-800:])
    return subs, actions, flags


def lines_of(path):
    """(lineno, text) outside ```ini fences."""
    skip = False
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        s = line.strip()
        if s.startswith("```"):
            if skip:
                skip = False
                continue
            if s[3:].strip() == "ini":
                skip = True
                continue
        if not skip:
            yield n, line.rstrip("\n")


def strip_word(w):
    return w.strip("`.,;:)'\"…")


def check_commands(rel, n, line, subs, actions, flags, steps, groups, found, problems):
    for m in CMD.finditer(line):
        # from the first word on: `explain X` and `--only X` are matched in the tail, so it must include the word
        tail = line[m.start(1):].split("`")[0].split(" #")[0]
        for word in strip_word(m.group(1)).split("|"):
            if not word or not word[0].isalpha():
                continue
            found["sub"] += 1
            if word not in subs:
                problems.append("%s:%d: `scripts/ci %s` — no such subcommand (scripts/ci --help: %s)" % (rel, n, word, " ".join(sorted(subs))))
            elif word == "actions":
                nxt = re.match(r"\s*([a-z]+)", tail[len("actions"):])
                if nxt:
                    found["sub"] += 1
                    if nxt.group(1) not in actions:
                        problems.append("%s:%d: `scripts/ci actions %s` — no such action (scripts/ci --help: %s)" % (rel, n, nxt.group(1), " ".join(sorted(actions))))
        for flag in re.findall(r"(?<![\w-])--[a-z][a-z-]*", tail):
            found["flag"] += 1
            if flag not in flags:
                problems.append("%s:%d: `scripts/ci … %s` — not a flag in `scripts/ci --help`" % (rel, n, flag))
        for am in ARGREF.finditer(tail):
            kind = am.group(1) or am.group(2) or am.group(3) or am.group(4)
            for item in strip_word(am.group(5)).split(","):
                item = re.sub(r"\[\d+/\d+\]$", "", strip_word(item))
                if not item or item[0] in "<[$(-" or "<" in item:
                    continue
                found["step"] += 1
                ok = item in steps if kind in ("explain", "--only-steps") else (item in steps or item in groups)
                if not ok:
                    problems.append("%s:%d: `%s %s` — not %s in ci/steps.conf" % (rel, n, kind, item, "a step" if kind in ("explain", "--only-steps") else "a step or group"))


def check_step_tokens(rel, n, line, families, known, found, problems):
    for sm in SPAN.finditer(line):
        tok = sm.group(1)
        if STEPLIKE.fullmatch(tok) and tok.split("_")[0] in families:
            found["step"] += 1
            if re.sub(r"\[\d+/\d+\]$", "", tok) not in known:
                problems.append("%s:%d: `%s` looks like a CI step id but ci/steps.conf has no such step, group, app or job" % (rel, n, tok))


def check_paths(rel, n, line, found, problems):
    for m in PATH.finditer(line):
        tok = m.group(1).rstrip(".,;:)")
        if line[m.end():m.end() + 1] in ("<", "{") or ".." in tok or "NNN" in tok:
            continue
        found["path"] += 1
        full = os.path.join(REPO, tok)
        ok = bool(glob.glob(full)) if "*" in tok else os.path.exists(full)
        if not ok:
            problems.append("%s:%d: path `%s` does not exist" % (rel, n, tok))


def squash(text):
    return re.sub(r"\s+", " ", text)


def parse_steps(path):
    """[(id, heading, line, [body lines])] for every `### ID. heading` step, and the lines of every `## ` section by title."""
    steps, sections, cur, sec = [], {}, None, None
    fence = False
    for n, line in enumerate(open(path, encoding="utf-8"), 1):
        line = line.rstrip("\n")
        if line.lstrip().startswith("```"):
            fence = not fence
        if not fence and line.startswith("## "):
            cur, sec = None, line[3:].strip()
            sections[sec] = (n, [])
            continue
        if not fence:
            m = STEP_HEAD.fullmatch(line)
            if m:
                cur = (m.group(1), m.group(2), n, [])
                steps.append(cur)
                sec = None
                continue
            if line.startswith("### "):
                cur, sec = None, None
                continue
        if cur is not None:
            cur[3].append((n, line))
        elif sec is not None:
            sections[sec][1].append((n, line))
    return steps, sections


def check_upgrade_guide(rel, repo, problems, info):
    path = os.path.join(repo, rel)
    steps, sections = parse_steps(path)
    if not steps:
        problems.append("%s: no `### <ID>. <heading>` steps found — a check that finds nothing to check cannot go red" % rel)
        return
    if len(BETWEEN.findall(open(path, encoding="utf-8").read())) != 1:
        problems.append("%s: does not say once between which releases it lies: `<!-- upgrade: X.Y.Z to X.Y.Z -->`" % rel)
    marked, optouts = [], []
    for sid, head, ln, body in steps:
        if sum(1 for _, t in body if APPLIES.match(t)) != 1:
            problems.append("%s:%d: %s does not say once for which app it is: `<!-- applies: every -->`, or its conditions" % (rel, ln, sid))
        first = next(((n, t) for n, t in body if t.strip()), None)
        marks = [(n, MARKER.match(t.strip())) for n, t in body if MARKER.match(t.strip())]
        mk = MARKER.match(first[1].strip()) if first else None
        if marks and not (mk and marks[0][0] == first[0]):
            problems.append("%s:%d: %s carries a marker that is not the first line under its heading" % (rel, marks[0][0], sid))
        if len(marks) > 1:
            problems.append("%s:%d: %s carries more than one marker" % (rel, marks[1][0], sid))
        if mk:
            kind, text = mk.group(1), (mk.group(2) or "").strip()
            if not text:
                problems.append("%s:%d: %s: the `%s.` marker has no sentence" % (rel, first[0], sid, kind))
            if kind == "Not an operator step":
                optouts.append((sid, text))
            else:
                marked.append((sid, head, text))
            continue
        body_text = squash(head + " " + " ".join(t for _, t in body)).lower()
        for term in DEPLOY_TERMS:
            if term.lower() in body_text:
                problems.append("%s:%d: %s names `%s` but carries no marker: add `**Operator step.**` or `**Operator part.**` under its heading, "
                                "or `**Not an operator step.** <reason>`" % (rel, ln, sid, term))
                break
    if not marked:
        problems.append("%s: no step is marked as an operator step — a check that finds nothing to check cannot go red" % rel)
    sec = sections.get(INDEX_TITLE)
    if sec is None:
        problems.append("%s: no `## %s` section" % (rel, INDEX_TITLE))
    else:
        if sec[0] > steps[0][2]:
            problems.append("%s:%d: the `%s` section comes after the first step; it belongs before group A" % (rel, sec[0], INDEX_TITLE))
        entries = [(n, t) for n, t in sec[1] if INDEX_LINE.match(t)]
        want = ["- **%s** %s — %s" % (sid, head, text) for sid, head, text in marked]
        known = {sid for sid, _, _, _ in steps}
        marked_ids = {sid for sid, _, _ in marked}
        for n, t in entries:
            sid = INDEX_LINE.match(t).group(1)
            if sid not in known:
                problems.append("%s:%d: the index lists %s, which is not a step of this guide" % (rel, n, sid))
            elif sid not in marked_ids:
                problems.append("%s:%d: the index lists %s, which carries no Operator step / Operator part marker" % (rel, n, sid))
        listed = {INDEX_LINE.match(t).group(1) for _, t in entries}
        missing = [sid for sid, _, _ in marked if sid not in listed]
        for sid in missing:
            problems.append("%s: %s is marked but missing from the `%s` section" % (rel, sid, INDEX_TITLE))
        have = [t.strip() for _, t in entries]
        if not missing and not any(p.startswith(rel) and "the index lists" in p for p in problems) and have != want:
            if len(have) != len(want):
                problems.append("%s: the index lists %d step(s) but %d are marked (a step listed twice?)" % (rel, len(have), len(want)))
            else:
                h, w = next((h, w) for h, w in zip(have, want) if h != w)
                problems.append("%s: an index entry differs from its step (heading, sentence or order):\n      index: %s\n      step:  %s" % (rel, h, w))
    info["marked"] += len(marked)
    info["optouts"] += [(rel, o) for o in optouts]


def check_upgrade_prompt(rel, repo, problems):
    path = os.path.join(repo, rel)
    if not os.path.isfile(path):
        problems.append("%s: missing — every upgrade guide has a prompt" % rel)
        return
    text = squash(open(path, encoding="utf-8").read())
    if INDEX_TITLE not in text:
        problems.append("%s: does not name the guide's section by its exact title `%s`" % (rel, INDEX_TITLE))
    for what, phrase in PROMPT_ANCHORS:
        if phrase not in text:
            problems.append("%s: lacks the %s (anchor phrase `%s`)" % (rel, what, phrase))


def check_upgrade(repo, problems):
    updir = os.path.join(repo, "docs", "upgrade")
    if not os.path.isdir(updir) and os.environ.get("SAMEN_DOCS_REPO"):
        return None  # a fixture tree for another check
    guides = sorted(glob.glob(os.path.join(updir, "from-*.md")))
    if not guides:
        problems.append("docs/upgrade: no from-*.md guide — the upgrade docs must exist")
        return None
    info = {"marked": 0, "optouts": []}
    for g in guides:
        name = os.path.basename(g)
        check_upgrade_guide("docs/upgrade/" + name, repo, problems, info)
        check_upgrade_prompt("docs/upgrade/prompts/" + name, repo, problems)
    info["guides"] = len(guides)
    return info


def main(argv):
    files = argv or DEFAULT_FILES
    steps, groups, apps = load_manifest()
    subs, actions, flags = load_help()
    firsts = {}
    for s in steps:
        firsts[s.split("_")[0]] = firsts.get(s.split("_")[0], 0) + 1
    # every step id's first word (double_*, apply_*, ci_*, …), not only the big families: a misspelled
    # `double_swep` in prose is the same lie as a misspelled `dialyzer_*`. samen_* is also app names, DBs, roles.
    families = {k for k in firsts if k != "samen"}
    known = steps | groups | apps
    problems, totals = [], {"sub": 0, "flag": 0, "step": 0, "path": 0}
    for rel in files:
        path = os.path.join(REPO, rel)
        if not os.path.isfile(path):
            problems.append("%s: missing — the CI docs must exist" % rel)
            continue
        found = {"sub": 0, "flag": 0, "step": 0, "path": 0}
        for n, line in lines_of(path):
            check_commands(rel, n, line, subs, actions, flags, steps, groups, found, problems)
            check_step_tokens(rel, n, line, families, known, found, problems)
            check_paths(rel, n, line, found, problems)
        if found["sub"] == 0 or found["path"] == 0 or (rel.endswith("ci.md") and found["step"] == 0):
            problems.append("%s: vacuous — resolved %d subcommand(s), %d step id(s), %d path(s); a check that finds nothing to check cannot go red" % (
                rel, found["sub"], found["step"], found["path"]))
        for k in totals:
            totals[k] += found[k]
    claude = os.path.join(REPO, "CLAUDE.md")
    if "CLAUDE.md" in files and os.path.isfile(claude) and "docs/ci.md" not in open(claude, encoding="utf-8").read():
        problems.append("CLAUDE.md: does not point at docs/ci.md (the pointer is how an agent finds the reference)")
    up = check_upgrade(REPO, problems) if not argv else None
    if problems:
        for p in problems:
            print("DOCS_CHECK: DRIFT  " + p)
        print("DOCS_CHECK: FAILED — %d problem(s). Fix the document (or the tooling it names); the check is not the thing to edit." % len(problems))
        return 1
    print("DOCS_CHECK: OK (%s: %d subcommand(s), %d flag(s), %d step id(s), %d path(s) resolve)" % (
        ", ".join(files), totals["sub"], totals["flag"], totals["step"], totals["path"]))
    if up:
        print("DOCS_CHECK: upgrade OK (%d guide(s), %d operator step(s)/part(s) indexed, %d opt-out(s)%s)" % (
            up["guides"], up["marked"], len(up["optouts"]), "".join("; %s %s: %s" % (r.rsplit("/", 1)[-1], sid, why) for r, (sid, why) in up["optouts"])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
