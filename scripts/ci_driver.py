#!/usr/bin/env python3
"""scripts/ci_driver.py — the ADR-053 CI driver. Run it through `scripts/ci`; `scripts/ci --help`.

ONE driver, three modes, over ONE manifest (ci/steps.conf):

  quick   inside a round — diff-aware vs the merge-base with --base (tracked + untracked-not-
          ignored), affected steps only. Never claims PR-ready.
  pr      before a PR — everything ./ci.sh ran + the sabotages and tier-1 mutants touching the diff.
  full    nightly / milestone — pr + the whole sabotage corpus + the whole mutation watch-list +
          the multinode tier.
  fast    the ./ci-fast.sh subset (spikes · samen_core · samen_web). Never claims PR-ready.
  merged  after a merge (ADR-053 section 9) — every sabotage and tier-1 mutant selected by what was merged since --base,
          the ones a pull request deferred among them. Never claims PR-ready.

THE CONTRACTS (each has a red-path test in scripts/ci_test.sh; do not weaken any of them):
  C1  a run is PASS only when EVERY planned step is PASS or CACHED — a step the budget deferred,
      an interrupted step and a step never reached all leave the run INCOMPLETE, never PASS.
  C2  the cache key is the content of every declared input (tracked + untracked-not-ignored) +
      the toolchain + the step's own definition; a step with no declared inputs is never cached.
  C3  only a PASS is ever cached — never a FAIL, never a FLAKY.
  C4  quick (and fast, and any --only run) never prints a PR-ready verdict.
  C5  a failing ExUnit test is re-run ONCE in isolation and labelled FLAKY if it then passes —
      and a FLAKY step still fails the run.
  C6  a step's exit code is collected explicitly for every concurrently running process; a
      failure is never lost, so the wrappers can never print ALL PASSED over one.
  C9  quick selects every step whose inputs match a changed path, with apps expanded through the
      explicit dependency graph (a samen_core change selects every dependant).

Python 3.9 stdlib only (macOS system python). No third-party imports.
"""
import configparser
import fcntl
import fnmatch
import hashlib
import json
import math
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

KEY_VERSION = "adr053-2"  # bump to invalidate every cached PASS after a semantic driver change

SELF_DIR = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.environ.get("SAMEN_CI_REPO") or os.path.join(SELF_DIR, ".."))
MANIFEST = os.path.abspath(os.environ.get("SAMEN_CI_MANIFEST") or os.path.join(REPO, "ci", "steps.conf"))
HOME = os.path.abspath(os.environ.get("SAMEN_CI_HOME") or os.path.join(REPO, "_ci"))

MODES = ("quick", "fast", "pr", "full", "merged")
NOT_PR_READY = "NOT PR-READY — run: scripts/ci pr"
DONE = ("PASS", "CACHED")

USAGE = """\
usage: scripts/ci quick|fast|pr|full|merged [--budget S] [-j N] [--only STEP|GROUP[,…] | --only-steps STEP[,…]] [--also STEP|GROUP]
                                     [--no-cache] [--base REF] [--keep-going] [--markers] [--plan]
                                     [--slice i/n] [--require-base]
       scripts/ci resume [--budget S] [-j N] [--markers]
       scripts/ci status
       scripts/ci list [MODE] [--markers] [--apps] [--also STEP]
       scripts/ci explain STEP [--base REF]
       scripts/ci actions plan MODE [--json] [--selection [--base REF]]
                                                      (GitHub Actions: job matrix + exclusions; fails on a
                                                       step in no job, in two, or excluded without a reason;
                                                       --selection sizes the --changed jobs' timeouts from
                                                       the real selection vs --base)
       scripts/ci actions verify MODE --results DIR --expect-head SHA [--expect-base SHA] [--from-plan plan.json]
                                                      (every planned step ran, once, PASS, on commit SHA)
       scripts/ci actions summary [--last FILE]       (markdown verdict + failure digest for $GITHUB_STEP_SUMMARY)

  --budget S    stop STARTING steps once the next one's est_s would overrun S seconds of this
                invocation (default 540; 0 = no budget). The first step of an invocation always
                runs (never-cached steps do not count as the first). Ends `INCOMPLETE n/m — continue: scripts/ci resume`.
  -j N          concurrent non-serial steps (default: cores/2).
  --only X      run only these steps/groups (comma-separated). A filtered run is never PR-ready.
  --only-steps X  like --only, but X are step IDS only (a step named like a group does not select the group).
  --also X      add an opt-in step/group outside the mode (./ci.sh maps SAMEN_SABOTAGE=1 etc.).
  --no-cache    ignore cached PASSes (this run's own progress still resumes).
  --base REF    diff base for quick / --changed steps / the double sweep (default origin/main).
  --keep-going  keep starting steps after a failure (default: stop at the first failure).
  --markers     also print the legacy `==> … PASSED` marker lines (the ./ci.sh wrappers).
  --slice i/n   run only the i-th of n balanced slices of every sharded step (nightly Actions matrix); each
                slice's PROCESSED count must equal its chunk, and `actions verify` sums them to the total.
  --require-base  FAIL (exit 2, last.json ERROR) when --base does not resolve, in any mode (Actions: a
                missing base must never read as a pass).
  --plan        print what would run (and what is CACHED) and exit; runs nothing, writes no state.

Exit: 0 PASS · 1 FAIL · 2 usage/environment · 3 INCOMPLETE · 130 interrupted.
State: _ci/state.json (resume), _ci/last.json (verdict, machine-readable), _ci/logs/, _ci/cache/.
"""


class UsageError(Exception):
    pass


# ── small utilities ─────────────────────────────────────────────────────────────────────────────
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def out(line=""):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def git(*args, check=True, env=None, binary=False):
    p = subprocess.run(["git", "-C", REPO] + list(args), stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, env=env)
    if check and p.returncode != 0:
        raise UsageError("git %s failed: %s" % (" ".join(args), p.stderr.decode(errors="replace").strip()))
    return p.stdout if binary else p.stdout.decode(errors="replace")


def atomic_write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp.%d" % os.getpid()
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2, sort_keys=False)
        f.write("\n")
    os.replace(tmp, path)


# Self-test seams (scripts/ci_test.sh LAUNCHREC) — test-only, documented in docs/ci.md, and stripped from every step's
# environment (step_base_env) so a step can never make a nested driver hold.
TEST_SEAMS = ("SAMEN_CI_TEST_HOLD_LAUNCH", "SAMEN_CI_TEST_HOLD_KIND", "SAMEN_CI_TEST_HOLD_LIMIT_S",
              "SAMEN_CI_TEST_TERM_GRACE_S", "SAMEN_CI_TEST_KILL_LINGER_S", "SAMEN_CI_TEST_KILL_WAIT_S",
              "SAMEN_CI_SELFTEST")
# The seams that carry a number of seconds, and the marker only scripts/ci_test.sh sets: no seam is honoured without it.
NUMERIC_SEAMS = ("SAMEN_CI_TEST_HOLD_LIMIT_S", "SAMEN_CI_TEST_TERM_GRACE_S", "SAMEN_CI_TEST_KILL_LINGER_S",
                 "SAMEN_CI_TEST_KILL_WAIT_S")
SELFTEST_MARKER = ("SAMEN_CI_SELFTEST", "ci_test.sh")


def check_test_seams():
    """A SAMEN_CI_TEST_* seam changes how the driver launches, stops and waits (a zero SIGTERM grace skips the traps that
    restore the tree), so it must never alter a real run silently: set without the self-test marker, or with a value that
    is not a finite number of seconds >= 0 (or an unknown HOLD_KIND), it is REFUSED here, at startup, before any step runs
    and naming the variable — never raised from inside terminate_all, which would orphan the groups."""
    set_ = [k for k in TEST_SEAMS if k != SELFTEST_MARKER[0] and k in os.environ]
    if not set_:
        return
    if os.environ.get(SELFTEST_MARKER[0]) != SELFTEST_MARKER[1]:
        raise UsageError("%s is a test-only seam of scripts/ci_test.sh and is refused outside it (unset it) — it would "
                         "change how this run stops and waits" % ", ".join(set_))
    for k in NUMERIC_SEAMS:
        v = os.environ.get(k)
        if v is None:
            continue
        try:
            ok = math.isfinite(float(v)) and float(v) >= 0
        except ValueError:
            ok = False
        if not ok:
            raise UsageError("%s=%r is not a number of seconds >= 0" % (k, v))
    if os.environ.get("SAMEN_CI_TEST_HOLD_KIND", "step") not in ("step", "rerun"):
        raise UsageError("SAMEN_CI_TEST_HOLD_KIND=%r is not step or rerun" % os.environ["SAMEN_CI_TEST_HOLD_KIND"])

# After SIGKILL the group is waited on until it is GONE (not merely until the leader is reaped): a SIGKILLed grandchild is
# a zombie until launchd/init reaps it, and under load that is long enough for "the driver exited, nothing of mine is
# running" to be false. SIGKILL cannot be handled, so this converges as soon as the kernel has torn the members down; 10 s
# only ever expires for a process stuck in uninterruptible sleep (it would survive any signal), and then the driver says so.
KILL_WAIT_S = 10.0
TERM_GRACE_S = 20.0


def seam_float(name, default):
    """A test-only numeric seam (docs/ci.md): unset -> the production value."""
    v = os.environ.get(name)
    return float(v) if v else default


