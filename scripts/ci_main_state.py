#!/usr/bin/env python3
"""scripts/ci_main_state.py - the state of main's own runs: `after-merge` and `nightly` (ADR-053 section 8). Read-only, through `gh api`.

  ci_main_state.py covered --head SHA            what the after-merge run starts from: the newest commit a green run covered.
                                                 Prints `base=<sha>` and `moved=<true|false>`, also to $GITHUB_OUTPUT when set.
  ci_main_state.py conclude --plan RESULT --moved true|false|'' --ci RESULT [--verified true]
                                                 the after-merge run's own verdict
  ci_main_state.py gate --pr N                   may a pull request merge? The last completed run of both workflows on main must be
                                                 green and recent; the label `repairs-main` lets the pull request that repairs main pass.

THE CONTRACTS (cases MAINGATE and MERGEDRANGE of scripts/ci_test.sh; do not weaken any of them):
  - a state that cannot be read is a failure, with or without the label;
  - a run that is not `success` is red, whatever its other name (cancelled, timed_out, skipped, no conclusion);
  - a workflow that never completed a run passes only while it is new (GRACE_H), and says so; one that stopped completing runs fails;
  - "nothing to do" is only ever said of a commit that a green run covered.

$GITHUB_REPOSITORY names the repository; `gh` needs a token with contents, actions and pull-requests read. Python 3.9 stdlib only.
"""
import calendar
import json
import os
import re
import subprocess
import sys
import time

REPO_DIR = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
AFTER, NIGHTLY = "after-merge.yml", "nightly.yml"
MAX_AGE_H = {AFTER: 24, NIGHTLY: 60}  # every 6 hours / every night, with room for a late schedule
GRACE_H = 24
EVENTS = ("schedule", "workflow_dispatch")
LABEL = "repairs-main"


class Unreadable(Exception):
    pass


def api(path):
    try:
        p = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github+json", path], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Unreadable("gh api %s: %s" % (path, e))
    if p.returncode != 0:
        raise Unreadable("gh api %s: exit %d: %s" % (path, p.returncode, p.stderr.decode(errors="replace").strip()[:300]))
    try:
        return json.loads(p.stdout.decode())
    except ValueError:
        raise Unreadable("gh api %s: the answer is not JSON" % path)


def repo():
    r = os.environ.get("GITHUB_REPOSITORY", "")
    if not re.match(r"^[\w.-]+/[\w.-]+$", r):
        raise Unreadable("GITHUB_REPOSITORY is not owner/name: %r" % r)
    return r


def field(d, key, kind):
    if not isinstance(d, dict) or not isinstance(d.get(key), kind):
        raise Unreadable("the answer has no usable %r" % key)
    return d[key]


def age_h(stamp):
    m = re.match(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)$", stamp)
    if not m:
        raise Unreadable("not a time: %r" % stamp)
    t = calendar.timegm(time.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S"))
    if m.group(2) != "Z":
        t -= (1 if m.group(2)[0] == "+" else -1) * (int(m.group(2)[1:3]) * 3600 + int(m.group(2)[4:6]) * 60)
    return (time.time() - t) / 3600.0


def runs(workflow, only_green=False):
    """The runs of `workflow` on main, newest first. A run of a fork's branch called main, or of another event, is not main's."""
    r = repo()
    d = api("repos/%s/actions/workflows/%s/runs?branch=main&per_page=50%s" % (r, workflow, "&status=success" if only_green else ""))
    out = []
    for x in field(d, "workflow_runs", list):
        head = field(field(x, "head_repository", dict), "full_name", str)
        if field(x, "head_branch", str) == "main" and field(x, "event", str) in EVENTS and head == r:
            field(x, "run_number", int), field(x, "status", str), field(x, "head_sha", str), field(x, "html_url", str), field(x, "created_at", str)
            out.append(x)
    return sorted(out, key=lambda x: -x["run_number"])


def git(*args):
    return subprocess.run(["git", "-C", REPO_DIR] + list(args), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)


def covered(head):
    """(base, moved): the green run of either workflow whose commit is the nearest ancestor of `head`. A green nightly ran the whole
    corpus and the whole watch-list on its commit, so it covers everything up to it as a green after-merge run does."""
    best = None
    for w in (AFTER, NIGHTLY):
        for x in runs(w, only_green=True):
            sha = x["head_sha"]
            if x.get("conclusion") != "success" or git("merge-base", "--is-ancestor", sha, head).returncode != 0:
                continue
            n = git("rev-list", "--count", "%s..%s" % (sha, head))
            if n.returncode != 0:
                raise Unreadable("git cannot count the commits since %s" % sha[:12])
            if best is None or int(n.stdout) < best[0]:
                best = (int(n.stdout), sha, x["html_url"])
    if best is None:
        raise Unreadable("no green run of %s or %s covers a commit in the history of %s: run the nightly once on main "
                         "(it replays everything), then this one starts from it" % (AFTER, NIGHTLY, head[:12]))
    print("the newest green run that covers main: %s at %s, %d commit(s) before %s" % (best[2], best[1][:12], best[0], head[:12]))
    return best[1], best[0] > 0


def conclude(plan, moved, ci, verified):
    if plan == "success" and moved == "false" and ci == "skipped":
        print("AFTER MERGE: PASS - main has not moved since a green run covered it; nothing to replay")
        return 0
    if plan == "success" and moved == "true" and ci == "success" and verified == "true":
        print("AFTER MERGE: PASS - everything merged since the last green run was replayed")
        return 0
    print("::error::AFTER MERGE: FAIL - plan=%s moved=%s ci=%s verified=%s" % (plan, moved, ci, verified))
    return 1


def names(path):
    d = api("repos/%s/contents/%s?ref=main" % (repo(), path))
    if not isinstance(d, list) or not d:
        raise Unreadable("the listing of %s on main is not a list" % path)
    return [field(x, "name", str) for x in d]


def workflow_state(w):
    """-> (ok, sentence) for one workflow on main."""
    flows = names(".github/workflows")
    if w not in flows:
        if w == AFTER and NIGHTLY in flows and "break_tiers.py" not in names("scripts"):
            return True, "%s: not on main yet, and main defers nothing yet (no scripts/break_tiers.py there): nothing to wait for" % w
        return False, "%s is not on main: nothing replays what a pull request defers" % w
    rec = api("repos/%s/actions/workflows/%s" % (repo(), w))
    if field(rec, "state", str) != "active":
        return False, "%s is %s: it runs no more" % (w, rec["state"])
    done = [x for x in runs(w) if x["status"] == "completed"]
    if not done:
        age = age_h(field(rec, "created_at", str))
        if age <= GRACE_H:
            return True, "%s: NEVER COMPLETED A RUN YET; it is %.1f h old and has %d h for the first one" % (w, age, GRACE_H)
        return False, "%s never completed a run on main in the %.0f h it exists" % (w, age)
    last = done[0]
    where = "run %d on %s, %s" % (last["run_number"], last["head_sha"][:12], last["html_url"])
    if last.get("conclusion") != "success":
        return False, "%s is RED: its last completed run is %s (%s)" % (w, last.get("conclusion") or "without a conclusion", where)
    age = age_h(last["created_at"])
    if age > MAX_AGE_H[w]:
        return False, "%s is OVERDUE: its last completed run started %.0f h ago, the limit is %d h (%s)" % (w, age, MAX_AGE_H[w], where)
    return True, "%s: green, %.1f h ago (%s)" % (w, age, where)


def gate(pr):
    p = api("repos/%s/pulls/%s" % (repo(), pr))
    labels = [field(x, "name", str) for x in field(p, "labels", list)]
    print("### Is main green?")
    print("")
    red = []
    for w in (AFTER, NIGHTLY):
        ok, why = workflow_state(w)
        print("- %s %s" % ("ok" if ok else "**RED**", why))
        if not ok:
            red.append(why)
    print("")
    if not red:
        print("MAIN STATE: PASS")
        return 0
    if LABEL in labels:
        print("::warning::pull request %s carries the label %s: it merges over a red main" % (pr, LABEL))
        print("MAIN STATE: EXCEPTION - pull request %s carries the label `%s`, so it may merge while main is red: %s" % (pr, LABEL, "; ".join(red)))
        return 0
    print("::error::main is red: %s" % "; ".join(red))
    print("MAIN STATE: FAIL - new merges wait until main is green. The pull request that repairs main takes the label `%s`; then "
          "run this job again." % LABEL)
    return 1


def main(argv):
    opts, rest = {}, argv[1:]
    while rest:
        if not rest[0].startswith("--") or len(rest) < 2 or rest[0] in opts:
            sys.stderr.write(__doc__)
            return 2
        opts[rest[0]], rest = rest[1], rest[2:]
    cmd = argv[0] if argv else ""
    try:
        if cmd == "covered" and set(opts) == {"--head"} and re.match(r"^[0-9a-f]{40}$", opts["--head"]):
            base, moved = covered(opts["--head"])
            lines = "base=%s\nmoved=%s\n" % (base, "true" if moved else "false")
            sys.stdout.write(lines)
            if os.environ.get("GITHUB_OUTPUT"):
                with open(os.environ["GITHUB_OUTPUT"], "a") as f:
                    f.write(lines)
            return 0
        if cmd == "conclude" and {"--plan", "--moved", "--ci"} <= set(opts) <= {"--plan", "--moved", "--ci", "--verified"}:
            return conclude(opts["--plan"], opts["--moved"], opts["--ci"], opts.get("--verified", ""))
        if cmd == "gate" and set(opts) == {"--pr"} and re.match(r"^[0-9]+$", opts["--pr"]):
            return gate(opts["--pr"])
    except Unreadable as e:
        print("::error::the state of main cannot be read: %s" % e)
        print("MAIN STATE: UNREADABLE - that is a failure, not a pass: %s" % e)
        return 1
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