def group_alive(pg):
    """True while any process of group `pg` exists (signal 0: ProcessLookupError means none is left)."""
    try:
        os.killpg(pg, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def hold_launch_for_test(pgid, kind, interrupted):
    """Self-test seam: with SAMEN_CI_TEST_HOLD_LAUNCH=<file> the driver records the launched process group in <file> and
    then BLOCKS, at the exact point between launching (a step, or the flaky rerun: SAMEN_CI_TEST_HOLD_KIND=step|rerun,
    default step) and persisting that it runs — so a test can SIGKILL the driver there instead of racing it. The hold is
    bounded (SAMEN_CI_TEST_HOLD_LIMIT_S, default 60): on expiry the driver FAILS LOUDLY naming this seam. It honours the
    driver's interrupt flag (SIGINT/SIGTERM/SIGHUP): returns False, and the caller must not release the held process.
    Returns True when there is nothing to hold or the hold ended without an interrupt (never: expiry raises)."""
    path = os.environ.get("SAMEN_CI_TEST_HOLD_LAUNCH")
    if not path or os.environ.get("SAMEN_CI_TEST_HOLD_KIND", "step") != kind:
        return True
    atomic_write_json(path, {"pgid": pgid, "kind": kind})
    limit = float(os.environ.get("SAMEN_CI_TEST_HOLD_LIMIT_S", "60"))
    deadline = time.time() + limit
    while not interrupted():
        if time.time() >= deadline:
            raise RuntimeError("SAMEN_CI_TEST_HOLD_LAUNCH: the test seam held the %s launch for %gs and nothing killed "
                               "the driver — it is test-only (scripts/ci_test.sh LAUNCHREC); unset it" % (kind, limit))
        time.sleep(0.05)
    return False


def read_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def safe_name(step_id):
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", step_id)


def fmt_s(x):
    return "%.1fs" % x


# ── manifest ────────────────────────────────────────────────────────────────────────────────────
STEP_KEYS = {"cmd", "cwd", "modes", "inputs", "reads", "always", "serial", "locks", "est_s", "group",
             "marker", "marker_if", "skip_marker", "echo_log", "exunit_dir", "superseded_by",
             "shard_list", "shard_kind", "shard_item", "shard_total", "shard_each_s", "shard_target_s",
             "shard_check", "shard_cost", "unsharded_cmd", "desc", "actions_job", "actions_skip", "actions_dirs", "actions_slices",
             "shard_rates", "shard_rate_item", "actions_slice_max_s", "shard_overhead_s", "shard_item_kind", "shard_slice_cost",
             "defer_total", "defer_item",
             "shards_on_actions_only", "actions_slice_target_s", "actions_slice_target_jobs"}


class Step(object):
    def __init__(self, sid, d):
        unknown = set(d) - STEP_KEYS
        if unknown:
            raise UsageError("manifest: step %s has unknown key(s): %s" % (sid, ", ".join(sorted(unknown))))
        if "cmd" not in d:
            raise UsageError("manifest: step %s has no cmd" % sid)
        self.id = sid
        self.cmd = d["cmd"]
        self.cwd = (d.get("cwd") or ".").strip().rstrip("/") or "."
        self.modes = set(d.get("modes", "").split())
        bad = self.modes - set(MODES)
        if bad:
            raise UsageError("manifest: step %s: unknown mode(s) %s" % (sid, " ".join(sorted(bad))))
        self.inputs = d.get("inputs", "").split()
        self.reads = d.get("reads", "").split()
        self.always = d.get("always", "0").strip() == "1"
        self.serial = d.get("serial", "0").strip() == "1"
        self.locks = set(d.get("locks", "").split())
        if self.cwd != ".":
            self.locks.add("dir:" + self.cwd)  # one mix process per project dir: no _build/deps race
        self.est = float(d.get("est_s", "30"))
        self.group = (d.get("group") or "").strip()
        self.markers = [l.strip() for l in d.get("marker", "").split("\n") if l.strip()]
        self.marker_if = d.get("marker_if", "").strip() or None
        self.skip_marker = d.get("skip_marker", "").strip() or None
        self.echo_log = d.get("echo_log", "").strip() or None
        self.exunit_dir = (d.get("exunit_dir") or "").strip() or None
        self.superseded_by = d.get("superseded_by", "").split()
        self.shard_list = d.get("shard_list", "").strip() or None
        self.shard_kind = d.get("shard_kind", "").strip() or None
        self.shard_item = d.get("shard_item", "").strip() or None
        self.shard_total = d.get("shard_total", "").strip() or None
        self.shard_each = float(d.get("shard_each_s", "30"))
        self.shard_target = float(d.get("shard_target_s", "300"))
        self.shard_check = d.get("shard_check", "").strip() or None
        # the FIXED cost of one invocation of the step's command (a mutate.sh run: lint, compile, baseline ~50 s), paid once
        # per chunk, not per item: a chunk of n items costs overhead + n x per-item. Without it a one-item chunk "teaches"
        # a per-item rate of overhead + each, the rate ratchets up (it never comes down within a factor of 4) and a small
        # selection is planned as single-item chunks that each pay the overhead again.
        self.shard_overhead = float(d.get("shard_overhead_s", "0"))
        # (rates) a SELECTION is sized per item kind, not at one flat rate: `shard_rates` is a committed TSV
        # (item path, seconds per item, measurement source) and `shard_rate_item` a regex over the lister's output with two
        # groups (item path, count). `actions plan --selection` then sizes the job as the sum of count x rate (the flat
        # `shard_each_s` for a path with no row) and, past `actions_slice_max_s` of work per job, splits it into slices.
        self.shard_rates = d.get("shard_rates", "").strip() or None
        self.shard_rate_item = d.get("shard_rate_item", "").strip() or None
        self.slice_max = float(d["actions_slice_max_s"]) if d.get("actions_slice_max_s", "").strip() else None
        if bool(self.shard_rates) != bool(self.shard_rate_item) or (self.slice_max and not self.shard_rates):
            raise UsageError("manifest: step %s: shard_rates and shard_rate_item go together, and actions_slice_max_s needs them" % sid)
        # `actions_slice_target_s` (with `actions_slice_target_jobs`): the wall-clock a PR job should take. A selection that fits one job
        # under actions_slice_max_s is still cut into slices of about this much work, into at most that many jobs; past
        # them only actions_slice_max_s adds slices (runners are shared by every open pull request).
        self.slice_target = float(d["actions_slice_target_s"]) if d.get("actions_slice_target_s", "").strip() else None
        self.slice_target_jobs = int(d["actions_slice_target_jobs"]) if d.get("actions_slice_target_jobs", "").strip() else None
        if bool(self.slice_target) != bool(self.slice_target_jobs) or (self.slice_target and not self.slice_max):
            raise UsageError("manifest: step %s: actions_slice_target_s and actions_slice_target_jobs go together, with actions_slice_max_s" % sid)
        # (ranges) `shard_item_kind`: a regex over the lister's output with two groups (item, kind) - the kind whose rate in
        # `shard_rates` prices that item. A SLICED step then balances its slices by that cost, not by item count
        self.shard_item_kind = d.get("shard_item_kind", "").strip() or None
        if self.shard_item_kind and not self.shard_rates:
            raise UsageError("manifest: step %s: shard_item_kind needs shard_rates" % sid)
        # (modulo) `shard_slice_cost = 1`: the Actions slices of this step are COST-balanced by the runner itself - the step's command
        # takes `--slice i/n --rates <shard_rates> --flat-rate <shard_each_s>` (scripts/mutate.sh) instead of the round-robin
        # `--shard i/n` - so a slice's work is the sum of its mutants' rates and `actions plan --selection` prints every slice's estimate.
        self.shard_slice_cost = d.get("shard_slice_cost", "").strip() == "1"
        if self.shard_slice_cost and (not self.shard_rates or self.shard_kind != "modulo"):
            raise UsageError("manifest: step %s: shard_slice_cost needs shard_rates and shard_kind = modulo" % sid)
        # (P5) how to read a per-item wall-clock out of a sub-step's log: ONE regex, two groups (item name, seconds).
        # With it, `ranges` chunks are cost-weighted by what each item last cost on this machine.
        self.shard_cost = d.get("shard_cost", "").strip() or None
        if self.shard_cost:
            try:
                if re.compile(self.shard_cost, re.M).groups != 2:
                    raise ValueError("needs exactly two groups (item name, seconds)")
            except (re.error, ValueError) as e:
                raise UsageError("manifest: step %s: shard_cost %s" % (sid, e))
            if self.shard_kind != "ranges":
                raise UsageError("manifest: step %s: shard_cost needs shard_kind = ranges" % sid)
        self.unsharded_cmd = d.get("unsharded_cmd") or None
        # what this step's lister left to the after-merge run: its own count and each item (ADR-053 section 9)
        self.defer_total = d.get("defer_total", "").strip() or None
        self.defer_item = d.get("defer_item", "").strip() or None
        if bool(self.defer_total) != bool(self.defer_item) or (self.defer_total and not self.shard_list):
            raise UsageError("manifest: step %s: defer_total and defer_item go together, on a sharded step" % sid)
        # GitHub Actions placement (ADR-053 §2.8): the job this step runs in (default: its group), or
        # an explicit exclusion with its reason. None = key absent (an EMPTY actions_skip is "").
        self.actions_job = d["actions_job"].strip() if "actions_job" in d else None
        self.actions_skip = d["actions_skip"].strip() if "actions_skip" in d else None
        # mix projects whose deps/_build (and PLTs) the Actions job caches; default: cwd + app: inputs
        self.actions_dirs = d.get("actions_dirs", "").split() if "actions_dirs" in d else None
        # nightly: split this sharded step across N parallel jobs (scripts/ci full --slice i/N)
        self.actions_slices = int(d["actions_slices"]) if d.get("actions_slices", "").strip() else None
        if self.actions_slices is not None and (not d.get("shard_list") or self.actions_slices < 2):
            raise UsageError("manifest: step %s: actions_slices needs a sharded step (shard_list) and N >= 2" % sid)
        # a step that only GitHub Actions divides (a test suite over several jobs): without --slice it runs `unsharded_cmd` whole,
        # budget or not, under its own id
        self.actions_only = d.get("shards_on_actions_only", "").strip() == "1"
        if self.actions_only and not (self.actions_slices and self.unsharded_cmd):
            raise UsageError("manifest: step %s: shards_on_actions_only needs actions_slices and unsharded_cmd" % sid)
        if self.shard_list and self.shard_kind not in ("ranges", "modulo"):
            raise UsageError("manifest: step %s: shard_kind must be ranges|modulo" % sid)
        # the lister's OWN count is required: an item regex that stops matching (the lister's
        # output format drifted) must FAIL the step, never shrink the selection to "0 — PASS"
        if self.shard_list and not self.shard_total:
            raise UsageError("manifest: step %s: a sharded step needs shard_total (the lister's own count)" % sid)
        if self.shard_kind == "ranges" and not self.shard_item:
            raise UsageError("manifest: step %s: ranges sharding needs shard_item" % sid)
        # runtime (filled by the planner)
        self.parent = None
        self.shard_args = ""
        self.shard_items = None
        self.expected = None       # shard_check expectation
        self.processed = None      # what the sub-step reported (shard_check)
        self.selected_total = None # the lister's own count of the whole selection
        self.cost_sum = None       # (P5) the summed learned weight of this chunk's items (cost-weighted shards)
        self.preset = None         # ("PASS"|"FAIL", note) decided at plan time (empty shard / list error)
        self.key = None

    def definition(self, apps):
        """What the cache key hashes about the step itself (not est/locks/markers/modes)."""
        return {
            "v": KEY_VERSION, "id": self.parent or self.id, "cmd": self.cmd, "cwd": self.cwd,
            "inputs": expand_tokens(self.inputs, apps), "reads": expand_tokens(self.reads, apps),
            "exunit_dir": self.exunit_dir, "shard_args": self.shard_args,
            "shard_items": self.shard_items, "shard_check": self.shard_check,
        }


class Manifest(object):
    def __init__(self, path):
        if not os.path.isfile(path):
            raise UsageError("manifest not found: %s" % path)
        cp = configparser.ConfigParser(interpolation=None, delimiters=("=",), comment_prefixes=("#",),
                                       inline_comment_prefixes=None, empty_lines_in_values=False,
                                       strict=True, default_section="__none__")
        cp.optionxform = str
        try:
            with open(path) as f:
                cp.read_file(f)
        except configparser.Error as e:
            raise UsageError("manifest %s: %s" % (path, e))
        self.apps, self.groups, self.steps = {}, {}, []
        for sec in cp.sections():
            kind, _, name = sec.partition(" ")
            d = dict(cp[sec])
            if kind == "app":
                p = d.get("path", name + "/").strip()
                self.apps[name] = {"path": p if p.endswith("/") else p + "/", "deps": d.get("deps", "").split()}
            elif kind == "group":
                self.groups[name] = {"markers": [l.strip() for l in d.get("marker", "").split("\n") if l.strip()]}
            elif kind == "step":
                self.steps.append(Step(name, d))
            else:
                raise UsageError("manifest: unknown section [%s]" % sec)
        ids = [s.id for s in self.steps]
        for a, v in self.apps.items():
            for dep in v["deps"]:
                if dep not in self.apps:
                    raise UsageError("manifest: app %s depends on unknown app %s" % (a, dep))
        for s in self.steps:
            for tok in s.inputs + s.reads:
                if tok.startswith("app:") and tok[4:] not in self.apps:
                    raise UsageError("manifest: step %s names unknown app %s" % (s.id, tok))
            for x in s.superseded_by:
                if x not in ids:
                    raise UsageError("manifest: step %s superseded_by unknown step %s" % (s.id, x))
        transitive_deps(self.apps)  # raises on a cycle

    def by_id(self, sid):
        for s in self.steps:
            if s.id == sid:
                return s
        return None


def transitive_deps(apps, name=None):
    def walk(n, seen, stack):
        if n in stack:
            raise UsageError("manifest: dependency cycle through app %s" % n)
        for d in apps[n]["deps"]:
            if d not in seen:
                seen.append(d)
                walk(d, seen, stack + [n])
        return seen
    if name is None:
        for n in apps:
            walk(n, [], [])
        return None
    return walk(name, [], [])


def expand_tokens(tokens, apps):
    """-> sorted list of normalized rules: 'inc:<pat>', 'inc:<pat>|-<exc>', 'exc:<pat>', '@base'."""
    rules = set()
    for t in tokens:
        if t == "@base":
            rules.add("@base")
        elif t.startswith("!"):
            rules.add("exc:" + t[1:])
        elif t.startswith("app:"):
            name = t[4:]
            rules.add("inc:" + apps[name]["path"])
            for dep in transitive_deps(apps, name):
                p = apps[dep]["path"]
                rules.add("inc:%s|-%stest/" % (p, p))
        else:
            rules.add("inc:" + t)
    # an unconditional include of a path makes its excluded-variant redundant
    plain = {r[4:] for r in rules if r.startswith("inc:") and "|-" not in r}
    rules = {r for r in rules if not (r.startswith("inc:") and "|-" in r and r[4:].split("|-")[0] in plain)}
    return sorted(rules)


def pat_match(path, pat):
    if pat == "**":
        return True
    if pat.endswith("/"):
        return path.startswith(pat)
    if any(c in pat for c in "*?["):
        return fnmatch.fnmatchcase(path, pat)
    return path == pat or path.startswith(pat + "/")


def make_matcher(rules):
    incs, excs = [], []
    for r in rules:
        if r.startswith("inc:"):
            body = r[4:]
            if "|-" in body:
                p, e = body.split("|-", 1)
                incs.append((p, e))
            else:
                incs.append((body, None))
        elif r.startswith("exc:"):
            excs.append(r[4:])

    def m(path):
        if any(pat_match(path, e) for e in excs):
            return False
        for p, e in incs:
            if pat_match(path, p) and not (e and pat_match(path, e)):
                return True
        return False
    return m


# ── repository snapshot: tracked + untracked-not-ignored CONTENT, via a throwaway index ──────────
class Snapshot(object):
    def __init__(self):
        idx_rel = git("rev-parse", "--git-path", "index").strip()
        idx = idx_rel if os.path.isabs(idx_rel) else os.path.join(REPO, idx_rel)
        # the throwaway index lives OUTSIDE the work tree, so `add -A` can never pick it up
        tmpdir = tempfile.mkdtemp(prefix="samen_ci_snap.")
        tmp = os.path.join(tmpdir, "index")
        if os.path.exists(idx):
            shutil.copy2(idx, tmp)  # keep its mtime: git's racy-clean check compares against it
        env = dict(os.environ, GIT_INDEX_FILE=tmp)
        p = subprocess.run(["git", "-C", REPO, "add", "-A", "--", "."], stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE, env=env)
        if p.returncode != 0:
            shutil.rmtree(tmpdir, ignore_errors=True)
            raise UsageError("snapshot: git add -A failed: %s" % p.stderr.decode(errors="replace").strip())
        self.tree = git("write-tree", env=env).strip()
        raw = git("ls-tree", "-r", "-z", "--full-tree", self.tree, env=env, binary=True)
        shutil.rmtree(tmpdir, ignore_errors=True)
        rel_home = os.path.relpath(HOME, REPO)
        home_prefix = None if rel_home.startswith("..") else rel_home + "/"
        self.files = []
        for ent in raw.split(b"\0"):
            if not ent:
                continue
            meta, path = ent.split(b"\t", 1)
            mode, _typ, sha = meta.split(b" ")
            path = path.decode(errors="surrogateescape")
            if home_prefix and path.startswith(home_prefix):
                continue  # the driver's own state never keys a step
            self.files.append((path, (mode + b" " + sha).decode()))
        self.files.sort()
        self._memo = {}

    def digest(self, rules):
        k = tuple(rules)
        if k not in self._memo:
            m = make_matcher([r for r in rules if r != "@base"])
            h = hashlib.sha256()
            n = 0
            for path, blob in self.files:
                if m(path):
                    h.update(path.encode(errors="surrogateescape") + b"\0" + blob.encode() + b"\n")
                    n += 1
            self._memo[k] = (h.hexdigest(), n)
        return self._memo[k]


# The ./ci.sh opt-in switches select steps (--also); they are never a step's business. Stripped from
# every step's environment so `SAMEN_MULTINODE=1 ./ci.sh` runs the SAME samen_core suite as
# `./ci.sh` (the multinode step sets the variable itself) and the cache keys below do not split.
WRAPPER_FLAGS = ("SAMEN_SABOTAGE", "SAMEN_MUTATION", "SAMEN_MULTINODE")
# C2: environment that changes what a step does is part of every cache key — a PASS earned under
# SAMEN_UPDATE_GOLDEN=1, SAMEN_EMPTY_ASH_DOMAINS=1, a stub SAMEN_MUTATION_RUNNER, another
# PGHOST/DATABASE_URL or MIX_ENV, GEN_PROBE_GUARD_DISABLE_TRAP=1 … never vouches for a run without
# it. SAMEN_CI_* are the driver's own seams (SAMEN_CI_TOOLCHAIN feeds the toolchain part).
ENV_KEYED = re.compile(r"^(SAMEN_|MIX_|ELIXIR_|ERL_|HEX_|REBAR|PG|DATABASE_URL$|DRILL_|DRIFTWOOD_|GEN_PROBE_|LOG_LEVEL$)")


# Set by scripts/gen_probe_guard.sh for ONE probe's `mix run`, never by a caller: inherited, it would arm the generator's
# dependency cache in every step that generates an app.
PROBE_SEAMS = ("SAMEN_GEN_DEPS_CACHE_HELPER", "SAMEN_TEST_DB_RECORD")


def step_base_env():
    return {k: v for k, v in os.environ.items()
            if k not in WRAPPER_FLAGS and k not in PROBE_SEAMS and k not in TEST_SEAMS}


def env_fingerprint():
    return "\n".join("%s=%s" % (k, v) for k, v in sorted(step_base_env().items())
                     if ENV_KEYED.match(k) and not k.startswith("SAMEN_CI_"))


def toolchain_fingerprint():
    fp = os.environ.get("SAMEN_CI_TOOLCHAIN")
    if fp is not None:
        return fp
    parts = []
    probes = [
        ["elixir", "-e", "IO.write(System.version())"],
        ["erl", "-noshell", "-eval",
         '{ok,V}=file:read_file(filename:join([code:root_dir(),"releases",erlang:system_info(otp_release),"OTP_VERSION"])), io:format("~s",[string:trim(V)]), halt().'],
        ["psql", "-V"],
        ["uname", "-sm"],
    ]
    for argv in probes:
        try:
            p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=60)
            parts.append(p.stdout.decode(errors="replace").strip() or "?")
        except (OSError, subprocess.TimeoutExpired):
            parts.append("missing:" + argv[0])
    return " | ".join(parts)


# ── context: base, diff, snapshot ───────────────────────────────────────────────────────────────
class Context(object):
    def __init__(self, base, need_base):
        self.base = base
        self.base_sha = git("rev-parse", "--verify", "-q", base + "^{commit}", check=False).strip()
        if not self.base_sha and need_base:
            raise UsageError("--base %s does not resolve in this clone (git fetch origin main, or pass --base <ref>)" % base)
        self.merge_base = ""
        if self.base_sha:
            self.merge_base = git("merge-base", "HEAD", self.base_sha, check=False).strip() or self.base_sha
        self.head = git("rev-parse", "HEAD", check=False).strip()
        self.snap = Snapshot()
        self.tree = self.snap.tree
        self.toolchain = toolchain_fingerprint()
        self.env_fp = env_fingerprint()
        self._changed = None
        self.deferred = {}  # step id -> {"count", "items"}: what the step's lister left to the after-merge run

    def changed(self):
        """Paths changed vs the merge-base: tracked diff (both sides of renames, deletions too) ∪
        untracked-not-ignored. The untracked half is load-bearing (`git diff` never lists new files)."""
        if self._changed is None:
            if not self.merge_base:
                raise UsageError("quick needs a base: --base %s does not resolve" % self.base)
            a = git("diff", "--name-only", "--no-renames", "-z", self.merge_base, binary=True)
            b = git("ls-files", "--others", "--exclude-standard", "-z", binary=True)
            paths = {p.decode(errors="surrogateescape") for p in (a + b).split(b"\0") if p}
            rel_home = os.path.relpath(HOME, REPO)
            self._changed = sorted(p for p in paths if rel_home.startswith("..") or not p.startswith(rel_home + "/"))
        return self._changed

    def env(self, mode, step):
        e = step_base_env()
        e.update({"REPO_ROOT": REPO, "CI_MODE": mode, "CI_STEP": step.id,
                  "CI_BASE": self.base, "CI_BASE_SHA": self.base_sha, "CI_MERGE_BASE": self.merge_base,
                  "CI_SHARD_ARGS": step.shard_args})
        return e

    def key(self, step, apps, snap=None):
        rules = expand_tokens(step.inputs + step.reads, apps)
        if not [r for r in rules if r != "@base"]:
            return None  # C2: a step with no declared inputs is NEVER cached
        if "@base" in rules and not self.base_sha:
            return None  # keyed on a base this clone does not have: never cached (nor its banner lost)
        snap = snap or self.snap
        dig, _n = snap.digest(rules)
        h = hashlib.sha256()
        h.update(json.dumps(step.definition(apps), sort_keys=True).encode())
        h.update(b"\0toolchain\0" + self.toolchain.encode())
        h.update(b"\0env\0" + self.env_fp.encode())
        h.update(b"\0files\0" + dig.encode())
        if "@base" in rules:
            h.update(("\0base\0%s\0%s" % (self.base_sha, self.merge_base)).encode())
        return h.hexdigest()


def affected(step, apps, changed):
    rules = expand_tokens(step.inputs, apps)
    m = make_matcher([r for r in rules if r != "@base"])
    return [p for p in changed if m(p)]


# ── planning ────────────────────────────────────────────────────────────────────────────────────
def run_capture(cmd, cwd, env):
    p = subprocess.run(["bash", "-c", "set -euo pipefail\n" + cmd], cwd=os.path.join(REPO, cwd), env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return p.returncode, p.stdout.decode(errors="replace")


def clone_step(step, sid):
    s = Step.__new__(Step)
    s.__dict__.update(step.__dict__)
    s.locks = set(step.locks)
    s.id = sid
    s.parent = step.id
    return s


PRIOR_MODEL = (10.0, 1.0, 1.0, float("inf"))  # (fixed overhead s, share of lane-seconds paid, margin, lane-second cap)


def cost_model(obs):
    """(P5) chunk wall-clock ~ margin * (overhead + share * sum of the items' lane-seconds), fitted to the last
    twelve (lane-seconds, wall-clock) observations of PASSED chunks (the fixed part is lane/worktree start-up, the
    share is how much the parallel lanes overlap: measured 60 s + 0.32 on this machine). A line through noisy points
    of one size extrapolates wildly (four chunks of 224-350 lane-seconds once fitted 120 s + 0.11 and planned a
    459 s chunk), so the fit is used ONLY when there are at least four observations spread over at least half of the
    largest one; otherwise the prior stands (10 s, share 1: every lane-second paid in full). Even a good fit may not
    plan a chunk more than 1.5x the largest lane-seconds seen to complete (the cap). The margin is the worst observed
    wall-clock over its own prediction (never under 1): no plan is shorter than a chunk has recently run (G10)."""
    pts = [(float(w), float(d)) for w, d in (obs or [])][-12:]
    if len(pts) < 4 or max(w for w, _ in pts) - min(w for w, _ in pts) < 0.5 * max(w for w, _ in pts):
        return PRIOR_MODEL
    mx = sum(w for w, _ in pts) / len(pts)
    my = sum(d for _, d in pts) / len(pts)
    var = sum((w - mx) ** 2 for w, _ in pts)
    b = min(1.0, max(0.1, sum((w - mx) * (d - my) for w, d in pts) / var))
    a = min(120.0, max(10.0, my - b * mx))
    margin = max(1.0, max(d / (a + b * w) for w, d in pts))
    return (a, b, margin, 1.5 * max(w for w, _ in pts))


def learn_costs(seen, step, text, dur):
    """(P5) Per-item wall-clock out of a PASSED sub-step's log (`shard_cost`: name, seconds), and one (lane-seconds,
    wall-clock) observation of the chunk for `cost_model`. Items blend old and new (a loaded machine must not pin a
    cost)."""
    got = dict((m.group(1), float(m.group(2))) for m in re.finditer(step.shard_cost, text, re.M))
    if not got:
        return
    table = dict(seen.get(step.parent + "#item_cost") or {})
    for name, secs in got.items():
        table[name] = round(secs if name not in table else 0.5 * table[name] + 0.5 * secs, 1)
    seen[step.parent + "#item_cost"] = table
    if len(got) == (step.expected or len(got)):  # every item of the chunk reported: the sum is the chunk's
        obs = list(seen.get(step.parent + "#chunk_obs") or [])
        obs.append([round(sum(got.values()), 1), round(dur, 1)])
        seen[step.parent + "#chunk_obs"] = obs[-12:]


def per_item_bucket(old, rate):
    """The learned per-item cost, as a power-of-two bucket with hysteresis. Chunk boundaries are
    part of every sub-step's cache key, so the rate must not wobble with machine noise: it moves UP
    as soon as one run is slower than the bucket, and DOWN only when a run is under a quarter of it."""
    old = float(old or 0)
    fit = 2.0 ** math.ceil(math.log(max(rate, 0.01), 2))
    if rate > old or (old and rate < old / 4):
        return fit
    return old


def balanced_chunks(nums, n, cost=None):
    """nums = sorted [(number, item)] -> at most n chunks of near-equal size, never splitting a number.
    With `cost` (item -> seconds) the chunks are CONTIGUOUS runs of near-equal planned cost instead: the smallest bound B such
    that a greedy fill needs at most n runs (a slice of 60 driver-guard patches at 66 s took 63 min on the nightly while a slice of
    60 others took 8: balanced by count, the worst slice is bounded only by the worst per-item cost)."""
    if cost is not None and nums:
        w = [float(cost(it)) for _k, it in nums]

        def fill(bound):
            runs, cur, tot = [], [], 0.0
            for (k, it), c in zip(nums, w):
                if cur and k != cur[-1][0] and tot + c > bound:
                    runs.append(cur)
                    cur, tot = [], 0.0
                cur.append((k, it))
                tot += c
            if cur:
                runs.append(cur)
            return runs
        lo, hi = max(w), sum(w)
        for _ in range(60):
            mid = (lo + hi) / 2.0
            if len(fill(mid)) <= n:
                hi = mid
            else:
                lo = mid
        chunks = fill(hi)
        if len(chunks) > n:
            raise UsageError("slice accounting: %d chunks for %d slices" % (len(chunks), n))
        return chunks
    per = max(1, int(math.ceil(len(nums) / float(n))))
    chunks, cur = [], []
    for k, it in nums:
        if cur and len(cur) >= per and k != cur[-1][0]:
            chunks.append(cur)
            cur = []
        cur.append((k, it))
    if cur:
        chunks.append(cur)
    if len(chunks) > n:
        raise UsageError("slice accounting: %d chunks for %d slices" % (len(chunks), n))
    return chunks


def cache_file(key):
    return os.path.join(HOME, "cache", key[:2], key + ".json")


def partition_file(step_id):
    return os.path.join(HOME, "partition", safe_name(step_id) + ".json")


def load_partition(step_id, sel):
    """The chunk partition last planned for exactly this selection of this step (None when the selection differs)."""
    p = read_json(partition_file(step_id))
    return p if isinstance(p, dict) and p.get("sel") == sel else None


def save_partition(step_id, sel, body):
    d = dict(body)
    d["sel"] = sel
    atomic_write_json(partition_file(step_id), d)


def slice_args(step, i, n):
    """The runner arguments of slice i/n of a `shard_slice_cost` step: the cost-balanced partition lives in ONE place (the
    runner, scripts/mutate.sh --slice) and is priced from the same table and flat rate `actions plan` sizes the job with."""
    return "--slice %d/%d --rates %s --flat-rate %g" % (i, n, shlex.quote(os.path.join(REPO, step.shard_rates)), step.shard_each)


def slice_plan(step, n, env):
    """[estimated seconds of every slice of n] as the runner itself partitions it (`SLICE PLAN` line of the listing)."""
    rc, text = run_capture("%s %s" % (step.shard_list, slice_args(step, 1, n)), step.cwd, env)
    m = re.search(r"^SLICE PLAN n=%d .*: ([0-9 ]+)$" % n, text, re.M)
    if rc != 0 or not m or len(m.group(1).split()) != n:
        raise UsageError("actions plan --selection: %s: the runner printed no SLICE PLAN for %d slices (exit %d):\n%s" % (step.id, n, rc, text[-1500:]))
    return [int(x) for x in m.group(1).split()]


def slice_whole(step, env):
    """(estimated seconds of the whole selection in one job, the smallest number of slices under actions_slice_max_s or 0) from ONE
    listing: the runner counts the slices itself, so the plan does not list every item again for each number it tries."""
    rc, text = run_capture("%s %s%s" % (step.shard_list, slice_args(step, 1, 1), " --slice-max %d" % step.slice_max if step.slice_max else ""), step.cwd, env)
    m = re.search(r"^SLICE PLAN n=1 .*: ([0-9]+)$", text, re.M)
    if rc != 0 or not m:
        raise UsageError("actions plan --selection: %s: the runner printed no SLICE PLAN for one job (exit %d):\n%s" % (step.id, rc, text[-1500:]))
    fits = re.search(r"^SLICE COUNT: ([0-9]+) slice", text, re.M)
    return int(m.group(1)), int(fits.group(1)) if fits else 0


def parse_deferred(step, text):
    """-> {"count", "items"} of what the lister left to the after-merge run; ValueError unless its own count is there once and
    the items it names add up to it. A check that is not run here is named, never inferred to be nothing."""
    totals = re.findall(step.defer_total, text, re.M)
    if len(totals) != 1 or not totals[0].isdigit():
        raise ValueError("%s: defer_total /%s/ matched %d time(s)" % (step.id, step.defer_total, len(totals)))
    rows = [(m.group(1), int(m.group(2)) if m.re.groups > 1 else 1) for m in re.finditer(step.defer_item, text, re.M)]
    if sum(n for _i, n in rows) != int(totals[0]):
        raise ValueError("%s: the lister left %s out, the items it names add up to %d" % (step.id, totals[0], sum(n for _i, n in rows)))
    return {"count": int(totals[0]), "items": [i for i, _n in rows]}


def expand_shards(step, ctx, mode, budget, apps, no_cache=False, slice_=None, done_keys=frozenset(), no_plan_write=False):
    """A long internal loop → budget-sized sub-steps. Unbudgeted (budget 0) a step with an
    unsharded_cmd runs it as ONE step, exactly the pre-ADR-053 command; so does a `shards_on_actions_only` step."""
    if (budget == 0 or step.actions_only) and step.unsharded_cmd and not slice_:
        s = clone_step(step, step.id)
        s.parent = None
        s.cmd = step.unsharded_cmd
        s.shard_check = None
        s.shard_list = None
        return [s]
    env = ctx.env(mode, step)
    # the LISTING is a pure function of the parent step's content key (inputs + base + definition):
    # reuse it while that key holds (sabotage --list / mutate --list cost 15-20 s each)
    pkey = ctx.key(step, apps)
    lpath = os.path.join(HOME, "cache", "listing", (pkey or "none") + ".json")
    hit = read_json(lpath) if (pkey and not no_cache) else None
    if hit and hit.get("cmd") == step.shard_list:
        rc, text = 0, hit["text"]
    else:
        rc, text = run_capture(step.shard_list, step.cwd, env)
        if rc == 0 and pkey:
            atomic_write_json(lpath, {"cmd": step.shard_list, "text": text})
    def listing_fail(why):
        s = clone_step(step, step.id)
        s.parent = None
        s.preset = ("FAIL", why)
        return [s]
    if rc != 0:
        return listing_fail("could not list the shard items (exit %d):\n%s" % (rc, text[-4000:]))
    # the lister's own count, exactly once — the selection is never inferred from what the item
    # regex happened to match (a drifted output format would otherwise read as "0 selected")
    totals = [m.group(1) for m in re.finditer(step.shard_total, text, re.M)]
    if len(totals) != 1 or not totals[0].isdigit():
        return listing_fail("shard listing unparseable: shard_total /%s/ matched %d time(s) %r — refusing to "
                            "guess the selection:\n%s" % (step.shard_total, len(totals), totals[:3], text[-2000:]))
    total = int(totals[0])
    if step.defer_total:
        try:
            ctx.deferred[step.id] = parse_deferred(step, text)
        except ValueError as e:
            return listing_fail("%s — refusing to run a selection whose left-out part is unknown:\n%s" % (e, text[-2000:]))
    # per-item cost = max(manifest shard_each_s, the per-item rate this machine last OBSERVED): a
    # chunk sized on an optimistic estimate could outgrow a whole tool call, and a sub-step that can
    # never finish inside one is a sub-step `resume` can never complete
    seen = read_json(os.path.join(HOME, "timings.json")) or {}
    learned = float(seen.get(step.id + "#per_item", 0))
    each = max(step.shard_each, learned)
    room = step.shard_target - step.shard_overhead if step.shard_target > step.shard_overhead else step.shard_target  # per-chunk time left for items once the fixed cost is paid
    # (P5) cost-weighted ranges: what each item LAST cost (lane-seconds, read from the sub-step logs through
    # `shard_cost`) and what a chunk of that many lane-seconds really took (cost_model).
    costs = seen.get(step.id + "#item_cost") or {} if step.shard_cost else {}
    ovh, share, margin, cap = cost_model(seen.get(step.id + "#chunk_obs")) if step.shard_cost else PRIOR_MODEL
    chunk_est = lambda lane_s: margin * (ovh + share * lane_s)
    if step.shard_kind == "ranges":
        items = [m.group(1) for m in re.finditer(step.shard_item, text, re.M)]
        if len(items) != total:
            return listing_fail("shard listing accounting: the lister says %d selected, shard_item /%s/ matched %d "
                                "— refusing to run a different selection than the one listed" % (total, step.shard_item, len(items)))
    else:
        items = [str(total)]
    sel = hashlib.sha256(json.dumps([step.id, step.shard_kind, items], sort_keys=True).encode()).hexdigest()
    persist = not slice_ and not no_plan_write
    stored = None if slice_ else load_partition(step.id, sel)
    done = lambda sub: bool(sub.key) and (sub.key in done_keys or (not no_cache and os.path.exists(cache_file(sub.key))))
    if step.shard_kind == "ranges":
        nums = []
        for it in items:
            m = re.match(r"^(\d+)-", it)
            if not m:
                s = clone_step(step, step.id)
                s.parent = None
                s.preset = ("FAIL", "shard item without a numeric prefix: %r" % it)
                return [s]
            nums.append((int(m.group(1)), it))
        nums.sort()
        weight = (lambda it: float(costs.get(it) or each)) if step.shard_cost else (lambda it: each)

        def plan_run(run):
            """Chunk one stretch of (number, item) pairs at the CURRENT rate; never split one number across chunks
            (duplicate numbers exist: 25-, 35-)."""
            out_chunks, cur, tot = [], [], 0.0
            per = max(1, int(step.shard_target // max(each, 0.001)))
            for n, it in run:
                if cur and n != cur[-1][0]:
                    full = (chunk_est(tot + weight(it)) > step.shard_target or tot + weight(it) > cap) if step.shard_cost else len(cur) >= per
                    if full:
                        out_chunks.append(cur)
                        cur, tot = [], 0.0
                cur.append((n, it))
                tot += weight(it)
            if cur:
                out_chunks.append(cur)
            return out_chunks

        by_item = {}
        if stored and stored.get("kind") == "ranges":
            # a resume never discards a finished chunk of the SAME selection: finished chunks stay exactly as
            # they were planned (same range, same items → same key), and only each unfinished stretch between
            # them is re-planned at the current rate
            by_item = dict((it, (n, it)) for n, it in nums)
            if not all(it in by_item for sc in stored["chunks"] for it in sc[1]):
                stored = None  # a damaged store is never trusted: plan afresh
        if slice_:
            item_cost = None
            if step.shard_item_kind:  # slices balanced by the per-kind rate (the rates source `actions plan` prices from)
                rates = load_rates(step.shard_rates)
                kind_of = dict((m.group(1), m.group(2)) for m in re.finditer(step.shard_item_kind, text, re.M))
                item_cost = lambda it: rates.get(kind_of.get(it), step.shard_each)
            chunks = balanced_chunks(nums, slice_[1], item_cost)
        elif stored and stored.get("kind") == "ranges":
            chunks, run = [], []
            for sc in stored["chunks"]:
                members = [by_item[it] for it in sc[1]]
                probe = clone_step(step, step.id + "#probe")
                probe.shard_args, probe.shard_items = sc[0], list(sc[1])
                probe.key = ctx.key(probe, apps)
                if done(probe):
                    chunks.extend(plan_run(run))
                    run = []
                    chunks.append(members)
                else:
                    run.extend(members)
            chunks.extend(plan_run(run))
        else:
            chunks = plan_run(nums)
        if sum(len(c) for c in chunks) != len(items):  # accounting: the shards ARE the selection
            raise UsageError("shard accounting: %s chunks hold %d of %d items" % (step.id, sum(len(c) for c in chunks), len(items)))
        specs = [("--range %d-%d" % (c[0][0], c[-1][0]), [it for _n, it in c]) for c in chunks]
        if persist:
            save_partition(step.id, sel, {"kind": "ranges", "chunks": [[a, list(its)] for a, its in specs]})
    else:
        count = total

        def size_of(m_, r_):
            return len([x for x in range(count) if x % m_ == r_ - 1])
        if slice_ and step.shard_slice_cost:
            classes = []  # priced by the runner (below)
        elif slice_:
            classes = [(slice_[1], i) for i in range(1, slice_[1] + 1)]
        elif stored and stored.get("kind") == "modulo" and stored.get("count") == count and stored.get("classes"):
            # keep every class that is finished OR still fits one tool call at the current rate; split only a class
            # that outgrew it, into k sub-classes (x % M == r-1  ==  the union of x % kM == r-1 + j*M): finished
            # classes keep their key, the classes still partition the selection exactly
            classes = []
            for m_, r_ in stored["classes"]:
                if size_of(m_, r_) == 0:
                    # a class that holds no mutant (a partition stored by a driver that split a small class into more
                    # sub-classes than it has members) is no step: `mutate.sh --shard r/m` refuses an empty selection,
                    # and the remaining classes still partition the selection exactly (the sum check below)
                    continue
                probe = clone_step(step, step.id + "#probe")
                probe.shard_args = "--shard %d/%d" % (r_, m_)
                probe.shard_items = ["%d mutants of %d" % (size_of(m_, r_), count)]
                probe.key = ctx.key(probe, apps)
                est = size_of(m_, r_) * each
                if done(probe) or est <= room:
                    classes.append((m_, r_))
                else:
                    # never more sub-classes than the class has members: its members are x = r-1 + t*m, t < size, and
                    # sub-class j takes t % k == j, so k <= size leaves every sub-class non-empty
                    k = min(int(math.ceil(est / room)), size_of(m_, r_))
                    classes.extend((m_ * k, r_ + j * m_) for j in range(k))
        else:
            n = min(count, max(1, int(math.ceil(count * each / room)))) if count else 0  # never a class past the last mutant
            classes = [(n, i) for i in range(1, n + 1)]
        specs = [("--shard %d/%d" % (r_, m_), ["%d mutants of %d" % (size_of(m_, r_), count)], size_of(m_, r_))
                 for m_, r_ in classes]
        if slice_ and step.shard_slice_cost:
            # the slice's mutants are the runner's own cost-balanced partition: ask it how many this slice holds (the same
            # listing `shard_total` reads), so the processed-count check and the empty-slice rule stay exact
            sargs = slice_args(step, slice_[0], slice_[1])
            rc2, t2 = run_capture("%s %s" % (step.shard_list, sargs), step.cwd, env)
            tot2 = [m.group(1) for m in re.finditer(step.shard_total, t2, re.M)]
            if rc2 != 0 or len(tot2) != 1 or not tot2[0].isdigit():
                return listing_fail("slice listing unparseable (exit %d) for %s:\n%s" % (rc2, sargs, t2[-2000:]))
            size = int(tot2[0])
            specs = [("", [], 0)] * slice_[1]
            specs[slice_[0] - 1] = (sargs, ["%d mutants of %d" % (size, count)], size)
        elif not slice_ and any(sp[2] == 0 for sp in specs):
            raise UsageError("shard accounting: %s planned a shard that holds no mutant" % step.id)
        if not (slice_ and step.shard_slice_cost) and sum(sp[2] for sp in specs) != count:
            raise UsageError("shard accounting: %s shards hold %d of %d mutants" % (step.id, sum(sp[2] for sp in specs), count))
        if persist:
            save_partition(step.id, sel, {"kind": "modulo", "count": count, "classes": [list(c) for c in classes]})
    if slice_:
        i, n = slice_
        if i <= len(specs) and (len(specs[i - 1]) < 3 or specs[i - 1][2] > 0):
            specs = [specs[i - 1]]
        else:  # fewer chunks than slices (a tiny selection): this slice is genuinely empty
            s = clone_step(step, "%s[%d/%d]" % (step.id, i, n))
            s.parent = step.id
            s.expected, s.processed, s.selected_total = 0, 0, total
            s.preset = ("PASS", "empty slice %d/%d — the selection of %d has fewer chunks than slices" % (i, n, total))
            return [s]
    if not specs:
        s = clone_step(step, step.id)
        s.parent = None
        s.preset = ("PASS", "nothing selected — 0 items for %s" % step.id)
        return [s]
    subs = []
    selected_total = total
    total = len(specs)
    for i, sp in enumerate(specs, 1):
        args, its = sp[0], sp[1]
        sid = "%s[%d/%d]" % (step.id, slice_[0], slice_[1]) if slice_ else "%s[%d/%d]" % (step.id, i, total)
        s = clone_step(step, sid)
        s.selected_total = selected_total
        s.shard_args = args
        s.shard_items = its
        s.expected = sp[2] if len(sp) > 2 else len(its)
        s.est = (s.expected * each) + 10
        if step.shard_cost and step.shard_kind == "ranges":
            s.cost_sum = sum(float(costs.get(it) or each) for it in its)
            s.est = chunk_est(s.cost_sum)
        s.group = step.id  # the parent's markers print once every shard passed
        subs.append(s)
    return subs


def build_plan(man, mode, ctx, opts, quiet=False):
    """-> (plan, notes) where notes = list of (step, reason) not planned but worth a SKIP line."""
    also = set(opts.get("also") or [])
    only = set(opts.get("only") or [])
    for x in also | only:
        if not man.by_id(x) and x not in {s.group for s in man.steps} and not opts.get("exact"):
            raise UsageError("no step or group named %r (scripts/ci list)" % x)
    cand = [s for s in man.steps if mode in s.modes or s.id in also or s.group in also]
    if only and opts.get("exact"):
        # --only-steps: step IDS only. A step whose id equals a group name (samen_core) must not drag in
        # the rest of that group — the Actions jobs name their steps, and `actions verify` would catch the
        # extra step only after it ran twice.
        unknown = sorted(x for x in only if not man.by_id(x))
        if unknown:
            raise UsageError("--only-steps: no step named %s" % ", ".join(unknown))
        cand = [s for s in cand if s.id in only]
        if not cand:
            raise UsageError("--only-steps %s selects nothing in mode %s" % (",".join(sorted(only)), mode))
    elif only:
        cand = [s for s in cand if s.id in only or s.group in only]
        if not cand:
            raise UsageError("--only %s selects nothing in mode %s" % (",".join(sorted(only)), mode))
    ids = {s.id for s in cand}
    cand = [s for s in cand if not any(x in ids for x in s.superseded_by)]
    skipped = []
    if mode == "quick":
        changed = ctx.changed()
        keep = []
        for s in cand:
            hit = affected(s, man.apps, changed)
            if s.always or hit:
                keep.append(s)
            else:
                skipped.append((s, "not affected"))
        cand = keep
    for s in man.steps:  # opt-in tiers are a pr-mode notion (./ci.sh's SAMEN_* flags)
        if mode == "pr" and s not in cand and s.skip_marker and s.id not in ids and not only:
            skipped.append((s, "opt-in: not in %s" % mode))
    plan = []
    budget = opts.get("budget", 540)
    for s in cand:
        if s.shard_list:
            plan.extend(expand_shards(s, ctx, mode, budget, man.apps, no_cache=bool(opts.get("no_cache")),
                                      slice_=opts.get("slice"), done_keys=opts.get("_done_keys") or frozenset(),
                                      no_plan_write=bool(opts.get("plan"))))
        else:
            plan.append(s)
    seen = read_json(os.path.join(HOME, "timings.json")) or {}
    for s in plan:
        s.key = ctx.key(s, man.apps)
        # the budget plans with max(manifest est, last observed wall-clock): a step that ran long
        # once is never again scheduled into a slot it cannot finish in
        # ... but NEVER for a shard sub-step: its id (`sabotage_changed[1/1]`) names a SLOT, not a
        # workload — the same id was a 36-patch chunk on one run (535.9 s) and a 1-patch chunk on the
        # next (7 s), and the stale wall-clock overestimated the 1-patch run 75x (it then cost a whole
        # `resume` call). A shard's estimate is expected * the learned per-item bucket, set in
        # expand_shards, so it still never outgrows a tool call (G10) and still tracks this machine.
        if not s.parent:
            s.est = max(s.est, float(seen.get(s.id, 0)))
    return plan, skipped


# ── failure digests ─────────────────────────────────────────────────────────────────────────────
EXU_HDR = re.compile(r"^\s+\d+\) (test|property|doctest) .*")
EXU_LOC = re.compile(r"^\s+((?:[\w.@+-]+/)*[\w.@+-]+\.exs?):(\d+)\s*$")
SPECIAL = re.compile(r"(DIALYZER: FAILED|^\s+(lib|test)/\S+:\d+|SABOTAGE HARNESS: (FAILED|PROCESSED)|NOT EXERCISED"
                     r"|named test did not flip|MUTATION GATE: FAILED|SURVIVED \(UNEXEMPT\)|SELF-TEST FAILED"
                     r"|APPLY CHECK: FAILED|DOES NOT APPLY|DOUBLE SWEEP: FAILED|TOOLCHAIN CHECK: FAILED"
                     r"|\*\* \(\w+Error\)|FAILED:|== Compilation error|error: )")


def parse_exunit(text):
    lines = text.splitlines()
    res, i = [], 0
    while i < len(lines):
        if EXU_HDR.match(lines[i]):
            name, loc, detail, j = lines[i].strip(), None, [], i + 1
            while j < len(lines) and j < i + 14:
                l = lines[j]
                if EXU_HDR.match(l) or l.strip().startswith("stacktrace:"):
                    break
                lm = EXU_LOC.match(l)
                if lm and loc is None:
                    loc = "%s:%s" % (lm.group(1), lm.group(2))
                elif l.strip() and loc is not None and len(detail) < 4:
                    detail.append(l.strip())
                j += 1
            res.append({"test": name, "loc": loc, "detail": detail})
            i = j
            continue
        i += 1
    return res


LOG_SEP = "# " + "-" * 70


def make_digest(text):
    text = ANSI.sub("", text)
    if LOG_SEP in text:  # drop the driver's own log header (the cmd echo)
        text = text.split(LOG_SEP + "\n", 1)[-1]
    exu = parse_exunit(text)
    # the sabotage harness names all its failed patches in one line: first, where no cap below can cut it off
    lines = list(dict.fromkeys(l.rstrip() for l in text.splitlines() if l.startswith("SABOTAGE HARNESS: FAILED PATCHES")))
    for f in exu[:10]:
        lines.append(f["test"] + ("  @ " + f["loc"] if f["loc"] else ""))
        lines.extend("    " + d for d in f["detail"])
    if len(exu) > 10:
        lines.append("… and %d more failing test(s)" % (len(exu) - 10))
    seen = set(lines)
    for l in text.splitlines():
        if SPECIAL.search(l) and not EXU_HDR.match(l) and l.strip() not in seen:
            seen.add(l.strip())
            lines.append(l.rstrip())
            if len(seen) >= 30:
                break
    if not lines:
        lines = text.splitlines()[-40:]
    return lines


# ── the run ─────────────────────────────────────────────────────────────────────────────────────
class Run(object):
    def __init__(self, man, mode, opts, ctx, state, resumed):
        self.man, self.mode, self.opts, self.ctx = man, mode, opts, ctx
        self.state = state
        self.resumed = resumed
        self.markers = bool(opts.get("markers"))
        self.status = {}     # id -> status
        self.results = {}    # id -> dict
        self.groups_done = set()
        self.interrupted = False
        self.stuck = {}  # groups that outlived SIGKILL + KILL_WAIT_S: still recorded so the next invocation refuses to overlap
        self.reruns = {}  # flaky-rerun processes by "<step>#rerun": recorded in state.json like a running step
        self.running = {}    # id -> dict(proc, step, start, log)

    # ── printing ──
    def say_markers(self, step):
        if not self.markers:
            return
        if step.markers and not step.parent:
            if step.marker_if:
                log = self.results.get(step.id, {}).get("log")
                text = ""
                if log and os.path.exists(os.path.join(REPO, log)):
                    with open(os.path.join(REPO, log), errors="replace") as f:
                        text = f.read()
                elif self.status.get(step.id) == "CACHED":
                    text = None  # a cached PASS earned its marker when it ran
                if text is not None and not re.search(step.marker_if, text, re.M):
                    return
            for m in step.markers:
                out(m)

    def check_groups(self):
        for g in sorted({s.group for s in self.plan if s.group}):
            if g in self.groups_done:
                continue
            members = [s for s in self.plan if s.group == g]
            if members and all(self.status.get(s.id) in DONE for s in members):
                self.groups_done.add(g)
                if not self.markers:
                    continue
                gm = list(self.man.groups.get(g, {}).get("markers", []))
                parent = self.man.by_id(g)
                if parent and members[0].parent:  # sharded step: its markers are the group's
                    gm += parent.markers
                for m in gm:
                    out(m)

    def echo(self, step, text):
        if not step.echo_log:
            return
        for l in text.splitlines():
            if re.search(step.echo_log, l):
                out(l if self.markers else "  | " + l)

    # ── state ──
    def save_state(self):
        self.state["steps"] = self.state.get("steps", {})
        self.state["running"] = dict({sid: r["proc"].pid for sid, r in self.running.items()},
                                     **{rid: p.pid for rid, p in self.reruns.items()}, **self.stuck)
        atomic_write_json(os.path.join(HOME, "state.json"), self.state)

    def record(self, step, status, duration, log=None, digest=None, note=None, key=None):
        self.status[step.id] = status
        r = {"id": step.id, "status": status, "duration_s": round(duration, 2), "log": log,
             "digest": digest or [], "note": note, "key": key if key is not None else step.key,
             "at": time.strftime("%Y-%m-%dT%H:%M:%S")}
        for k in ("expected", "processed", "selected_total"):
            if getattr(step, k, None) is not None:
                r[k] = getattr(step, k)
        self.results[step.id] = r
        self.state.setdefault("steps", {})[step.id] = r
        self.save_state()

    # ── cache ──
    def cache_path(self, key):
        return cache_file(key)

    def cache_hit(self, step):
        if self.opts.get("no_cache") or not step.key:
            return None
        return read_json(self.cache_path(step.key))

    def cache_put(self, step, duration):
        if not step.key:
            return
        atomic_write_json(self.cache_path(step.key), {"id": step.id, "key": step.key, "duration_s": round(duration, 2),
                                                      "at": time.strftime("%Y-%m-%dT%H:%M:%S"),
                                                      "tree": self.ctx.tree})

    def cache_evict(self, step):
        if not step.key:
            return
        try:
            os.remove(self.cache_path(step.key))
        except OSError:
            pass

    # ── launch / finish ──
    def launch(self, step):
        logrel = os.path.join(os.path.relpath(HOME, REPO), "logs", safe_name(step.id) + ".log")
        logabs = os.path.join(REPO, logrel)
        os.makedirs(os.path.dirname(logabs), exist_ok=True)
        f = open(logabs, "w")
        f.write("# scripts/ci %s · step %s · cwd %s · %s\n# cmd:\n%s\n%s\n" % (
            self.mode, step.id, step.cwd, time.strftime("%Y-%m-%dT%H:%M:%S"),
            "\n".join("#   " + l for l in step.cmd.splitlines()), LOG_SEP))
        f.flush()
        def register(proc):
            self.running[step.id] = {"proc": proc, "step": step, "start": time.time(), "log": logrel, "fh": f}
            self.status[step.id] = "RUNNING"
        self.spawn_gated(step.cmd, os.path.join(REPO, step.cwd), self.ctx.env(self.mode, step), f, "step", register)

    def spawn_gated(self, cmd, cwd, env, fh, kind, register):
        """Start `cmd` in its own session, HELD until the driver has persisted that it runs. A step lives in its own
        session, so a SIGKILLed driver cannot stop it — and the next invocation can only refuse to overlap with it (or
        resume) from what state.json says is running. That record needs the pid, which exists only after Popen: so the
        process is HELD on a pipe until the record is on disk. A driver killed before releasing it closes the pipe; the
        process reads EOF and exits without running a line of its command (once a step could print `start` before
        state.json existed, and a fresh run then overlapped the orphan). The same gate serves a step's launch and the
        flaky rerun (`kind`): `register(proc)` files the process where save_state reads it from."""
        gate_r, gate_w = os.pipe()
        try:
            try:
                proc = subprocess.Popen(
                    ["bash", "-c", "IFS= read -r _go <&%d || exit 1; exec %d<&-\nset -euo pipefail\n%s" % (gate_r, gate_r, cmd)],
                    cwd=cwd, env=env, stdout=fh, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                    start_new_session=True, pass_fds=(gate_r,))
            finally:
                os.close(gate_r)
            register(proc)
            self.save_state()
            if hold_launch_for_test(proc.pid, kind, lambda: self.interrupted):
                try:
                    os.write(gate_w, b"\n")  # the record is durable: let it run
                except BrokenPipeError:
                    pass  # it died before it was released: poll() collects its real exit code (a FAIL of this step only)
        finally:
            os.close(gate_w)  # un-released (interrupt, expired hold, crash): the process reads EOF and never runs
        return proc

    def flaky_rerun(self, step, text, logabs):
        fails = parse_exunit(ANSI.sub("", text))
        locs = []
        for fl in fails:
            if fl["loc"] and fl["loc"] not in locs:
                locs.append(fl["loc"])
        if not step.exunit_dir or not locs or len(locs) > 25 or len(locs) < len(fails):
            return None
        cmd = "mix test " + " ".join(shlex.quote(l) for l in locs)
        rid = step.id + "#rerun"
        with open(logabs + ".rerun", "w") as f:
            f.write("# FLAKE CHECK — the failing tests, once, in isolation: (cd %s && %s)\n" % (step.exunit_dir, cmd))
            f.flush()
            # Recorded like a step (state.json "running"): a driver killed during the rerun must not leave a live,
            # unrecorded `mix test` for the next invocation to overlap on the same test database.
            def register(proc):
                self.reruns[rid] = proc
            p = None
            try:
                # inside the try: an exception after `register` (save_state in spawn_gated) must not leave the record behind
                p = self.spawn_gated(cmd, os.path.join(REPO, step.exunit_dir), self.ctx.env(self.mode, step), f, "rerun", register)
                while p.poll() is None:
                    if self.interrupted:
                        self.stop_group(p)
                        return None
                    time.sleep(0.2)
            finally:
                self.reruns.pop(rid, None)
                self.save_state()
        return p.returncode == 0

    def kill_group_and_wait(self, name, pg, proc=None):
        """SIGKILL group `pg` and wait on the STATE: the group no longer exists. Returns True when it is gone. When it is
        still there after KILL_WAIT_S the driver says so on stderr, names the group, and KEEPS a record of it (self.stuck ->
        state.json running) so the next invocation refuses to overlap with it; it never pretends the group is gone."""
        try:
            os.killpg(pg, signal.SIGKILL)
        except OSError:
            pass
        linger = seam_float("SAMEN_CI_TEST_KILL_LINGER_S", 0.0)  # test-only: report the group alive this long after SIGKILL
        killed = time.time()
        wait = seam_float("SAMEN_CI_TEST_KILL_WAIT_S", KILL_WAIT_S)
        deadline = killed + wait

        def alive():
            return group_alive(pg) or time.time() < killed + linger
        while alive() and time.time() < deadline:
            time.sleep(0.05)
        # The leader is reaped here, on the same bound (poll() reaps it): a leader that never dies must not block the
        # driver forever in a plain wait(). It takes the same loud, record-kept path as a stuck group.
        def leader_alive():
            return proc is not None and (proc.poll() is None or time.time() < killed + linger)
        while leader_alive() and time.time() < deadline:
            time.sleep(0.05)
        leader_stuck = leader_alive()
        if not alive() and not leader_stuck:
            self.stuck.pop(name, None)
            return True
        self.stuck[name] = pg
        self.save_state()
        if alive():
            sys.stderr.write("ci: process group %d (%s) is STILL ALIVE %gs after SIGKILL — it is recorded as running in "
                             "state.json; the next scripts/ci refuses to overlap with it until it is gone\n" % (pg, name, wait))
        if leader_stuck:
            sys.stderr.write("ci: leader of process group %d (%s) did not exit within %gs after SIGKILL — the group is "
                             "recorded as running in state.json; the next scripts/ci refuses to overlap with it until "
                             "it is gone\n" % (pg, name, wait))
        sys.stderr.flush()
        return False

    def stop_group(self, proc):
        """SIGTERM then (after the 20 s grace) SIGKILL a process group this driver started, reap it, and wait until the
        whole group is gone. The deadline covers the WHOLE group: a member that handles SIGTERM can outlive the leader, and
        the record is dropped once this returns."""
        pg = proc.pid
        name = next((rid for rid, p in self.reruns.items() if p is proc), "rerun")
        try:
            os.killpg(pg, signal.SIGTERM)
        except OSError:
            pass
        grace = seam_float("SAMEN_CI_TEST_TERM_GRACE_S", TERM_GRACE_S)
        deadline = time.time() + grace
        try:
            proc.wait(timeout=grace)
        except subprocess.TimeoutExpired:
            pass
        while group_alive(pg) and time.time() < deadline:
            time.sleep(0.1)
        if proc.poll() is None or group_alive(pg):
            self.kill_group_and_wait(name, pg, proc)

    def finish(self, sid, rc):
        r = self.running.pop(sid)
        r["fh"].close()
        step, dur = r["step"], time.time() - r["start"]
        logabs = os.path.join(REPO, r["log"])
        with open(logabs, errors="replace") as f:
            text = f.read()
        self.echo(step, text)
        note = None
        if r.get("signalled") and rc == 0:
            # C1: the driver signalled this step's process group. An exit 0 after that is a TRAP
            # that swallowed the signal (bash continues after a TERM trap returns), not a step
            # that ran to completion — it can never be PASS, never be cached, never be "earlier
            # in this run" on resume.
            rc = 143
        if rc == 0 and step.shard_check and step.expected is not None:
            m = None
            for m in re.finditer(step.shard_check, text, re.M):
                pass
            got = int(m.group(1)) if m else None
            step.processed = got
            if got != step.expected:
                rc = 97
                note = "shard accounting: processed %s, expected %d — a sub-step that does not cover its chunk can never pass" % (got, step.expected)
        if not self.interrupted:
            tp = os.path.join(HOME, "timings.json")
            seen = read_json(tp) or {}
            seen[step.id] = round(dur, 1)
            if rc == 0 and step.parent and step.expected:
                seen[step.parent + "#per_item"] = per_item_bucket(seen.get(step.parent + "#per_item", 0),
                                                                  max(dur - step.shard_overhead, 0.0) / step.expected)
            if rc == 0 and step.parent and step.shard_cost:
                learn_costs(seen, step, text, dur)
            atomic_write_json(tp, seen)
        if rc == 0:
            # C2: cache only if the step's inputs did not change while it ran
            post = self.ctx.key(step, self.man.apps, snap=Snapshot()) if step.key else None
            self.record(step, "PASS", dur, log=r["log"])
            out("PASS %s %s" % (step.id, fmt_s(dur)))
            if step.key and post == step.key:
                self.cache_put(step, dur)
            elif step.key:
                out("  (not cached: its inputs changed while it ran)")
            self.say_markers(step)
            self.check_groups()
            return
        status = "FAIL"
        if rc != 97 and not self.interrupted and not r.get("signalled"):
            flaky = self.flaky_rerun(step, text, logabs)
            if flaky:
                status = "FLAKY"
                note = "FLAKY (passed on rerun) — a flaky test still FAILS the run; rerun log: %s.rerun" % r["log"]
            elif flaky is False:
                note = "failed again on an isolated rerun (not a flake); rerun log: %s.rerun" % r["log"]
        if status in ("FAIL", "FLAKY") and not (self.interrupted or r.get("signalled")):
            # C3/C5: this exact content just went red — an older PASS under the same key no longer
            # vouches for it (a flaky red must not turn into "CACHED" on the very next run)
            self.cache_evict(step)
        if self.interrupted or r.get("signalled"):
            status = "INTERRUPTED"
        digest = ([note] if note and status != "INTERRUPTED" else []) + make_digest(text)
        self.record(step, status, dur, log=r["log"], digest=digest, note=note)
        if status == "INTERRUPTED":
            out("INTERRUPTED %s %s" % (step.id, fmt_s(dur)))
            return
        label = "FLAKY %s %s (passed on rerun)" % (step.id, fmt_s(dur)) if status == "FLAKY" else "FAIL %s %s" % (step.id, fmt_s(dur))
        out(label)
        for l in digest[:60]:
            out("  " + l)
        out("  log: %s" % r["log"])
        if self.markers:
            out("==> %s: FAILED (exit %d)" % (step.id, rc))

    # ── the scheduler ──
    def execute(self, t0):
        """t0 = when this invocation STARTED (planning time counts against the budget too)."""
        opts, plan = self.opts, self.plan
        budget = float(opts.get("budget", 540))
        jobs = max(1, int(opts.get("jobs") or 1))
        keep_going = bool(opts.get("keep_going"))
        prior = self.state.get("steps", {}) if self.resumed else {}
        # a finished chunk is the same work under any slot id: after a re-plan `[3/13]` may be `[3/15]`
        prior_by_key = dict((r.get("key"), r) for r in prior.values() if r.get("status") == "PASS" and r.get("key"))
        pending = []
        for s in plan:
            pr = prior.get(s.id)
            if not (pr and pr.get("status") == "PASS" and s.key and pr.get("key") == s.key):
                pr = prior_by_key.get(s.key) if s.key else pr
                if pr:
                    pr = dict(pr, id=s.id)
            if s.preset:
                st, note = s.preset
                self.record(s, st, 0.0, note=note, digest=[note] if st != "PASS" else [])
                out(("PASS %s 0.0s (%s)" % (s.id, note)) if st == "PASS" else "FAIL %s 0.0s\n  %s" % (s.id, note))
                if st == "PASS":
                    self.say_markers(s)
                continue
            if pr and pr.get("status") == "PASS" and s.key and pr.get("key") == s.key:
                self.status[s.id] = "PASS"
                self.results[s.id] = pr
                # file it under its CURRENT slot id too, or `scripts/ci status` reads the new plan's slot as NOT_RUN
                self.state.setdefault("steps", {})[s.id] = pr
                out("PASS %s %s (earlier in this run)" % (s.id, fmt_s(pr.get("duration_s", 0))))
                self.say_markers(s)
                continue
            hit = self.cache_hit(s)
            if hit:
                self.record(s, "CACHED", 0.0, note="cached PASS from %s (%s)" % (hit.get("at"), fmt_s(hit.get("duration_s", 0))))
                out("CACHED %s" % s.id)
                self.say_markers(s)
                continue
            pending.append(s)
        self.check_groups()
        launched = 0
        stop_reason = None
        failed = any(self.status.get(s.id) in ("FAIL", "FLAKY") for s in plan)
        while True:
            if not self.interrupted and not (failed and not keep_going):
                for s in list(pending):
                    serial_running = any(r["step"].serial for r in self.running.values())
                    if serial_running:
                        break
                    if s.serial and self.running:
                        break  # barrier: a serial step waits for everything before it
                    if not s.serial and len(self.running) >= jobs:
                        break
                    busy = set()
                    for r in self.running.values():
                        busy |= r["step"].locks
                    if s.locks & busy:
                        continue
                    elapsed = time.time() - t0
                    if budget > 0 and launched > 0 and elapsed + s.est > budget:
                        stop_reason = "next step %s (est %s) would overrun the budget: %s of %s used" % (
                            s.id, fmt_s(s.est), fmt_s(elapsed), fmt_s(budget))
                        break
                    if budget > 0 and launched == 0 and self.running == {} and s.est > budget:
                        out("  (%s est %s exceeds the whole budget — running it anyway: the first step of an invocation always runs)" % (s.id, fmt_s(s.est)))
                    pending.remove(s)
                    self.launch(s)
                    if s.key:
                        launched += 1  # a never-cached step runs on every resume, so it is not the step that always runs
                    if s.serial:
                        break
            if not self.running:
                break
            time.sleep(0.2)
            for sid in list(self.running):
                rc = self.running[sid]["proc"].poll()
                if rc is not None:
                    self.finish(sid, rc)  # C6: every exit code collected, one by one
                    if self.status.get(sid) in ("FAIL", "FLAKY"):
                        failed = True
            if self.interrupted:
                self.terminate_all()
        return t0, pending, stop_reason

    def terminate_all(self):
        pgs = {}
        for sid, r in self.running.items():
            r["signalled"] = True
            pgs[sid] = r["proc"].pid
            try:
                os.killpg(r["proc"].pid, signal.SIGTERM)  # SIGTERM first: gen-probe/sabotage traps restore
            except OSError:
                pass
        deadline = time.time() + seam_float("SAMEN_CI_TEST_TERM_GRACE_S", TERM_GRACE_S)
        # the deadline covers every member of every group, not just each leader: a member that handles SIGTERM outlives it
        while time.time() < deadline:
            for sid in list(self.running):
                rc = self.running[sid]["proc"].poll()
                if rc is not None:
                    self.finish(sid, rc)
            if not self.running and not any(group_alive(pg) for pg in pgs.values()):
                break
            time.sleep(0.2)
        for sid in list(self.running):
            pg = self.running[sid]["proc"].pid
            self.kill_group_and_wait(sid, pg, self.running[sid]["proc"])
            self.finish(sid, -9)
        for sid, pg in pgs.items():
            if group_alive(pg) and sid not in self.stuck:  # a member that outlived its leader (the leader exited in time)
                self.kill_group_and_wait(sid, pg)


def final_line(mode, opts, plan, status, elapsed, first_fail):
    m = len(plan)
    n = sum(1 for s in plan if status.get(s.id) in DONE)
    tag = mode + (" --only " + ",".join(opts["only"]) if opts.get("only") else "")
    if first_fail:
        line, verdict = "CI(%s): FAIL step=%s (%d/%d) — see %s/last.json" % (
            tag, first_fail, n, m, os.path.relpath(HOME, REPO)), "FAIL"
    elif n < m:
        line, verdict = "CI(%s): INCOMPLETE %d/%d — continue: scripts/ci resume" % (tag, n, m), "INCOMPLETE"
    else:
        # C1: PASS only when every planned step is PASS/CACHED — re-asserted, not inferred
        assert all(status.get(s.id) in DONE for s in plan)
        line, verdict = "CI(%s): PASS %d/%d in %s" % (tag, n, m, fmt_s(elapsed)), "PASS"
        if mode in ("pr", "full") and not opts.get("only"):
            line += " — PR-READY"
    if mode in ("quick", "fast", "merged") or (opts.get("only") and verdict == "PASS"):
        line += " — " + NOT_PR_READY  # C4
    return line, verdict, n, m


def cmd_run(mode, opts, resume=False):
    t_start = time.time()
    os.makedirs(HOME, exist_ok=True)
    lockf = open(os.path.join(HOME, "lock"), "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        raise UsageError("another scripts/ci is running against %s" % HOME)
    old = read_json(os.path.join(HOME, "state.json")) or {}
    for sid, pid in (old.get("running") or {}).items():
        try:
            os.killpg(pid, 0)
            raise UsageError("step %s from an earlier invocation is still running (process group %d) — wait for it or kill it" % (sid, pid))
        except ProcessLookupError:
            pass
        except PermissionError:
            raise UsageError("step %s from an earlier invocation may still be running (pgid %d)" % (sid, pid))
    # From here this invocation OWNS _ci/last.json: whatever an earlier run concluded stops being
    # readable as this run's verdict before anything else happens. A crash anywhere below leaves
    # RUNNING (or ERROR), never an earlier PASS for a tree it did not run.
    # (--plan runs nothing and reports nothing: it leaves last.json alone.)
    last_path = os.path.join(HOME, "last.json")
    if not opts.get("plan"):
        atomic_write_json(last_path, {"mode": mode, "verdict": "RUNNING", "resume": bool(resume),
                                      "pid": os.getpid(), "started": time.strftime("%Y-%m-%dT%H:%M:%S")})
    holder = {}
    try:
        return _cmd_run_locked(mode, opts, resume, t_start, old, holder)
    except BaseException as e:
        run = holder.get("run")
        if run is not None and run.running:
            run.interrupted = True
            run.terminate_all()  # never orphan a step (start_new_session: nothing else would stop it)
        if opts.get("plan"):
            raise
        atomic_write_json(last_path, {"mode": mode, "verdict": "ERROR", "error": "%s: %s" % (type(e).__name__, e),
                                      "final_line": "CI(%s): ERROR — the driver stopped before a verdict: %s" % (mode, e)})
        if not isinstance(e, UsageError):
            out("CI(%s): ERROR — the driver crashed (%s: %s); verdict ERROR in %s/last.json" % (
                mode, type(e).__name__, e, os.path.relpath(HOME, REPO)))
        raise


def _cmd_run_locked(mode, opts, resume, t_start, old, holder):
    man = Manifest(MANIFEST)
    ctx = Context(opts["base"], need_base=(mode == "quick" or bool(opts.get("require_base"))))
    if resume:
        state = old
        if old.get("tree") and old.get("tree") != ctx.tree:
            out("CI(%s): the tree changed since the last invocation (%s → %s) — re-evaluating every cache key" % (
                mode, old.get("tree", "")[:10], ctx.tree[:10]))
        state["tree"] = ctx.tree
        state["invocations"] = state.get("invocations", 0) + 1
    else:
        state = {"version": 1, "mode": mode,
                 "options": {k: opts[k] for k in opts if k not in ("markers", "_given", "apps", "plan", "_jobs_auto")},
                 "base": opts["base"], "base_sha": ctx.base_sha, "merge_base": ctx.merge_base,
                 "head": ctx.head, "tree": ctx.tree, "started": time.strftime("%Y-%m-%dT%H:%M:%S"),
                 "invocations": 1, "cumulative_s": 0.0, "steps": {}}
    run = Run(man, mode, opts, ctx, state, resume)
    holder["run"] = run
    # (P5) the chunks this run already finished: a re-plan after a rising per-item rate keeps them as they were
    opts["_done_keys"] = frozenset(r.get("key") for r in (state.get("steps") or {}).values()
                                   if r.get("status") == "PASS" and r.get("key")) if resume else frozenset()
    plan, skipped = build_plan(man, mode, ctx, opts)
    run.plan = plan
    state["plan"] = [s.id for s in plan]

    def on_signal(signum, _frame):
        run.interrupted = True
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, on_signal)

    budget = float(opts.get("budget", 540))
    hdr = "CI(%s): %d step(s) planned · base %s@%s · tree %s · budget %s · -j %d%s" % (
        mode, len(plan), opts["base"], (ctx.merge_base or "missing")[:10], ctx.tree[:10],
        ("%ds" % budget) if budget > 0 else "none", int(opts.get("jobs") or 1),
        " · resume #%d" % state["invocations"] if resume else "")
    out(hdr)
    if opts.get("_jobs_auto") and not resume:
        out("CI(%s): -j 2 chosen because SAMEN_TEST_DB_SUFFIX=%s marks this as one of several parallel checkouts sharing "
            "one Postgres (100 connections); pass -j N to override" % (mode, opts["_jobs_auto"]))
    if mode == "quick":
        ch = ctx.changed()
        out("CI(quick): %d changed path(s) vs merge-base %s (tracked diff + untracked)%s" % (
            len(ch), ctx.merge_base[:10], (": " + ", ".join(ch[:8]) + (" …" if len(ch) > 8 else "")) if ch else ""))
    for s, why in skipped:
        out("SKIP %s (%s)" % (s.id, why))
        if run.markers and s.skip_marker and why.startswith("opt-in"):
            out(s.skip_marker)
    for sid, d in sorted(ctx.deferred.items()):
        if d["count"]:
            out("DEFERRED %s: %d run after the merge — not run here, not passed: %s" % (sid, d["count"], ", ".join(d["items"])))
    if opts.get("plan"):
        prior = state.get("steps", {}) if resume else {}
        for s in plan:
            pr = prior.get(s.id) or {}
            how = ("preset " + s.preset[0]) if s.preset else (
                "done earlier" if pr.get("status") == "PASS" and s.key and pr.get("key") == s.key else
                "CACHED" if run.cache_hit(s) else "would run")
            out("PLAN %s est %s — %s%s" % (s.id, fmt_s(s.est), how, " (serial)" if s.serial else ""))
        out("CI(%s): plan only — %d step(s), nothing run" % (mode, len(plan)))
        return 0
    t0, pending, stop_reason = run.execute(t_start)
    elapsed = time.time() - t0
    state["cumulative_s"] = round(state.get("cumulative_s", 0.0) + elapsed, 1)
    first_fail = next((s.id for s in plan if run.status.get(s.id) in ("FAIL", "FLAKY")), None)
    line, verdict, n, m = final_line(mode, opts, plan, run.status, elapsed, first_fail)
    if line.endswith(" — PR-READY"):
        # PR-READY is a claim RELATIVE TO A BASE: without it the double sweep did not run and the
        # --changed replays fell back to the harnesses' own default (HEAD~1) — green, not ready
        if not ctx.base_sha:
            line = line[:-len(" — PR-READY")] + (" — NOT PR-READY: base %s is missing in this clone (no double sweep; "
                                                 "--changed replays had no base) — git fetch origin main" % opts["base"])
        elif opts["base"] != "origin/main":
            line += " (vs %s)" % opts["base"]
    unrun = [s.id for s in plan if run.status.get(s.id) not in DONE + ("FAIL", "FLAKY")]
    if verdict == "INCOMPLETE":
        if run.interrupted:
            out("CI(%s): interrupted — %d step(s) not done" % (mode, len(unrun)))
        elif stop_reason:
            out("CI(%s): budget — %s" % (mode, stop_reason))
    elif verdict == "FAIL" and unrun:
        out("CI(%s): stopped at the first failure — %d planned step(s) not run (--keep-going runs them)" % (mode, len(unrun)))
    state["verdict"] = verdict
    run.save_state()
    last = {"mode": mode, "verdict": verdict, "final_line": line, "passed": n, "planned": m,
            "base": opts["base"], "base_sha": ctx.base_sha, "merge_base": ctx.merge_base, "head": ctx.head,
            "tree": ctx.tree, "budget_s": budget, "jobs": opts.get("jobs"), "only": opts.get("only"),
            "also": opts.get("also"), "no_cache": bool(opts.get("no_cache")), "elapsed_s": round(elapsed, 1),
            "cumulative_s": state["cumulative_s"], "invocations": state["invocations"],
            "interrupted": run.interrupted, "stop_reason": stop_reason,
            "steps": [dict(run.results.get(s.id) or {"id": s.id, "status": "NOT_RUN"}, est_s=s.est) for s in plan],
            "not_run": unrun, "deferred": ctx.deferred,
            "skipped": [{"id": s.id, "reason": why} for s, why in skipped]}
    atomic_write_json(os.path.join(HOME, "last.json"), last)
    left = sum(d["count"] for d in ctx.deferred.values())
    if left:
        out("CI(%s): DEFERRED %d break-the-code check(s) to the after-merge run on main (named above; not part of the verdict below)" % (mode, left))
    out(line)
    if run.interrupted:
        return 130
    return {"PASS": 0, "FAIL": 1, "INCOMPLETE": 3}[verdict]


# ── read-only subcommands ───────────────────────────────────────────────────────────────────────
def mode_steps(man, mode, also=()):
    """The steps `mode` runs (plus --also), superseded ones dropped — the ONE definition behind
    `scripts/ci list`, `scripts/ci pr` and the Actions plan, so they cannot disagree."""
    also = set(also or [])
    steps = [s for s in man.steps if mode is None or mode in s.modes or s.id in also or s.group in also]
    if mode:
        ids = {s.id for s in steps}
        steps = [s for s in steps if not any(x in ids for x in s.superseded_by)]
    return steps


def cmd_list(mode, opts):
    man = Manifest(MANIFEST)
    steps = mode_steps(man, mode, opts.get("also"))
    if opts.get("json"):
        out(json.dumps([{"id": s.id, "group": s.group, "modes": sorted(s.modes), "est_s": s.est, "serial": s.serial,
                         "actions_job": s.actions_job, "actions_skip": s.actions_skip} for s in steps], indent=1))
        return 0
    if opts.get("apps"):
        seen = []
        for s in steps:
            if s.cwd != "." and s.cwd not in seen:
                seen.append(s.cwd)
        for c in seen:
            out(c)
        return 0
    if opts.get("markers"):
        last_in_group = {}
        for s in steps:
            if s.group:
                last_in_group[s.group] = s.id
        for s in man.steps:
            if s in steps:
                for m in s.markers:
                    out(m)
                if s.group and last_in_group.get(s.group) == s.id:
                    for m in man.groups.get(s.group, {}).get("markers", []):
                        out(m)
            elif s.skip_marker and mode == "pr":
                out(s.skip_marker)
        return 0
    out("%-28s %-20s %7s %-6s %-12s %s" % ("STEP", "MODES", "EST_S", "SERIAL", "GROUP", "LOCKS"))
    for s in steps:
        out("%-28s %-20s %7.0f %-6s %-12s %s" % (s.id, " ".join(m for m in MODES if m in s.modes), s.est,
                                                  "yes" if s.serial else "", s.group, " ".join(sorted(s.locks))))
    out("%d step(s)%s; est %.0fs if run one at a time" % (len(steps), " in " + mode if mode else "", sum(s.est for s in steps)))
    return 0


def cmd_explain(sid, opts):
    man = Manifest(MANIFEST)
    s = man.by_id(sid)
    if not s:
        raise UsageError("no step %r (scripts/ci list)" % sid)
    ctx = Context(opts["base"], need_base=False)
    out("step %s  (group %s; modes %s)" % (s.id, s.group or "-", " ".join(m for m in MODES if m in s.modes)))
    out("  cwd     %s" % s.cwd)
    out("  cmd     " + s.cmd.replace("\n", "\n          "))
    if s.unsharded_cmd:
        out("  unsharded_cmd (--budget 0)  " + s.unsharded_cmd.replace("\n", "\n          "))
    out("  serial  %s   locks %s   est %s" % ("yes" if s.serial else "no", " ".join(sorted(s.locks)) or "-", fmt_s(s.est)))
    for label, toks in (("inputs", s.inputs), ("reads", s.reads)):
        rules = expand_tokens(toks, man.apps)
        dig, n = ctx.snap.digest(rules) if rules else ("-", 0)
        out("  %-7s %s" % (label, " ".join(toks) or "(none)"))
        if rules:
            out("          → %s  [%d file(s) now]" % (" ".join(rules), n))
    k = ctx.key(s, man.apps)
    if not k:
        out("  cache   NEVER (no declared inputs)")
    else:
        hit = read_json(os.path.join(HOME, "cache", k[:2], k + ".json"))
        out("  key     %s  %s" % (k[:16], ("CACHED PASS from %s" % hit["at"]) if hit else "(no cached PASS)"))
    if ctx.merge_base:
        hits = affected(s, man.apps, ctx.changed())
        out("  quick   %s vs %s%s" % ("SELECTED" if (hits or s.always) else "not affected", ctx.merge_base[:10],
                                      (": " + ", ".join(hits[:6]) + (" …" if len(hits) > 6 else "")) if hits else
                                      (" (always)" if s.always else "")))
    st = (read_json(os.path.join(HOME, "state.json")) or {}).get("steps", {})
    recs = [v for k2, v in st.items() if k2 == s.id or k2.startswith(s.id + "[")]
    for r in recs:
        out("  last    %s %s %s %s" % (r["id"], r["status"], fmt_s(r.get("duration_s", 0)), r.get("log") or ""))
    return 0


def cmd_status():
    st = read_json(os.path.join(HOME, "state.json"))
    if not st:
        out("CI: no run recorded in %s" % HOME)
        return 0
    cur = None
    try:
        cur = Snapshot().tree
    except UsageError:
        pass
    plan = st.get("plan", [])
    steps = st.get("steps", {})
    n = sum(1 for i in plan if steps.get(i, {}).get("status") in DONE)
    out("CI(%s): %s — %d/%d done · %d invocation(s) · %ss cumulative · base %s · started %s" % (
        st.get("mode"), st.get("verdict", "RUNNING?"), n, len(plan), st.get("invocations"),
        st.get("cumulative_s"), st.get("base"), st.get("started")))
    if cur and cur != st.get("tree"):
        out("  the tree has changed since the last invocation — resume re-evaluates every cache key")
    for i in plan:
        r = steps.get(i)
        out("  %-11s %s%s" % (r["status"] if r else "NOT_RUN", i, (" " + fmt_s(r.get("duration_s", 0))) if r else ""))
    if st.get("verdict") in ("INCOMPLETE", None, "FAIL"):
        out("next: scripts/ci resume")
    return 0



# ── GitHub Actions (ADR-053 §2.8): the manifest decides what runs where ─────────────────────────
JOB_NAME = re.compile(r"^[a-z][a-z0-9_]*$")
SHARD_SUFFIX = re.compile(r"\[(\d+)/(\d+)\]$")
MIN_REASON = 12  # an exclusion's reason is a sentence, not a word


def step_dirs(man, s):
    """The mix projects whose deps/_build the job caches: declared (actions_dirs) or cwd + app: inputs."""
    if s.actions_dirs is not None:
        return s.actions_dirs
    dirs = []
    if s.cwd != ".":
        dirs.append(s.cwd)
    for tok in s.inputs:
        if tok.startswith("app:"):
            d = man.apps[tok[4:]]["path"].rstrip("/")
            if d not in dirs:
                dirs.append(d)
    return dirs


TIMEOUTS = os.path.join(os.path.dirname(MANIFEST), "actions_timeouts.tsv")
DEFAULT_TIMEOUT_MIN = 60  # a job with no observed run yet
TIMEOUT_FLOOR_MIN = 15
MAX_TIMEOUT_MIN = 360     # GitHub's own ceiling for a hosted job


def timeout_formula(observed_min):
    """The ONE rule: twice the slowest successful run seen, rounded up to 5 minutes, never under 15."""
    return max(TIMEOUT_FLOOR_MIN, 5 * int(math.ceil(2.0 * observed_min / 5.0)))


def load_timeouts():
    """ci/actions_timeouts.tsv -> [(job glob, observed_max_min, timeout_min, runs)]. A row whose timeout is not the
    formula of its own observation is an error: the timeout follows the data, never the other way round."""
    rows = []
    if not os.path.isfile(TIMEOUTS):
        return rows
    with open(TIMEOUTS) as f:
        for n, line in enumerate(f, 1):
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            c = line.rstrip("\n").split("\t")
            try:
                if len(c) != 4:
                    raise ValueError("want 4 tab-separated columns (job, observed_max_min, timeout_min, runs)")
                name, obs, tmo, runs = c[0].strip(), float(c[1]), int(c[2]), int(c[3])
            except ValueError as e:
                raise UsageError("%s:%d: %s" % (os.path.relpath(TIMEOUTS, REPO), n, e))
            if tmo != timeout_formula(obs) or not (TIMEOUT_FLOOR_MIN <= tmo <= MAX_TIMEOUT_MIN) or runs < 1:
                raise UsageError("%s:%d: %s: timeout_min %d is not max(%d, 5*ceil(2*%.1f/5)) = %d (or runs < 1) — "
                                 "change the observation, not the timeout alone" % (
                                     os.path.relpath(TIMEOUTS, REPO), n, name, tmo, TIMEOUT_FLOOR_MIN, obs, timeout_formula(obs)))
            rows.append((name, obs, tmo, runs))
    return rows


def job_timeout(name, rows):
    """-> (minutes, basis). The most specific row wins: an exact job name before a glob."""
    for pat, obs, tmo, runs in sorted(rows, key=lambda r: ("*" in r[0], -len(r[0]))):
        if fnmatch.fnmatchcase(name, pat):
            return tmo, "observed max %.1f min over %d run(s)" % (obs, runs)
    return DEFAULT_TIMEOUT_MIN, "default (no observed run yet — add a row to ci/actions_timeouts.tsv)"


def selection_timeout(history_min, items):
    """(P6) The diff-scaled timeout of a job whose work is a SELECTION: twice the lane-seconds the selection costs at
    the manifest's conservative per-item rate (`shard_each_s`), rounded up to 5 minutes, never under the history-based
    value and never over GitHub's ceiling. `items` = [(selected, each_s)] per sharded step in the job."""
    need = sum(n * each for n, each in items)
    return min(MAX_TIMEOUT_MIN, max(history_min, 5 * int(math.ceil(2.0 * need / 60.0 / 5.0))))


def load_rates(path):
    """Committed per-item rates: {item path: seconds per item}. A malformed row, a non-positive rate, a duplicate or a row
    with no measurement source is an error: a rate nobody can trace is folklore. The row `+app` is no item: it is what a slice pays
    once for each app it has (scripts/mutation/slice.awk)."""
    full = os.path.join(REPO, path)
    if not os.path.isfile(full):
        raise UsageError("shard_rates: %s does not exist" % path)
    rates = {}
    with open(full) as f:
        for n, line in enumerate(f, 1):
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            c = line.rstrip("\n").split("\t")
            try:
                if len(c) != 3 or len(c[2].strip()) < 20:
                    raise ValueError("want 3 tab-separated columns (path, seconds per item, measurement source of 20+ chars)")
                rate = float(c[1])
                if not rate > 0 or c[0].strip() in rates:
                    raise ValueError("rate must be > 0 and each path appears once")
            except ValueError as e:
                raise UsageError("%s:%d: %s" % (path, n, e))
            rates[c[0].strip()] = rate
    return rates


def selection_counts(man, mode, base):
    """(P6) {step id: (selected item count, estimated lane-seconds)} for every sharded step of `mode` that is not sliced
    into fixed Actions jobs — read from the step's OWN lister (`shard_list`) vs `base`, exactly as the job will list it.
    The estimate is count x `shard_each_s`, or, for a step with `shard_rates`, the sum over the lister's per-item-path
    counts of count x that path's committed rate (the flat rate for a path with no row). A lister that fails or whose
    count line is missing raises: the job it sizes would fail the same way; so does a rated step whose per-path counts do
    not add up to its total (a rate model over a partial listing would under-size the job)."""
    ctx = Context(base, True)
    counts = {}
    for s in mode_steps(man, mode):
        if not s.shard_list or (s.actions_slices and not s.shard_slice_cost) or s.actions_skip is not None:
            continue
        rc, text = run_capture(s.shard_list, s.cwd, ctx.env(mode, s))
        totals = [m.group(1) for m in re.finditer(s.shard_total, text, re.M)]
        if rc != 0 or len(totals) != 1 or not totals[0].isdigit():
            raise UsageError("actions plan --selection: cannot size %s: its lister exited %d and matched shard_total /%s/ "
                             "%d time(s):\n%s" % (s.id, rc, s.shard_total, len(totals), text[-1500:]))
        n = int(totals[0])
        if s.defer_total:
            try:
                counts[s.id + "#deferred"] = parse_deferred(s, text)
            except ValueError as e:
                raise UsageError("actions plan --selection: %s:\n%s" % (e, text[-1500:]))
        est, fits = n * s.shard_each, 0
        if s.shard_rates:
            rates = load_rates(s.shard_rates)
            per = [(m.group(1), int(m.group(2))) for m in re.finditer(s.shard_rate_item, text, re.M)]
            if sum(c for _p, c in per) != n:
                raise UsageError("actions plan --selection: %s: the per-path counts matched by shard_rate_item /%s/ add up to %d, "
                                 "but the lister selected %d — refusing to size the job from a partial listing\n%s"
                                 % (s.id, s.shard_rate_item, sum(c for _p, c in per), n, text[-1500:]))
            est = sum(c * rates.get(p, s.shard_each) for p, c in per)
            if n and s.shard_slice_cost and not s.actions_slices and "+app" in rates:  # each app of the selection is built once: only the runner knows them
                est, fits = slice_whole(s, ctx.env(mode, s))
        counts[s.id] = (n, est)
        if s.shard_slice_cost:
            # per-slice estimates from the runner's own partition: the fixed nightly slices, or the smallest k whose WORST slice is
            # under actions_slice_max_s (a contiguous partition can need one slice more than total / max)
            env = ctx.env(mode, s)
            if s.actions_slices:
                counts[s.id + "#slices"] = slice_plan(s, s.actions_slices, env)
            elif s.slice_max and wanted_slices(s, n, est) >= 2:
                k = min(n, max(fits, wanted_slices(s, n, est)))
                while True:
                    plan = slice_plan(s, k, env)
                    if max(plan) <= s.slice_max or k >= n:
                        break
                    k += 1
                counts[s.id + "#slices"] = plan
    return counts


def wanted_slices(step, n, est):
    """How many Actions jobs a selection of `n` items and `est` seconds of work asks for: enough that none passes
    actions_slice_max_s, and, up to actions_slice_target_jobs, enough that each takes about actions_slice_target_s."""
    k = int(math.ceil(est / step.slice_max))
    if step.slice_target:
        k = max(k, min(step.slice_target_jobs, int(math.ceil(est / step.slice_target))))
    return min(n, k)


# steps that build the same projects in different modes (pull request, after the merge, nightly): one cache name for each kind
SHARED_CACHE = {"sabotage_changed": "sabotage", "sabotage_merged": "sabotage", "sabotage_corpus": "sabotage",
                "mutation_changed": "mutation", "mutation_merged": "mutation", "mutation_watchlist": "mutation"}


def job_entry(man, name, steps, slice_, cache=None, timeouts=(), selection=None, history_name=None):
    dirs = []
    for x in steps:
        for d in step_dirs(man, x):
            if d not in dirs:
                dirs.append(d)
    paths = []
    for d in dirs:
        paths += [d + "/deps", d + "/_build"]
        if any(x.id.startswith("dialyzer_") for x in steps):
            paths.append(d + "/priv/plts")
    tmo, basis = job_timeout(history_name or name, timeouts)
    sized = [(selection[x.id][0], x.shard_each) for x in steps if selection and x.id in selection and not x.shard_rates]
    rated = [(x, selection[x.id]) for x in steps if selection and x.id in selection and x.shard_rates]
    if sized:  # (P6) the work scales with the selection, the history does not
        scaled = selection_timeout(tmo, sized)
        basis += "; selection %s -> %d min" % (", ".join("%d x %gs" % z for z in sized), scaled)
        tmo = scaled
    for x, (n, est) in rated:  # per-item rates: this job's share of the estimate, twice that, like the flat rule
        per_slice = selection.get(x.id + "#slices")
        share = per_slice[slice_[0] - 1] if (slice_ and per_slice) else (est / float(slice_[1]) if slice_ else est)
        scaled = selection_timeout(tmo, [(share, 1.0)])
        basis += "; selection %d items, est %ds by rate (%s)%s -> %d min" % (
            n, round(est), x.shard_rates,
            (", slice %d/%d est %ds (cost-balanced; every slice: %s)" % (slice_[0], slice_[1], round(share), " ".join(str(v) for v in per_slice))
             if per_slice else ", %d slices of ~%ds" % (slice_[1], round(share))) if slice_ else "", scaled)
        tmo = scaled
    return {"name": name, "steps": [x.id for x in steps], "only": ",".join(x.id for x in steps),
            "slice": "%d/%d" % slice_ if slice_ else "", "est_s": round(sum(x.est for x in steps)),
            "timeout_min": tmo, "timeout_basis": basis,
            "cache_paths": "\n".join(paths),
            # the actions/cache key's job part: the N slices of one step build the same projects, so they
            # share ONE cache (24 copies of the same deps/_build would eat the repo's 10 GB cache budget)
            # and so do the modes of one kind of job: a pull request restores what the run on main saved
            "cache": SHARED_CACHE.get(steps[0].id if len(steps) == 1 else None) or cache or name}


def actions_plan(man, mode, selection=None):
    """-> dict(mode, steps, jobs=[{name, steps, only, est_s}], excluded=[{id, reason}]).
    A1: every step of the mode lands in EXACTLY ONE job or is excluded WITH a reason; anything else is
    an error naming the step — a new manifest step can never silently go unrun in Actions."""
    steps = mode_steps(man, mode)
    jobs, excluded, errors = {}, [], []
    for s in steps:
        has_job = s.actions_job is not None
        if s.actions_skip is not None:
            if has_job:
                errors.append("%s is assigned to a job (%s) AND excluded (actions_skip) — pick one" % (s.id, s.actions_job))
            elif len(s.actions_skip) < MIN_REASON:
                errors.append("%s is excluded from Actions without a reason (actions_skip = %r): say WHY it cannot run there"
                              % (s.id, s.actions_skip))
            else:
                excluded.append({"id": s.id, "reason": s.actions_skip})
            continue
        job = s.actions_job if has_job else s.group
        if not job:
            errors.append("%s is assigned to no Actions job (no group, no actions_job, no actions_skip)" % s.id)
        elif not JOB_NAME.match(job):
            errors.append("%s: Actions job name %r must match %s" % (s.id, job, JOB_NAME.pattern))
        else:
            jobs.setdefault(job, []).append(s)
    if errors:
        raise UsageError("actions plan (%s) is not a partition of `scripts/ci list %s`:\n  - %s" % (mode, mode, "\n  - ".join(errors)))
    out_jobs = []
    timeouts = load_timeouts()
    for n, v in jobs.items():
        dyn = []  # a rated step whose selection outgrows one job: the selection's own slices (never a fixed N)
        for x in v:
            if selection and x.id in selection and x.slice_max and not x.actions_slices:
                k = wanted_slices(x, *selection[x.id])
                if k >= 2:
                    if len(v) > 1:
                        raise UsageError("actions plan: %s needs %d slices but shares job %s with other steps" % (x.id, k, n))
                    dyn.append((x, k))
        # a cost-sliced step's slice count is the smallest k whose WORST slice is under the maximum (the runner's own partition)
        dyn = [(x, len(selection.get(x.id + "#slices") or []) or k) for x, k in dyn]
        plain = [x for x in v if not x.actions_slices and x not in [d[0] for d in dyn]]
        if plain:
            out_jobs.append(job_entry(man, n, plain, None, timeouts=timeouts, selection=selection))
        for x, k in dyn:  # one job per slice: `--slice i/k` = mutate.sh --shard i/k, a round-robin share of every target
            for i in range(1, k + 1):
                out_jobs.append(job_entry(man, "%s_%02d" % (x.id, i), [x], (i, k), cache=x.id, timeouts=timeouts,
                                          selection=selection, history_name=n))
        for x in v:
            if x.actions_slices:  # one job per slice: name_NN, `--slice i/N`
                for i in range(1, x.actions_slices + 1):
                    out_jobs.append(job_entry(man, "%s_%02d" % (x.id, i), [x], (i, x.actions_slices), cache=x.id, timeouts=timeouts, selection=selection))
    names = [j["name"] for j in out_jobs]
    if len(set(names)) != len(names):
        raise UsageError("actions plan (%s): duplicate job name(s): %s" % (mode, ", ".join(sorted({x for x in names if names.count(x) > 1}))))
    plan = {"mode": mode, "steps": [s.id for s in steps], "jobs": out_jobs, "excluded": excluded}
    if selection is not None:  # what the listers left to the after-merge run: every job must report the same (actions_verify)
        plan["deferred"] = {s.id: selection[s.id + "#deferred"] for s in steps if s.id + "#deferred" in selection}
    return plan


def cmd_actions(pos, opts):
    if not pos:
        raise UsageError("actions needs a subcommand: plan|verify|summary")
    sub, rest = pos[0], pos[1:]
    if sub == "summary":
        return actions_summary(opts.get("last") or os.path.join(HOME, "last.json"))
    if len(rest) != 1 or rest[0] not in MODES:
        raise UsageError("actions %s takes one mode (%s)" % (sub, "|".join(MODES)))
    man = Manifest(MANIFEST)
    selection = None
    if sub == "plan" and opts.get("selection"):
        selection = selection_counts(man, rest[0], opts["base"])
    plan = actions_plan(man, rest[0], selection)
    if sub == "verify" and opts.get("from_plan"):
        # the plan the `plan` job PUBLISHED (selection-sized jobs, with the slices this diff needed): the verifier cannot
        # recompute it - it has no toolchain to list the selection - and must not guess how many slices ran
        plan = read_json(opts["from_plan"])
        if not isinstance(plan, dict) or plan.get("mode") != rest[0] or not plan.get("jobs"):
            raise UsageError("--from-plan %s is not a %s plan" % (opts["from_plan"], rest[0]))
    if sub == "plan":
        if opts.get("json"):
            out(json.dumps(plan, indent=1))
            return 0
        out("Actions plan (%s): %d step(s) -> %d job(s), %d excluded" % (rest[0], len(plan["steps"]), len(plan["jobs"]), len(plan["excluded"])))
        for j in plan["jobs"]:
            out("  job %-14s est %5ds  timeout %3dm  %s" % (j["name"], j["est_s"], j["timeout_min"], j["only"]))
            if "; selection " in j["timeout_basis"]:
                out("      timeout: %s" % j["timeout_basis"])
        for e in plan["excluded"]:
            out("  EXCLUDED %-22s %s" % (e["id"], e["reason"]))
        for sid, d in sorted((plan.get("deferred") or {}).items()):
            out("  DEFERRED %-22s %d run after the merge%s" % (sid, d["count"], ": " + ", ".join(d["items"]) if d["items"] else ""))
        return 0
    if sub == "verify":
        if not opts.get("results"):
            raise UsageError("actions verify needs --results DIR (one sub-directory per job holding its last.json)")
        for k in ("expect_head", "expect_base"):
            if opts.get(k) is not None and not opts[k].strip():
                # an EMPTY value (an unset ${{ … }} in a workflow) must not read as "do not check"
                raise UsageError("--%s was given an empty value" % k.replace("_", "-"))
        if not opts.get("expect_head"):
            raise UsageError("actions verify needs --expect-head SHA: the commit every job must have tested "
                             "(Actions: $GITHUB_SHA, the PR merge commit)")
        want_tree = git("rev-parse", "--verify", "-q", opts["expect_head"] + "^{tree}", check=False).strip()
        if not want_tree:
            raise UsageError("--expect-head %s does not resolve to a commit in this clone" % opts["expect_head"])
        want_head = git("rev-parse", "--verify", "-q", opts["expect_head"] + "^{commit}", check=False).strip()
        totals = {}
        for kv in opts.get("expect_total") or []:
            k, _, v = kv.partition("=")
            if not v.isdigit():
                raise UsageError("--expect-total wants step=N, got %r" % kv)
            totals[k] = int(v)
        return actions_verify(plan, opts["results"], opts.get("expect_base"), totals, expect_head=(want_head, want_tree))
    raise UsageError("unknown actions subcommand %r" % sub)


def actions_verify(plan, results_dir, expect_base, expect_totals=None, expect_head=None):
    """The Actions twin of C1/C7: the union of what the jobs ACTUALLY ran must equal `list MODE` minus the
    declared exclusions — each step exactly once, every one PASS/CACHED, every job on the expected base;
    for sliced steps (nightly) the slices must be 1..N, each once, and their PROCESSED counts must sum to
    the lister's total (a slice that processed 0, or dropped a patch, fails). Prints markdown (for
    $GITHUB_STEP_SUMMARY); exit 1 on any discrepancy."""
    errors, lines = [], []
    spec = {j["name"]: j for j in plan["jobs"]}
    want = {}
    for n, j in spec.items():
        if j.get("slice"):
            want[n] = {"%s[%s]" % (j["steps"][0], j["slice"])}
        else:
            want[n] = set(j["steps"])
    found = {}
    if os.path.isdir(results_dir):
        for d in sorted(os.listdir(results_dir)):
            lp = os.path.join(results_dir, d, "last.json")
            if os.path.isfile(lp):
                found[re.sub(r"^ci-result-", "", d)] = read_json(lp)
    ran_by = {}
    for n in sorted(set(found) - set(spec)):
        errors.append("a result for job %r which the plan does not have" % n)
        for st in (found[n] or {}).get("steps") or []:  # still counted: a step run in two places ran twice
            ran_by.setdefault(SHARD_SUFFIX.sub("", st["id"]), []).append(n)
    planned_deferred = plan.get("deferred")
    slices = {}  # parent -> [(i, n, job, processed, expected, selected_total)]
    lines.append("| job | verdict | steps | wall |")
    lines.append("|---|---|---|---|")
    for n in spec:
        last = found.get(n)
        if not last:
            errors.append("job %s produced no result (last.json missing): its %d step(s) were never verified" % (n, len(want[n])))
            lines.append("| %s | MISSING | 0/%d | - |" % (n, len(want[n])))
            continue
        errs0 = len(errors)
        if last.get("verdict") != "PASS":
            errors.append("job %s verdict is %s, not PASS" % (n, last.get("verdict")))
        if last.get("mode") != plan["mode"]:
            errors.append("job %s ran mode %s, expected %s" % (n, last.get("mode"), plan["mode"]))
        # what a job left to the after-merge run is what the plan announced, step by step: a job that says nothing, or says
        # something else, left out checks nobody was told about
        if planned_deferred is not None:
            for sid in spec[n]["steps"]:
                got = (last.get("deferred") or {}).get(sid)
                if got != planned_deferred.get(sid):
                    errors.append("job %s: %s deferred %s, the plan said %s" % (
                        n, sid, "nothing it reported" if got is None else got.get("count"),
                        "none" if planned_deferred.get(sid) is None else planned_deferred[sid]["count"]))
        # every job must have tested THE commit under verification, as committed: a job that checked out another
        # ref (a re-pointed `ref:`, a moved PR head) or ran over a tree with extra/changed files at start
        # (`tree` is the driver's content snapshot, untracked-not-ignored files included) vouches for other code
        if expect_head and last.get("head") != expect_head[0]:
            errors.append("job %s tested commit %s, expected %s" % (n, (last.get("head") or "none")[:12], expect_head[0][:12]))
        if expect_head and last.get("tree") != expect_head[1]:
            errors.append("job %s tested tree %s, not commit %s's tree %s (files added or changed before the run)"
                          % (n, (last.get("tree") or "none")[:12], expect_head[0][:12], expect_head[1][:12]))
        if expect_base and last.get("base_sha") != expect_base:
            errors.append("job %s ran against base %s, expected %s (the PR's base)" % (n, (last.get("base_sha") or "none")[:10], expect_base[:10]))
        subs = {}
        for st in last.get("steps") or []:
            m = SHARD_SUFFIX.search(st["id"])
            subs.setdefault(SHARD_SUFFIX.sub("", st["id"]), []).append((m, st))
            if st.get("status") not in DONE:
                errors.append("job %s: step %s is %s" % (n, st["id"], st.get("status")))
        ran_ids = set()
        for parent, items in subs.items():
            if n not in ran_by.setdefault(parent, []):
                ran_by[parent].append(n)
            ms = [(int(m.group(1)), int(m.group(2))) for m, _ in items if m]
            if spec[n].get("slice"):
                for m, st in items:
                    ran_ids.add(st["id"])
                    if m:
                        slices.setdefault(parent, []).append((int(m.group(1)), int(m.group(2)), n, st.get("processed"),
                                                              st.get("expected"), st.get("selected_total")))
            else:
                ran_ids.add(parent)
                if ms and (len(ms) != len(items) or sorted(i for i, _t in ms) != list(range(1, ms[0][1] + 1)) or {t for _i, t in ms} != {ms[0][1]}):
                    errors.append("job %s: shards of %s are not 1..N complete: %s" % (n, parent, sorted(ms)))
        for sid in sorted(want[n] - ran_ids):
            errors.append("step %s is planned in job %s but job %s did not run it" % (sid, n, n))
        for sid in sorted(ran_ids - want[n]):
            errors.append("job %s ran %s which the plan does not assign to it" % (n, sid))
        lines.append("| %s | %s | %d/%d | %ss |" % (n, "PASS" if len(errors) == errs0 else "FAIL", len(ran_ids & want[n]), len(want[n]), last.get("elapsed_s")))
    sliced_steps = {j["steps"][0] for j in spec.values() if j.get("slice")}
    slice_lines = []
    for parent in sorted(sliced_steps):
        rows = slices.get(parent, [])
        ns = {r[1] for r in rows}
        idx = sorted(r[0] for r in rows)
        want_n = {int(j["slice"].split("/")[1]) for j in spec.values() if j.get("slice") and j["steps"][0] == parent}
        if ns != want_n or idx != list(range(1, next(iter(want_n)) + 1)):
            errors.append("slices of %s are not exactly 1..%s, once each: got %s" % (parent, "/".join(map(str, sorted(want_n))), idx))
            continue
        totals = {r[5] for r in rows}
        if len(totals) != 1 or None in totals:
            errors.append("slices of %s disagree on the selected total: %s" % (parent, sorted(str(t) for t in totals)))
            continue
        total = totals.pop()
        proc = sum(r[3] or 0 for r in rows)
        exp = sum(r[4] or 0 for r in rows)
        slice_lines.append("- `%s`: %d slices processed %d of %d selected (slice counts: %s)" % (
            parent, len(rows), proc, total, " ".join("%d" % (r[3] or 0) for r in sorted(rows))))
        if proc != total or exp != total:
            errors.append("%s: the slices processed %d and were assigned %d, but %d were selected — a slice dropped or "
                          "double-counted work" % (parent, proc, exp, total))
        want_total = (expect_totals or {}).get(parent)
        if want_total is not None and want_total != total:
            errors.append("%s: the lister selected %d but the independent count is %d" % (parent, total, want_total))
        if total == 0:
            errors.append("%s: 0 items selected — an empty corpus is not a pass" % parent)
    for sid, who in sorted(ran_by.items()):
        if len(who) > 1 and sid not in sliced_steps:
            errors.append("step %s ran in %d jobs (%s) — each step runs exactly once" % (sid, len(who), ", ".join(who)))
    owner = {sid for j in spec.values() for sid in j["steps"]}
    for sid in plan["steps"]:  # unreachable while actions_plan holds; re-asserted against `list`
        if sid not in owner and sid not in {e["id"] for e in plan["excluded"]}:
            errors.append("step %s of `scripts/ci list %s` is in no job and not excluded" % (sid, plan["mode"]))
    total = len(plan["steps"]) - len(plan["excluded"])
    covered = sum(1 for sid in plan["steps"] if sid in owner and sid in ran_by and (len(ran_by[sid]) == 1 or sid in sliced_steps))
    out("### Actions coverage (%s)" % plan["mode"])
    out("")
    for l in lines:
        out(l)
    out("")
    out("%d step(s) in `scripts/ci list %s` (%d runnable + %d deliberately excluded): %d verified." % (
        len(plan["steps"]), plan["mode"], total, len(plan["excluded"]), covered))
    if slice_lines:
        out("")
        out("**Sharded accounting (sum over slices must equal the selected total):**")
        for l in slice_lines:
            out(l)
    if any(d["count"] for d in (planned_deferred or {}).values()):
        out("")
        out("**Deferred to the after-merge run on main (selected by this change, not run, not passed):**")
        for sid, d in sorted(planned_deferred.items()):
            if d["count"]:
                out("- `%s`: %d (%s)" % (sid, d["count"], ", ".join(d["items"])))
    if plan["excluded"]:
        out("")
        out("**Excluded from Actions (declared in `ci/steps.conf`, never silent):**")
        for e in plan["excluded"]:
            out("- `%s` — %s" % (e["id"], e["reason"]))
    if total == 0:
        errors.append("the plan has 0 runnable steps — an empty matrix verifies nothing and is not a pass")
    if covered != total and not errors:
        errors.append("coverage arithmetic: %d verified != %d runnable steps" % (covered, total))
    if errors:
        out("")
        out("**COVERAGE FAILED:**")
        for e in errors:
            out("- " + e)
        out("")
        out("ACTIONS COVERAGE (%s): FAIL — %d problem(s)" % (plan["mode"], len(errors)))
        return 1
    out("")
    out("ACTIONS COVERAGE (%s): PASS — %d/%d steps verified, %d excluded" % (plan["mode"], covered, total, len(plan["excluded"])))
    return 0


def actions_summary(last_path):
    last = read_json(last_path)
    if not last:
        out("### CI: no verdict (`%s` missing)" % last_path)
        return 0
    out("### %s" % (last.get("final_line") or "CI(%s): %s" % (last.get("mode"), last.get("verdict"))))
    out("")
    out("verdict **%s** · mode %s · only `%s` · base `%s` @ `%s` · %ss" % (
        last.get("verdict"), last.get("mode"), ",".join(last.get("only") or []) or "-", last.get("base"),
        (last.get("base_sha") or "missing")[:10], last.get("elapsed_s")))
    out("")
    out("| step | status | wall |")
    out("|---|---|---|")
    for st in last.get("steps") or []:
        out("| %s | %s | %s |" % (st.get("id"), st.get("status"), fmt_s(st.get("duration_s") or 0)))
    bad = [st for st in last.get("steps") or [] if st.get("status") in ("FAIL", "FLAKY", "INTERRUPTED")]
    if last.get("error"):
        bad_txt = last["error"]
        out("")
        out("**driver error:** " + bad_txt)
    for st in bad:
        out("")
        out("#### %s %s" % (st["status"], st["id"]))
        out("```")
        for l in (st.get("digest") or [])[:60]:
            out(l)
        out("log: %s" % st.get("log"))
        out("```")
    for sid, d in sorted((last.get("deferred") or {}).items()):
        if d.get("count"):
            out("")
            out("deferred to the after-merge run (not run, not passed): %s, %d: %s" % (sid, d["count"], ", ".join(d.get("items") or [])))
    if last.get("not_run"):
        out("")
        out("not run: " + ", ".join(last["not_run"]))
    return 0


# ── argv ────────────────────────────────────────────────────────────────────────────────────────
def parse(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        return "help", None, {}
    cmd, rest = argv[0], argv[1:]
    opts = {"budget": 540.0, "jobs": max(1, (os.cpu_count() or 2) // 2), "only": [], "also": [],
            "no_cache": False, "base": "origin/main", "keep_going": False, "markers": False, "apps": False,
            "plan": False, "exact": False, "require_base": False, "json": False, "selection": False, "results": None, "expect_base": None,
            "last": None, "slice": None, "expect_total": None, "expect_head": None,
            "_given": set()}
    pos = []
    seen = set()
    i = 0
    while i < len(rest):
        a = rest[i]

        def val():
            if i + 1 >= len(rest):
                raise UsageError("%s needs a value" % a)
            return rest[i + 1]
        if a.startswith("-"):
            opts["_given"].add(a)
        if a in ("--budget", "-j", "--jobs", "--base", "--only", "--only-steps"):
            if a in seen and a != "--only":
                raise UsageError("%s given twice" % a)
            seen.add(a)
            v = val()
            if a == "--budget":
                try:
                    opts["budget"] = float(v)
                except ValueError:
                    raise UsageError("--budget wants seconds, got %r" % v)
            elif a in ("-j", "--jobs"):
                if not v.isdigit() or int(v) < 1:
                    raise UsageError("-j wants a positive integer, got %r" % v)
                opts["jobs"] = int(v)
            elif a == "--base":
                opts["base"] = v
            else:
                opts["only"] += [x for x in v.split(",") if x]
                if a == "--only-steps":
                    opts["exact"] = True
            i += 2
        elif a == "--also":
            opts["also"] += [x for x in val().split(",") if x]
            i += 2
        elif a == "--no-cache":
            opts["no_cache"] = True
            i += 1
        elif a == "--keep-going":
            opts["keep_going"] = True
            i += 1
        elif a == "--markers":
            opts["markers"] = True
            i += 1
        elif a == "--plan":
            opts["plan"] = True
            i += 1
        elif a == "--require-base":
            opts["require_base"] = True
            i += 1
        elif a == "--json":
            opts["json"] = True
            i += 1
        elif a == "--selection":
            opts["selection"] = True
            i += 1
        elif a == "--slice":
            v = val()
            m = re.match(r"^(\d+)/(\d+)$", v)
            if not m or not (1 <= int(m.group(1)) <= int(m.group(2))) or int(m.group(2)) < 2:
                raise UsageError("--slice wants i/n with 1 <= i <= n, n >= 2, got %r" % v)
            opts["slice"] = (int(m.group(1)), int(m.group(2)))
            i += 2
        elif a == "--expect-total":
            opts["expect_total"] = (opts.get("expect_total") or []) + [val()]
            i += 2
        elif a in ("--results", "--expect-base", "--expect-head", "--last", "--from-plan"):
            opts[a[2:].replace("-", "_")] = val()
            i += 2
        elif a == "--apps":
            opts["apps"] = True
            i += 1
        elif a.startswith("-"):
            raise UsageError("unknown flag %s" % a)
        else:
            pos.append(a)
            i += 1
    # a suffixed checkout is one of several parallel checkouts on one machine and one Postgres (100 connections): with no
    # explicit -j it runs 2 steps at once, not cores/2 (an explicit -j always wins). main() prints the line saying so.
    suffix = os.environ.get("SAMEN_TEST_DB_SUFFIX", "")
    if suffix and not (opts["_given"] & {"-j", "--jobs"}):
        opts["jobs"] = 2
        opts["_jobs_auto"] = suffix
    return cmd, pos, opts


def main(argv):
    try:
        check_test_seams()
        cmd, pos, opts = parse(argv)
        if cmd == "help":
            sys.stdout.write(USAGE)
            return 0
        if cmd in MODES:
            if pos:
                raise UsageError("unexpected argument %r" % pos[0])
            return cmd_run(cmd, opts)
        if cmd == "resume":
            st = read_json(os.path.join(HOME, "state.json"))
            if not st or "mode" not in st:
                raise UsageError("nothing to resume — no run recorded in %s" % HOME)
            if pos:
                raise UsageError("resume takes no positional argument")
            bad = opts["_given"] - {"--budget", "-j", "--jobs", "--markers"}
            if bad:
                raise UsageError("resume keeps the run's own options; only --budget/-j/--markers may change (got %s)" % " ".join(sorted(bad)))
            saved = dict(st.get("options") or {})
            if "--budget" in opts["_given"]:
                saved["budget"] = opts["budget"]
            if opts["_given"] & {"-j", "--jobs"}:
                saved["jobs"] = opts["jobs"]
            saved["markers"] = opts["markers"]
            return cmd_run(st["mode"], saved, resume=True)
        if cmd == "status":
            return cmd_status()
        if cmd == "actions":
            return cmd_actions(pos, opts)
        if cmd == "list":
            mode = pos[0] if pos else None
            if mode and mode not in MODES:
                raise UsageError("unknown mode %r" % mode)
            return cmd_list(mode, opts)
        if cmd == "explain":
            if len(pos) != 1:
                raise UsageError("explain takes one step id")
            return cmd_explain(pos[0], opts)
        raise UsageError("unknown command %r" % cmd)
    except UsageError as e:
        sys.stderr.write("scripts/ci: %s\n" % e)
        if str(e).startswith("unknown"):
            sys.stderr.write(USAGE)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
