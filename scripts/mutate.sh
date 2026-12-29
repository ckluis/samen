#!/usr/bin/env bash
# scripts/mutate.sh — the MUTATION GATE (ADR-049).
#
# ── WHAT THIS ADDS THAT THE SABOTAGE HARNESS CANNOT ──────────────────────────
# `scripts/sabotage.sh` replays every HAND-AUTHORED patch and proves each still
# flips its NAMED tests. That answers: "are the guarantees this repo claims still
# guarded?" It cannot answer the converse — "is there some OTHER way to break
# this same file that these same tests do NOT catch?" — because every sabotage is
# a claim someone already thought to make. The blind spot is structural: a
# sabotage corpus can only ever cover the failure modes its authors imagined.
#
# This harness closes that. For every file on the watch-list it ENUMERATES every
# mutation site mechanically (scripts/mutation/mutate.exs — AST-derived, four
# operator families), applies each one, and requires the file's OWNING tests to
# kill it. A mutant that SURVIVES is a hole immediately adjacent to a guarantee
# the repo already claims to hold, named down to file:line:operator. That is the
# one thing the sabotage corpus structurally cannot produce: evidence about the
# failure modes nobody thought of.
#
# ── SPECIFICITY IS PRESERVED (the house objection, answered) ─────────────────
# The repo's standing objection to mutation testing is that it "counts breakage"
# instead of proving the guarantee is where you claim it is. That objection
# applies to whole-suite mutation testing, and this harness does not do that:
# each mutant runs ONLY the OWNING test files declared for that target, so a
# kill is ATTRIBUTED by construction — killed by the suite that claims to guard
# the file, not by some unrelated test three apps away. Where the owning-test
# mapping comes from the sabotage corpus (most of it does), the attribution is
# already gate-proven.
#
# ── OWNING TESTS = DECLARED ∪ DERIVED (issue #20) ────────────────────────────
# Declared owners (targets.tsv column 3, sabotage TEST_FILES headers) see only
# the tests someone remembered to wire up, so a proof added later in a NEW file
# (test/hardening/*) was invisible and its kills scored as survivors. Every
# target's set is therefore UNIONED with the test files that own it by
# `mutate.exs owners`: files in the target's app whose AST names one of the
# target's modules, or that carry `# MUTATION_OWNS: <relpath>`. The claim lives
# in the test file, so it cannot rot the way a hand-edited list does, and the
# evidence section still names which test killed each mutant. `--list` prints
# the derived additions per target.
#
# ── THE SIX CONTRACTS (do not weaken any of them) ───────────────────────────
#  1. BASELINE GREEN FIRST. Before a target's first mutant, its owning tests run
#     UNMUTATED and MUST pass. Skipping this is the vacuity that makes mutation
#     testing lie: against an already-red suite EVERY mutant scores as killed and
#     the gate reports a confident 100%.
#  2. A KILL IS A NAMED TEST FAILURE. The run must fail AND emit at least one
#     `N) test ...` header. A non-zero exit with no test headers means the mutant
#     never reached a test: the COMPILER refused it. That is scored
#     BUILD-REFUSED, never a kill. The distinction is the whole point — a
#     build-refused mutant cannot exist in a tree that compiles (it is
#     correct-by-construction, no test owes anything), whereas scoring it as a
#     kill would credit the test suite for work the compiler did, which is this
#     family's other false green. The gate deliberately does NOT pass
#     `--warnings-as-errors` to the owning suites, so a mere warning can never
#     masquerade as either a kill or a refusal.
#  3. BYTE-EXACT RESTORE. Every target is snapshotted before its first mutant and
#     restored + SHA-256 verified after every single one, on every exit path
#     including SIGINT/SIGTERM. Residue fails the run.
#  4. A SURVIVOR FAILS THE GATE unless it carries a ledger entry
#     (scripts/mutation/ledger.tsv) that is CONTENT-PINNED: the exemption names
#     the SHA-256 of the source line it excuses, so editing that line EXPIRES the
#     exemption and forces a re-justification. Exemptions cannot rot.
#  5. THE FULL REPORT COMES FIRST. Unlike sabotage.sh (fail-fast), this runs the
#     whole selection and fails at the END, because the value of a mutation run
#     is the complete survivor list, not the first one.
#  6. EVERY PLANNED MUTANT HAS A VERDICT. The run passes only when killed + ledger-exempt +
#     build-refused is the number of mutants it planned. SIGINT/SIGTERM ends it as FAILED
#     (exit 130/143) and stops the test process. A work directory, app or target that is gone fails it
#     at once. A test process ended by a signal with no failed test is NO VERDICT, never BUILD-REFUSED.
#
# ── SELECTION ────────────────────────────────────────────────────────────────
# Default (no flags) = the TIER-1 watch-list in scripts/mutation/targets.tsv:
# the structural chokepoints and guards, ~60 mutants, a few minutes. That is the
# set wired into ci.sh.
#   --corpus            DERIVE the target set from the sabotage corpus instead:
#                       every lib/ file any scripts/sabotages/*.patch touches,
#                       its owning tests being the UNION of those patches'
#                       TEST_FILES headers. 163 rows / 2,852 mutants — a soak,
#                       not a gate step. Run backgrounded or in --shard chunks.
#   --all               tier-1 targets UNION the derived corpus.
#   --app <name>        only targets in that app.
#   --file <relpath>    only that one target file.
#   --family <NAME>     only mutants of one operator family (EQ|REL|BOOLOP|BOOLLIT).
#   --changed [<ref>]   only targets whose file is in the UNION of
#                       `git diff --name-only <ref>` and `git ls-files --others
#                       --exclude-standard`. The untracked half is load-bearing
#                       for the same reason it is in sabotage.sh: `git diff`
#                       never lists new files, so without it a batch that ADDS a
#                       guard module selects NONE of its own mutants.
#   --tier before-merge (with --changed) keep only the mutants inside the functions and blocks the change edits
#                       (scripts/break_tiers.py, ADR-049 section 10). The other mutants of a changed target are DEFERRED: --list names
#                       the target with their count, `MUTATION DEFERRED: n` counts them, --merged-since runs them after the merge.
#   --merged-since <ref> the after-merge selection: every mutant of every target any merge since <ref> touched, nothing deferred.
#   --shard <i>/<n>     a DETERMINISTIC 1-based partition of the selected mutant
#                       list (index mod n == i-1). The n shards are disjoint and
#                       their union is the whole selection, so a 2,852-mutant soak
#                       can be swept across runs without overlap or gaps.
#   --slice <i>/<n>     a DETERMINISTIC 1-based COST-BALANCED partition of the selected mutant list: n contiguous runs
#                       (in the stable mutant order) whose estimated seconds are near-equal, each mutant priced at its target's
#                       row of the rates table (`--rates <file>`, default scripts/mutation/rates.tsv: measured seconds per
#                       mutant) or at `--flat-rate <s>` (REQUIRED with --slice) for a target with no row. The n slices are
#                       disjoint and their union is the selection (an empty slice past the last run is refused like an empty
#                       --shard). This is what the Actions slices of `mutation_watchlist` and `mutation_changed` run; `--list`
#                       adds the `SLICE PLAN` line (every slice's estimate). `--shard` stays the plain round-robin for local use.
#   --rates <file>      the rates table `--slice` prices from (self-tests).
#   --flat-rate <s>     seconds per mutant for a target with no row in the rates table.
#   --slice-max <s>     with --list and --slice: adds the `SLICE COUNT` line, the smallest n of which no slice costs more.
#   --list, --dry-run   print the selected mutants (and per-file counts) and EXIT.
#                       Applies nothing, runs nothing, needs no DB.
#   --list-targets      print only the selected MODE's target rows (relpath, app) and EXIT
#                       (the input of scripts/counts).
#   --emit-patches <d>  write each SURVIVOR as a sabotage-format .patch into <d>,
#                       headers pre-filled, MUST_FAIL left as a TODO — the
#                       promotion path: write the test, fill MUST_FAIL, move it
#                       into scripts/sabotages/ and the hole becomes a permanent
#                       committed guarantee.
#   --targets <file>    override the watch-list (the self-test uses this).
#   --ledger <file>     override the exemption ledger (ditto).
#
# Repeating the SAME flag is an error (house rule, matching sabotage.sh); different
# flags compose as an INTERSECTION. A FILTERED run's success line is deliberately
# distinct from a full run's so a partial sweep can never read as full coverage.
#
# ── ENV ──────────────────────────────────────────────────────────────────────
#   SAMEN_MUTATION_RUNNER  the test command, run with cwd = the target's app dir
#                          and $MUT_TEST_FILES / $MUT_PHASE (baseline|mutant) /
#                          $MUT_TARGET exported. Default: `mix test $MUT_TEST_FILES`, and for a mutant
#                          `--max-failures 1` (its first failing test is the verdict).
#                          Exists so scripts/mutation_selection_test.sh can drive
#                          the harness's own scoring logic with a stub runner and
#                          no database.
#
# Needs: elixir (the engine) and, for a real run, local Postgres (the owning
# suites are DB-backed). Exits non-zero on a surviving unexempted mutant, a red
# baseline, residue, an unknown flag, or an empty selection.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ── ONE RUN PER CHECKOUT ─────────────────────────────────────────────────────
# Every run applies mutants to this checkout's files and runs the owning suites against this checkout's test
# databases (samen_core_test, …), and nothing here sets SAMEN_TEST_DB_SUFFIX: two runs in one checkout (two
# `--shard`s started by hand) would mutate the same files and reset the same database under each other. scripts/ci
# runs the mutation shards one at a time and holds its own lock, so only a human can do this; a second run is REFUSED
# here, loudly, and nothing is touched. The lock is an flock(2) on `<ci home>/mutate.lock` (the driver's own style:
# scripts/ci_driver.py `fcntl.flock(LOCK_EX | LOCK_NB)`), taken by re-executing under a tiny python holder so the lock
# lives exactly as long as this process (and any test process it left behind), with no stale-lock bookkeeping. Read-only
# invocations (--list, --dry-run, --list-targets, --help) take no lock. Lanes (scripts/sabotage-lanes.sh) are separate
# worktrees with their own `_ci/`, so they never meet. NEVER bypass: the guard is the only change allowed to the gate.
mutate_wants_lock=1
for arg in "$@"; do
  case "$arg" in --list|--dry-run|--list-targets|-h|--help) mutate_wants_lock=0 ;; esac
done
if [[ $mutate_wants_lock -eq 1 && "${SAMEN_MUTATE_LOCK_PID:-}" != "$$" ]]; then
  MUTATE_LOCK_FILE="${SAMEN_CI_HOME:-$REPO_ROOT/_ci}/mutate.lock"
  mkdir -p "$(dirname "$MUTATE_LOCK_FILE")" || { echo "mutate.sh: cannot create $(dirname "$MUTATE_LOCK_FILE")" >&2; exit 3; }
  # the holder becomes this script again (exec keeps the pid), with the locked descriptor inherited
  exec python3 -I -c '
import fcntl, os, sys
path, cmd = sys.argv[1], sys.argv[2:]
f = open(path, "a+")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    f.seek(0)
    holder = f.read().strip() or "an unknown process"
    sys.stderr.write("mutate.sh: REFUSED - another mutate.sh is already running in this checkout (%s).\n"
                     "  Two runs here would mutate the same files and share one test database.\n"
                     "  Wait for it to finish (lock: %s), or run this one in its own worktree\n"
                     "  (scripts/sabotage-lanes.sh does that, with SAMEN_TEST_DB_SUFFIX). Nothing was touched.\n" % (holder, path))
    sys.exit(3)
f.seek(0)
f.truncate()
f.write("pid %d: mutate.sh %s\n" % (os.getpid(), " ".join(cmd[2:])))
f.flush()
os.set_inheritable(f.fileno(), True)
os.environ["SAMEN_MUTATE_LOCK_PID"] = str(os.getpid())
os.execvp(cmd[0], cmd)
' "$MUTATE_LOCK_FILE" "$BASH" "${BASH_SOURCE[0]}" "$@"
fi

ENGINE="$REPO_ROOT/scripts/mutation/mutate.exs"
TARGETS_FILE="$REPO_ROOT/scripts/mutation/targets.tsv"
LEDGER_FILE="$REPO_ROOT/scripts/mutation/ledger.tsv"
SABOTAGE_DIR="$REPO_ROOT/scripts/sabotages"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/samen_mutation.XXXXXX")"

# A mutant's run ends at its first failing test: one named failure is the verdict, and a mutant that makes every test wait for its time
# limit would otherwise cost a minute for each of them. The baseline runs all of them, or a red suite would score as kills.
RUNNER="${SAMEN_MUTATION_RUNNER:-mix test \$([ \"\$MUT_PHASE\" = mutant ] && echo --max-failures 1) \$MUT_TEST_FILES}"

# In-flight restore state: the file currently mutated + its pristine snapshot.
INFLIGHT_TARGET=""
INFLIGHT_SNAPSHOT=""
SNAPSHOT_B64=""   # the snapshot's bytes, kept in this process too: the work directory can go
TEST_PID=""       # the test run in progress
sel_mutants=0; killed=0; survived=0; exempted=0; build_refused=0; no_verdict=0

restore_target() { # restore_target <relpath> <snapshot>
  if [[ -f "$2" ]]; then cp "$2" "$REPO_ROOT/$1"; else base64 -d <<<"$SNAPSHOT_B64" > "$REPO_ROOT/$1"; fi
}

descendants() { local c; for c in $(pgrep -P "$1"); do descendants "$c"; echo "$c"; done; }

# Stop the test run in progress and all it started: TERM, and KILL for what is left after five seconds.
stop_tests() {
  [[ -n "$TEST_PID" ]] || return 0
  local pids i left p
  pids="$(descendants "$TEST_PID") $TEST_PID"; TEST_PID=""
  # shellcheck disable=SC2086  # a list of pids
  kill -TERM $pids 2>/dev/null
  for i in $(seq 1 50); do
    left=""; for p in $pids; do kill -0 "$p" 2>/dev/null && left="$left $p"; done
    [[ -n "$left" ]] || return 0
    sleep 0.1
  done
  # shellcheck disable=SC2086
  kill -KILL $left 2>/dev/null
}

cleanup() {
  # Contract 3: never leave a mutated tree behind, on ANY exit path.
  stop_tests
  if [[ -n "$INFLIGHT_TARGET" ]]; then
    echo "!! cleanup: restoring in-flight mutant target $INFLIGHT_TARGET"
    restore_target "$INFLIGHT_TARGET" "$INFLIGHT_SNAPSHOT" || true
  fi
  rm -rf "$WORK"
}

verdicts() { echo $((killed + survived + exempted + build_refused)); }

# A trap that returns lets the run go on: this one ends it (the EXIT trap cleans up).
stopped() { # stopped <signal> <exit code>
  trap '' INT TERM
  echo ""
  echo "MUTATION GATE: FAILED — stopped by $1: $(verdicts) of $sel_mutants mutants had a verdict (contract 6)"
  exit "$2"
}
trap cleanup EXIT
trap 'stopped SIGINT 130' INT
trap 'stopped SIGTERM 143' TERM

fail() {
  echo ""
  echo "MUTATION GATE: FAILED — $1"
  exit 1
}

arg_err() {
  echo "mutate.sh: $1" >&2
  echo "" >&2
  echo "Run 'mutate.sh --list' to preview a selection, or see this script's header" >&2
  echo "for the full flag reference." >&2
  exit 2
}

# Contract 6: without its work directory, the app or the target there is nothing to judge a mutant by.
require_tree() { # require_tree <app> <relpath>
  [[ -d "$WORK" && -f "$MUTANTS" ]] || fail "the work directory $WORK is gone — $(verdicts) of $sel_mutants mutants had a verdict (contract 6)"
  [[ -f "$REPO_ROOT/$1/mix.exs" ]] || fail "the app $1 is gone — $(verdicts) of $sel_mutants mutants had a verdict (contract 6)"
  [[ -f "$REPO_ROOT/$2" ]] || fail "the target $2 is gone — $(verdicts) of $sel_mutants mutants had a verdict (contract 6)"
}

usage() {
  sed -n '/^# ── SELECTION/,/^# ── ENV/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ── argument parsing ─────────────────────────────────────────────────────────
MODE="tier1"            # tier1 | corpus | all
FILTER_APP=""
FILTER_FILE=""
FILTER_FAMILY=""
TOUCH_MODE=0
TOUCH_DESC=""
TOUCH_SET="$WORK/touch_set"; : > "$TOUCH_SET"
SHARD_I=""; SHARD_N=""
TIER=""; MERGED_SINCE=""
SLICE_MODE=0; RATES_FILE="$REPO_ROOT/scripts/mutation/rates.tsv"; FLAT_RATE=""; SLICE_MAX=""
LIST_ONLY=0
TARGETS_ONLY=0
EMIT_DIR=""
SEEN_MODE=0; MODE_FIRST=""
SEEN_APP=0; APP_FIRST=""
SEEN_FILE=0; FILE_FIRST=""
SEEN_FAMILY=0; FAMILY_FIRST=""
SEEN_CHANGED=0; CHANGED_FIRST=""
SEEN_SHARD=0; SHARD_FIRST=""
SEEN_EMIT=0; EMIT_FIRST=""
SEEN_TARGETS=0; SEEN_LEDGER=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --corpus|--all)
      if [[ $SEEN_MODE -eq 1 ]]; then
        arg_err "target-set mode given twice ('$MODE_FIRST' and '$1') — repeating the same flag is an error"
      fi
      [[ "$1" == "--corpus" ]] && MODE="corpus" || MODE="all"
      MODE_FIRST="$1"; SEEN_MODE=1; shift ;;
    --app)
      shift; [[ $# -gt 0 ]] || arg_err "--app requires a name"
      [[ $SEEN_APP -eq 0 ]] || arg_err "--app given twice: '$APP_FIRST' and '$1' — run separate invocations"
      FILTER_APP="$1"; APP_FIRST="$1"; SEEN_APP=1; shift ;;
    --file)
      shift; [[ $# -gt 0 ]] || arg_err "--file requires a repo-relative path"
      [[ $SEEN_FILE -eq 0 ]] || arg_err "--file given twice: '$FILE_FIRST' and '$1' — run separate invocations"
      FILTER_FILE="$1"; FILE_FIRST="$1"; SEEN_FILE=1; shift ;;
    --family)
      shift; [[ $# -gt 0 ]] || arg_err "--family requires EQ|REL|BOOLOP|BOOLLIT"
      [[ $SEEN_FAMILY -eq 0 ]] || arg_err "--family given twice: '$FAMILY_FIRST' and '$1' — run separate invocations"
      case "$1" in
        EQ|REL|BOOLOP|BOOLLIT) ;;
        *) arg_err "--family wants EQ|REL|BOOLOP|BOOLLIT, got: $1" ;;
      esac
      FILTER_FAMILY="$1"; FAMILY_FIRST="$1"; SEEN_FAMILY=1; shift ;;
    --changed)
      shift
      changed_ref=""
      if [[ $# -gt 0 && "$1" != --* ]]; then changed_ref="$1"; shift; fi
      if [[ -z "$changed_ref" ]]; then
        if git -C "$REPO_ROOT" rev-parse --verify -q origin/main >/dev/null; then
          changed_ref="origin/main"
        else
          changed_ref="HEAD~1"
        fi
      fi
      git -C "$REPO_ROOT" rev-parse --verify -q "$changed_ref" >/dev/null \
        || arg_err "--changed: not a valid git ref: $changed_ref"
      [[ $SEEN_CHANGED -eq 0 ]] || arg_err "--changed given twice: '$CHANGED_FIRST' and '$changed_ref' — run separate invocations"
      # The union with untracked files is load-bearing, not belt-and-braces: see
      # scripts/sabotage_selection_test.sh for the miss this closes.
      git -C "$REPO_ROOT" diff --name-only "$changed_ref" >> "$TOUCH_SET"
      git -C "$REPO_ROOT" ls-files --others --exclude-standard >> "$TOUCH_SET"
      TOUCH_MODE=1
      TOUCH_DESC="changed=${changed_ref}+untracked"
      CHANGED_FIRST="$changed_ref"; SEEN_CHANGED=1 ;;
    --tier)
      shift; [[ $# -gt 0 && "$1" == "before-merge" ]] || arg_err "--tier wants: before-merge (what runs after the merge is --merged-since <ref>)"
      [[ -z "$TIER" ]] || arg_err "--tier given twice"
      TIER="$1"; shift ;;
    --merged-since)
      shift; [[ $# -gt 0 && "$1" != --* ]] || arg_err "--merged-since requires a git ref"
      [[ -z "$MERGED_SINCE" ]] || arg_err "--merged-since given twice: '$MERGED_SINCE' and '$1'"
      git -C "$REPO_ROOT" rev-parse --verify -q "$1^{commit}" >/dev/null || arg_err "--merged-since: not a commit: $1"
      MERGED_SINCE="$1"; shift ;;
    --shard)
      shift; [[ $# -gt 0 ]] || arg_err "--shard requires <i>/<n>"
      [[ $SEEN_SHARD -eq 0 ]] || arg_err "--shard given twice: '$SHARD_FIRST' and '$1' — run separate invocations"
      if [[ "$1" =~ ^([0-9]+)/([0-9]+)$ ]]; then
        SHARD_I="${BASH_REMATCH[1]}"; SHARD_N="${BASH_REMATCH[2]}"
        (( SHARD_N >= 1 )) || arg_err "--shard: n must be >= 1, got: $1"
        (( SHARD_I >= 1 && SHARD_I <= SHARD_N )) || arg_err "--shard: i must be in 1..n, got: $1"
      else
        arg_err "--shard wants <i>/<n> (1-based, e.g. --shard 3/16), got: $1"
      fi
      SHARD_FIRST="$1"; SEEN_SHARD=1; shift ;;
    --slice)
      shift; [[ $# -gt 0 ]] || arg_err "--slice requires <i>/<n>"
      [[ $SEEN_SHARD -eq 0 ]] || arg_err "--slice and --shard (or --slice twice) are one partition each - run separate invocations"
      if [[ "$1" =~ ^([0-9]+)/([0-9]+)$ ]]; then
        SHARD_I="${BASH_REMATCH[1]}"; SHARD_N="${BASH_REMATCH[2]}"
        (( SHARD_N >= 1 )) || arg_err "--slice: n must be >= 1, got: $1"
        (( SHARD_I >= 1 && SHARD_I <= SHARD_N )) || arg_err "--slice: i must be in 1..n, got: $1"
      else
        arg_err "--slice wants <i>/<n> (1-based, e.g. --slice 3/16), got: $1"
      fi
      SHARD_FIRST="$1"; SEEN_SHARD=1; SLICE_MODE=1; shift ;;
    --rates)
      shift; [[ $# -gt 0 && -f "$1" ]] || arg_err "--rates wants an existing rates file"
      RATES_FILE="$1"; shift ;;
    --flat-rate)
      shift; [[ $# -gt 0 && "$1" =~ ^[0-9]+(\.[0-9]+)?$ && "$1" != 0 ]] || arg_err "--flat-rate wants positive seconds per mutant"
      FLAT_RATE="$1"; shift ;;
    --slice-max)
      shift; [[ $# -gt 0 && "$1" =~ ^[1-9][0-9]*$ ]] || arg_err "--slice-max wants whole seconds"
      SLICE_MAX="$1"; shift ;;
    --emit-patches)
      shift; [[ $# -gt 0 ]] || arg_err "--emit-patches requires a directory"
      [[ $SEEN_EMIT -eq 0 ]] || arg_err "--emit-patches given twice: '$EMIT_FIRST' and '$1' — run separate invocations"
      EMIT_DIR="$1"; EMIT_FIRST="$1"; SEEN_EMIT=1; shift ;;
    --targets)
      shift; [[ $# -gt 0 ]] || arg_err "--targets requires a file"
      [[ $SEEN_TARGETS -eq 0 ]] || arg_err "--targets given twice — run separate invocations"
      [[ -f "$1" ]] || arg_err "--targets: no such file: $1"
      TARGETS_FILE="$1"; SEEN_TARGETS=1; shift ;;
    --ledger)
      shift; [[ $# -gt 0 ]] || arg_err "--ledger requires a file"
      [[ $SEEN_LEDGER -eq 0 ]] || arg_err "--ledger given twice — run separate invocations"
      [[ -f "$1" ]] || arg_err "--ledger: no such file: $1"
      LEDGER_FILE="$1"; SEEN_LEDGER=1; shift ;;
    --list|--dry-run)
      LIST_ONLY=1; shift ;;
    --list-targets)
      TARGETS_ONLY=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      arg_err "unknown flag: $1" ;;
  esac
done

[[ $SLICE_MODE -eq 0 || -n "$FLAT_RATE" ]] || arg_err "--slice needs --flat-rate <seconds per mutant for a target with no row>"
[[ -z "$TIER" || $SEEN_CHANGED -eq 1 ]] || arg_err "--tier needs --changed <ref>: a tier is a property of a change"
[[ -z "$MERGED_SINCE" || $SEEN_CHANGED -eq 0 ]] || arg_err "--merged-since is a selection of its own: not with --changed or --tier"
FILTER_ACTIVE=0
[[ "$MODE" != "tier1" || -n "$FILTER_APP" || -n "$FILTER_FILE" || -n "$FILTER_FAMILY" \
   || $TOUCH_MODE -eq 1 || -n "$SHARD_I" || -n "$MERGED_SINCE" ]] && FILTER_ACTIVE=1
# The OBSOLETE-exemption refusal holds on an unfiltered run, a --shard-only run (ADR-053), and a --file or --changed run:
# each of those runs a mutant against the very owning tests the unfiltered run would, so a ledgered mutant killed in ANY
# of them is killed in the unfiltered run too. A row is judged only when its mutant was run, so a --file or --changed
# run reports the obsolete rows of the files it covers and nothing else. --app and --family keep it off (a narrowed
# exploratory run is not a verdict).
OBSOLETE_ENFORCED=0
[[ "$MODE" == "tier1" && -z "$FILTER_APP" && -z "$FILTER_FAMILY" ]] && OBSOLETE_ENFORCED=1

filter_label() {
  local parts=()
  [[ "$MODE" != "tier1" ]] && parts+=("set=$MODE")
  [[ -n "$FILTER_APP" ]] && parts+=("app=$FILTER_APP")
  [[ -n "$FILTER_FILE" ]] && parts+=("file=$FILTER_FILE")
  [[ -n "$FILTER_FAMILY" ]] && parts+=("family=$FILTER_FAMILY")
  [[ $TOUCH_MODE -eq 1 ]] && parts+=("$TOUCH_DESC")
  [[ -n "$TIER" ]] && parts+=("tier=$TIER")
  [[ -n "$MERGED_SINCE" ]] && parts+=("merged-since=$MERGED_SINCE")
  [[ -n "$SHARD_I" && $SLICE_MODE -eq 0 ]] && parts+=("shard=${SHARD_I}/${SHARD_N}")
  [[ $SLICE_MODE -eq 1 ]] && parts+=("slice=${SHARD_I}/${SHARD_N}")
  local IFS=', '
  echo "${parts[*]}"
}

# ── header preflight (ALWAYS, even under a filter) ───────────────────────────
# Same discipline as scripts/sabotage.sh calling sabotage_lint.sh first: a
# malformed watch-list or ledger row is a latent bug wherever it sits, and the
# check costs milliseconds, so narrowing the run never lowers this protection.
# (--list-targets only reads the rows for scripts/counts; the lint is its own manifest step and the
# elixir script behind it costs ~9 s, which would put it on every `quick`.)
if [[ $TARGETS_ONLY -eq 0 ]]; then
  "$REPO_ROOT/scripts/mutation_lint.sh" --targets "$TARGETS_FILE" --ledger "$LEDGER_FILE" \
    || fail "preflight failed (see above) — no mutant was applied"
fi

# ── the target set ───────────────────────────────────────────────────────────
# Rows are `relpath \t app \t test_files`. Tier-1 rows come from the committed
# watch-list; corpus rows are DERIVED from the sabotage headers, so the
# owning-test mapping is the one the sabotage corpus already proves.
TARGET_ROWS="$WORK/targets"
: > "$TARGET_ROWS"

read_tier1_targets() {
  grep -v '^[[:space:]]*#' "$TARGETS_FILE" | grep -v '^[[:space:]]*$' | cut -f1-3
}

derive_corpus_targets() {
  local p app tf
  local raw="$WORK/corpus_raw"; : > "$raw"
  for p in "$SABOTAGE_DIR"/*.patch; do
    [[ -e "$p" ]] || continue
    app="$(sed -n 's/^# APP: //p' "$p" | head -1)"
    tf="$(sed -n 's/^# TEST_FILES: //p' "$p" | head -1)"
    [[ -n "$app" && -n "$tf" ]] || continue
    # A PIPELINE, deliberately not `while read … < <(process substitution)`. The
    # process-substitution form ABORTED this loop with SIGABRT (exit 134) partway
    # through the 328 patches, silently and with no diagnosable error — bash holds a
    # process substitution's descriptor until the enclosing FUNCTION returns, so the
    # per-iteration substitutions accumulate for the whole loop. A pipeline's
    # descriptors are reaped each iteration. Measured, not theorised: --corpus --list
    # went from exit 134 with 1 line of output to exit 0 with 2852 mutants listed.
    sed -n 's|^+++ b/||p' "$p" | sed 's/\t.*//' \
      | awk -v app="$app" -v tf="$tf" \
          'index($0, "/lib/") > 0 && /\.ex$/ { print $0 "\t" app "\t" tf }' >> "$raw"
  done
  # One row per (file, app), owning tests = the UNION of every patch's TEST_FILES.
  sort -u "$raw" | awk -F'\t' '
    { key = $1 "\t" $2
      n = split($3, parts, " ")
      for (i = 1; i <= n; i++) if (!((key SUBSEP parts[i]) in seen)) {
        seen[key SUBSEP parts[i]] = 1
        union[key] = (key in union) ? union[key] " " parts[i] : parts[i]
      }
      if (!(key in order)) { order[key] = ++c; keys[c] = key }
    }
    END { for (i = 1; i <= c; i++) print keys[i] "\t" union[keys[i]] }'
}

case "$MODE" in
  tier1)  read_tier1_targets >> "$TARGET_ROWS" ;;
  corpus) derive_corpus_targets >> "$TARGET_ROWS" ;;
  all)    { read_tier1_targets; derive_corpus_targets; } | awk -F'\t' '
             { key = $1 "\t" $2
               n = split($3, parts, " ")
               for (i = 1; i <= n; i++) if (!((key SUBSEP parts[i]) in seen)) {
                 seen[key SUBSEP parts[i]] = 1
                 union[key] = (key in union) ? union[key] " " parts[i] : parts[i]
               }
               if (!(key in order)) { order[key] = ++c; keys[c] = key }
             }
             END { for (i = 1; i <= c; i++) print keys[i] "\t" union[keys[i]] }' >> "$TARGET_ROWS" ;;
esac

# --list-targets: the (file, app) rows of the selected MODE, and nothing else (no owner derivation, no
# enumeration, no DB: ~1 s). scripts/counts reads the watch-list / corpus target counts from here so
# CLAUDE.md's numbers come from the one derivation this script owns, never a second copy of it.
if [[ $TARGETS_ONLY -eq 1 ]]; then
  cut -f1,2 "$TARGET_ROWS"
  echo "MUTATION TARGETS: $(grep -c '' "$TARGET_ROWS" || true) ($MODE)"
  exit 0
fi

# ── owning-test derivation (issue #20) ───────────────────────────────────────
# One engine call per app (it parses that app's test files once), then each
# row's owning tests become declared ∪ derived, declared order first.
DERIVED="$WORK/derived"   # relpath \t app \t test_file, derived-only additions
: > "$DERIVED"
for d_app in $(cut -f2 "$TARGET_ROWS" | sort -u); do
  [[ -d "$REPO_ROOT/$d_app/test" ]] || continue
  # shellcheck disable=SC2046  # relpaths never contain whitespace (lint-enforced rows)
  (cd "$REPO_ROOT" && elixir "$ENGINE" owners "$d_app" \
      $(awk -F'\t' -v a="$d_app" '$2 == a { print $1 }' "$TARGET_ROWS")) \
    > "$WORK/owners.$d_app" 2>"$WORK/owners.err" \
    || { cat "$WORK/owners.err"; fail "engine could not derive owning tests for app $d_app"; }
  awk -F'\t' -v a="$d_app" '{ print $1 "\t" a "\t" $2 }' "$WORK/owners.$d_app" >> "$DERIVED"
done
# FILENAME, not the FNR == NR idiom: with nothing derived the first file is empty
# and FNR == NR would swallow every target row as a derivation.
awk -F'\t' '
  FILENAME == ARGV[2] { add[$1 "\t" $2] = add[$1 "\t" $2] " " $3; next }
  { key = $1 "\t" $2; out = $3; n = split($3, have, " ")
    for (i = 1; i <= n; i++) seen[key SUBSEP have[i]] = 1
    m = split(add[key], extra, " ")
    for (i = 1; i <= m; i++) if (!((key SUBSEP extra[i]) in seen)) {
      seen[key SUBSEP extra[i]] = 1; out = out " " extra[i]
      print key "\t" extra[i] > dfile
    }
    print key "\t" out }' dfile="$WORK/derived.new" "$DERIVED" "$TARGET_ROWS" > "$WORK/targets.union"
mv "$WORK/targets.union" "$TARGET_ROWS"
touch "$WORK/derived.new"; mv "$WORK/derived.new" "$DERIVED"

derived_for() { # derived_for <relpath> <app> -> space-separated derived additions
  awk -F'\t' -v r="$1" -v a="$2" '$1 == r && $2 == a { printf "%s%s", sep, $3; sep = " " }' "$DERIVED"
}

# Apply the target-level filters (app / file / --changed).
# The tiers (scripts/break_tiers.py): one process answers for every row; it failing is this run failing, never "nothing selected".
FILTERED_ROWS="$WORK/targets_filtered"
: > "$FILTERED_ROWS"
if [[ -n "$TIER" || -n "$MERGED_SINCE" ]]; then
  if [[ -n "$TIER" ]]; then tier_args=(--changed "$CHANGED_FIRST"); else tier_args=(--merged-since "$MERGED_SINCE"); fi
  cut -f1 "$TARGET_ROWS" | sort -u | python3 -I "$REPO_ROOT/scripts/break_tiers.py" targets "${tier_args[@]}" > "$WORK/tiers" \
    || fail "the tiers could not be read (see above) — no mutant was applied"
  cut -f1 "$WORK/tiers" > "$WORK/tier_paths"
fi
while IFS=$'\t' read -r relpath app tests; do
  [[ -n "$relpath" ]] || continue
  [[ -z "$FILTER_APP" || "$app" == "$FILTER_APP" ]] || continue
  [[ -z "$FILTER_FILE" || "$relpath" == "$FILTER_FILE" ]] || continue
  if [[ -n "$TIER" || -n "$MERGED_SINCE" ]]; then
    grep -qxF "$relpath" "$WORK/tier_paths" || continue
  elif [[ $TOUCH_MODE -eq 1 ]]; then
    grep -qxF "$relpath" "$TOUCH_SET" || continue
  fi
  printf '%s\t%s\t%s\n' "$relpath" "$app" "$tests" >> "$FILTERED_ROWS"
done < "$TARGET_ROWS"

target_count=$(grep -c '' "$FILTERED_ROWS" || true)
grand_targets=$(grep -c '' "$TARGET_ROWS" || true)
[[ "$grand_targets" -gt 0 ]] || fail "no targets in the selected set ($MODE) — nothing to certify"

# ── enumerate mutants for the selected targets ───────────────────────────────
# Mutant rows: relpath \t line \t col \t family \t from \t to \t line_sha12 \t app \t tests
MUTANTS="$WORK/mutants"

while IFS=$'\t' read -r relpath _app _tests; do
  [[ -z "$relpath" || -f "$REPO_ROOT/$relpath" ]] || fail "target file does not exist: $relpath"
done < "$FILTERED_ROWS"
# ONE engine call lists every file: a VM start per target made the listing (and each plan that asks for it) take a minute.
SITES="$WORK/sites"
: > "$SITES"
if [[ "$target_count" -gt 0 ]]; then
  # shellcheck disable=SC2046  # relpaths never contain whitespace (lint-enforced rows)
  (cd "$REPO_ROOT" && elixir "$ENGINE" list $(cut -f1 "$FILTERED_ROWS" | sort -u)) > "$SITES" 2>"$WORK/sites.err" \
    || { cat "$WORK/sites.err"; fail "engine could not enumerate the selected targets (the message above names the file)"; }
fi
# In the order of the target rows, a target's own sites in the engine's order; a file listed for two apps gives its sites to both.
awk -F'\t' -v fam="$FILTER_FAMILY" '
  FILENAME == ARGV[1] { if ($1 != "" && (fam == "" || $4 == fam)) site[$1, ++n[$1]] = $0; next }
  $1 != "" { for (i = 1; i <= n[$1]; i++) print site[$1, i] "\t" $2 "\t" $3 }' "$SITES" "$FILTERED_ROWS" > "$MUTANTS"
: > "$WORK/mutants_deferred"
if [[ -n "$TIER" ]]; then
  # Before the merge: the mutants whose line is in a part of the file the change edits. A target of $WORK/tiers without a readable
  # line list keeps all of them.
  mv "$MUTANTS" "$WORK/mutants_all"; : > "$MUTANTS"
  awk -F'\t' -v before="$MUTANTS" -v after="$WORK/mutants_deferred" '
    FILENAME == ARGV[1] { spec[$1] = $2; next }
    { keep = (spec[$1] !~ /^(none|[0-9]+-[0-9]+(,[0-9]+-[0-9]+)*)$/); m = split(spec[$1], part, ",")
      for (i = 1; !keep && i <= m; i++) if (split(part[i], e, "-") == 2 && $2 + 0 >= e[1] + 0 && $2 + 0 <= e[2] + 0) keep = 1
      print > (keep ? before : after) }' "$WORK/tiers" "$WORK/mutants_all"
  [[ $(( $(grep -c '' "$MUTANTS") + $(grep -c '' "$WORK/mutants_deferred") )) -eq $(grep -c '' "$WORK/mutants_all") ]] \
    || fail "the mutants before and after the merge do not add up to the selection"
  awk -F'\t' 'FILENAME == ARGV[1] { have[$1] = 1; next } $1 in have' "$MUTANTS" "$FILTERED_ROWS" > "$WORK/rows_before"
  mv "$WORK/rows_before" "$FILTERED_ROWS"; target_count=$(grep -c '' "$FILTERED_ROWS" || true)
fi
deferred_line() {
  [[ -z "$TIER" ]] || echo "MUTATION DEFERRED: $(grep -c '' "$WORK/mutants_deferred" || true) mutants of this change run after the merge (not run here, not passed)"
}

total_mutants=$(grep -c '' "$MUTANTS" || true)

# Deterministic shard partition over the stable mutant order.
SLICE_PLAN=""
if [[ -n "$SHARD_I" && $SLICE_MODE -eq 1 ]]; then
  # Cost-balanced slices: n contiguous runs of the mutant order, the smallest per-run bound (seconds) at which a greedy fill
  # needs at most n runs. A mutant costs its target's rate in the rates table, `--flat-rate` without a row. Pure function of
  # (mutant list, rates, n): deterministic; every mutant lands in exactly one run. $WORK/slice.plan = each slice's estimate.
  awk -F'\t' -v i="$SHARD_I" -v n="$SHARD_N" -v flat="$FLAT_RATE" -v max="$SLICE_MAX" -v plan="$WORK/slice.plan" -v rates="$RATES_FILE" \
    -f "$REPO_ROOT/scripts/mutation/slice.awk" "$MUTANTS" > "$WORK/mutants.shard"
  mv "$WORK/mutants.shard" "$MUTANTS"
  SLICE_PLAN="$(head -1 "$WORK/slice.plan")"; [[ -z "$SLICE_MAX" ]] || SLICE_FITS="$(tail -1 "$WORK/slice.plan")"
elif [[ -n "$SHARD_I" ]]; then
  awk -F'\t' -v i="$SHARD_I" -v n="$SHARD_N" \
    '{ if ((NR - 1) % n == i - 1) print }' "$MUTANTS" > "$WORK/mutants.shard"
  mv "$WORK/mutants.shard" "$MUTANTS"
fi

sel_mutants=$(grep -c '' "$MUTANTS" || true)

# ── --list / --dry-run ───────────────────────────────────────────────────────
if [[ $LIST_ONLY -eq 1 ]]; then
  if [[ $FILTER_ACTIVE -eq 1 ]]; then
    echo "MUTATION SELECTION (FILTERED: $(filter_label)) — $sel_mutants mutants over $target_count target(s):"
  else
    echo "MUTATION SELECTION (default: tier-1 watch-list) — $sel_mutants mutants over $target_count target(s):"
  fi
  awk -F'\t' '{ printf "  %-60s %s:%s %-7s %s -> %s\n", $1, $2, $3, $4, $5, $6 }' "$MUTANTS"
  echo ""
  awk -F'\t' '{ n[$1]++ } END { for (f in n) printf "  %-60s %d mutants\n", f, n[f] }' "$MUTANTS" | sort
  echo ""
  echo "Owning tests derived beyond the declared set (issue #20 — back-reference or MUTATION_OWNS):"
  while IFS=$'\t' read -r relpath app _tests; do
    extra="$(derived_for "$relpath" "$app")"
    [[ -n "$extra" ]] && printf '  %s (%s)\n     + %s\n' "$relpath" "$app" "$extra"
  done < "$FILTERED_ROWS"
  echo ""
  if [[ $SLICE_MODE -eq 1 ]]; then
    echo "SLICE PLAN n=$SHARD_N (estimated seconds per slice, rates $(basename "$RATES_FILE"), flat $FLAT_RATE s for a target with no row): $SLICE_PLAN"
    [[ -z "$SLICE_MAX" ]] || echo "SLICE COUNT: $SLICE_FITS slice(s) of at most $SLICE_MAX s"
    echo ""
  fi
  awk -F'\t' '{ n[$1]++ } END { for (f in n) printf "  deferred to after the merge: %s (%d mutants)\n", f, n[f] }' "$WORK/mutants_deferred" | sort
  deferred_line
  echo "MUTATION SELECTION: $sel_mutants of $total_mutants mutants selected (dry-run — nothing applied)"
  exit 0
fi

# An empty selection certifies nothing — never a silent green.
if [[ "$sel_mutants" -eq 0 ]]; then
  fail "selection is empty ($sel_mutants mutants over $target_count target(s)) for filter [$(filter_label)] — nothing to certify"
fi

# ── ledger (exemptions) ──────────────────────────────────────────────────────
# Key: relpath | line_sha12 | col | family | from>to — pinned on the LINE'S
# CONTENT, never its number, so lines may move but not change.
LEDGER_KEYS="$WORK/ledger_keys"
: > "$LEDGER_KEYS"
LEDGER_REASONS="$WORK/ledger_reasons"
: > "$LEDGER_REASONS"
if [[ -f "$LEDGER_FILE" ]]; then
  while IFS=$'\t' read -r relpath lsha col family mutation class reason; do
    [[ -n "${relpath:-}" ]] || continue
    [[ "$relpath" == \#* ]] && continue
    printf '%s|%s|%s|%s|%s\n' "$relpath" "$lsha" "$col" "$family" "$mutation" >> "$LEDGER_KEYS"
    printf '%s|%s|%s|%s|%s\t%s\t%s\n' "$relpath" "$lsha" "$col" "$family" "$mutation" "$class" "$reason" \
      >> "$LEDGER_REASONS"
  done < <(grep -v '^[[:space:]]*#' "$LEDGER_FILE" | grep -v '^[[:space:]]*$')
fi

ledger_lookup() { # ledger_lookup <key> -> "class<TAB>reason" or empty
  grep -F "$1"$'\t' "$LEDGER_REASONS" 2>/dev/null | head -1 | cut -f2-
}

# ── run ──────────────────────────────────────────────────────────────────────
if [[ $FILTER_ACTIVE -eq 1 ]]; then
  echo "MUTATION GATE: FILTERED run — $sel_mutants of $total_mutants mutants over $target_count target(s) [$(filter_label)]"
  echo "  (a filtered run certifies ONLY this subset; full coverage needs an unfiltered/background run)"
  deferred_line
else
  echo "MUTATION GATE: tier-1 run — $sel_mutants mutants over $target_count target(s)"
fi

run_tests() { # run_tests <app> <tests> <phase> <target> <outfile>
  local app="$1" tests="$2" phase="$3" target="$4" out="$5"
  (
    cd "$REPO_ROOT/$app" || exit 97
    export MUT_TEST_FILES="$tests" MUT_PHASE="$phase" MUT_TARGET="$target"
    eval "$RUNNER"
  ) > "$out" 2>&1 < /dev/null &
  # In the background and waited for, so that a signal is acted on now and not when the tests end.
  TEST_PID=$!
  local rc
  wait "$TEST_PID"; rc=$?
  TEST_PID=""
  return $rc
}

# A red baseline names what is red: every failure block ExUnit printed (`N) test …` through its stack trace), the seed
# the run used and the `Result:` line. ExUnit prints the failures BEFORE the summary, so the last lines of the output
# alone do not name the test. Output with no failure block (a compile error, a crash) falls back to its last 30 lines.
print_red_baseline() { # print_red_baseline <outfile>
  if has_test_failures "$1"; then
    awk '
      /^Running ExUnit with seed/ { print }
      /^[[:space:]]*[0-9]+\) test/ { show = 1 }
      /^Finished in/ { show = 0 }
      show { print }
      /^Result:|^Failed:/ { print }
    ' "$1"
  else
    tail -30 "$1"
  fi
}

# A KILL requires a NAMED test failure header (contract 2).
has_test_failures() { grep -qE '^[[:space:]]*[0-9]+\) test' "$1"; }
first_failure_name() {
  grep -E '^[[:space:]]*[0-9]+\) test' "$1" | head -1 | sed 's/^[[:space:]]*[0-9]*) //'
}

SURVIVOR_LOG="$WORK/survivors"; : > "$SURVIVOR_LOG"
REFUSED_LOG="$WORK/build_refused"; : > "$REFUSED_LOG"
EVIDENCE="$WORK/evidence"; : > "$EVIDENCE"
# Ledger keys whose mutant was KILLED this run — i.e. exemptions that are no
# longer needed. On an UNFILTERED run these are refused: an exemption kept past
# the test that closed it is exactly the rot the content-pinning exists to stop.
OBSOLETE="$WORK/obsolete"; : > "$OBSOLETE"

current_target=""
snapshot=""
baseline_sha=""

# Per-target wall clock (seconds per mutant), so a slow or CANCELLED Actions log carries the evidence that
# `scripts/mutation/rates.tsv` is updated from. Each mutant's slice is the time since the previous mutant ended, so a
# target's baseline run lands on its first mutant. The line is printed when a target is done (a job cancelled for time
# never reaches the report) and again for every target in the report.
TIMING="$WORK/timing"; : > "$TIMING"
timing_mark=$SECONDS
timing_line() {
  awk -F'\t' -v t="$1" '$1 == t { n++; s += $2 } END { if (n) printf "%s %.1f (%d mutants, %ds)\n", t, s / n, n, s }' "$TIMING"
}

while IFS=$'\t' read -r relpath line col family from to lsha app tests; do
  [[ -n "$relpath" ]] || continue
  require_tree "$app" "$relpath"

  # New target → snapshot it and prove its owning suite is GREEN unmutated.
  if [[ "$relpath" != "$current_target" ]]; then
    [[ -z "$current_target" ]] || echo "    seconds per mutant: $(timing_line "$current_target")"
    current_target="$relpath"
    snapshot="$WORK/snapshot.$(echo "$relpath" | tr '/' '_')"
    cp "$REPO_ROOT/$relpath" "$snapshot"
    SNAPSHOT_B64="$(base64 < "$REPO_ROOT/$relpath")"
    baseline_sha="$(shasum -a 256 "$REPO_ROOT/$relpath" | cut -d' ' -f1)"

    echo ""
    echo "==> target $relpath (app: $app)"
    echo "    owning tests: $tests"
    extra="$(derived_for "$relpath" "$app")"
    [[ -n "$extra" ]] && echo "    (derived, issue #20: $extra)"

    base_out="$WORK/baseline.$(echo "$relpath" | tr '/' '_').out"
    if ! run_tests "$app" "$tests" baseline "$relpath" "$base_out"; then
      print_red_baseline "$base_out"
      # the whole output is kept: the excerpt above leaves out the log lines that say WHY a test failed
      local_red="$REPO_ROOT/_ci/logs/mutation_red_baseline_$(basename "$relpath").log"
      if mkdir -p "$REPO_ROOT/_ci/logs" && cp "$base_out" "$local_red"; then echo "    full output of the red baseline: $local_red"; fi
      fail "$relpath: the owning suite is RED before any mutation — every mutant would score as KILLED against it (contract 1). Fix the suite; do not run the gate over a red baseline."
    fi
    echo "    baseline: GREEN (contract 1 — mutants are scored against a passing suite)"
  fi

  mut_id="$relpath@${line}:${col} $family $from->$to"
  key="$relpath|$lsha|$col|$family|$from>$to"

  INFLIGHT_TARGET="$relpath"
  INFLIGHT_SNAPSHOT="$snapshot"

  if ! (cd "$REPO_ROOT" && elixir "$ENGINE" apply "$relpath" "$line" "$col" "$from" "$to") >"$WORK/apply.out" 2>&1; then
    cat "$WORK/apply.out"
    restore_target "$relpath" "$snapshot"
    INFLIGHT_TARGET=""; INFLIGHT_SNAPSHOT=""
    fail "$mut_id: engine refused to apply the mutant (stale site?)"
  fi

  out="$WORK/mutant.$(echo "$relpath" | tr '/' '_').${line}_${col}_${family}.out"
  run_tests "$app" "$tests" mutant "$relpath" "$out"
  status=$?

  # Restore BEFORE judging, so a failed assertion never strands a mutated tree.
  restore_target "$relpath" "$snapshot"
  INFLIGHT_TARGET=""; INFLIGHT_SNAPSHOT=""
  require_tree "$app" "$relpath"
  printf '%s\t%d\n' "$relpath" $((SECONDS - timing_mark)) >> "$TIMING"; timing_mark=$SECONDS

  after_sha="$(shasum -a 256 "$REPO_ROOT/$relpath" | cut -d' ' -f1)"
  [[ "$after_sha" == "$baseline_sha" ]] \
    || fail "$mut_id: SHA-256 mismatch after restore — residue left behind (contract 3)"

  if [[ $status -eq 0 ]]; then
    # SURVIVED — the owning suite cannot tell this mutant from the real code.
    reason="$(ledger_lookup "$key")"
    if [[ -n "$reason" ]]; then
      exempted=$((exempted + 1))
      echo "    SURVIVED (ledger-exempt: $(cut -f1 <<<"$reason")) $family $from->$to at ${line}:${col}"
    else
      survived=$((survived + 1))
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$relpath" "$line" "$col" "$family" "$from" "$to" "$lsha" "$app" "$tests" >> "$SURVIVOR_LOG"
      echo "    *** SURVIVED (UNEXEMPT) $family $from->$to at ${line}:${col}"
    fi
  elif has_test_failures "$out"; then
    killed=$((killed + 1))
    if grep -qxF "$key" "$LEDGER_KEYS"; then
      printf '%s\n' "$key" >> "$OBSOLETE"
    fi
    kname="$(first_failure_name "$out")"
    echo "    killed by: $kname"
    printf '%s\t%s:%s\t%s\t%s>%s\t%s\n' "$relpath" "$line" "$col" "$family" "$from" "$to" "$kname" >> "$EVIDENCE"
  elif [[ $status -gt 128 ]]; then
    # Ended by a signal (out of memory, a cancelled job): neither a test nor the compiler said anything about this mutant.
    no_verdict=$((no_verdict + 1))
    echo "    *** NO VERDICT (the test process was ended by signal $((status - 128)), and no test had failed) $family $from->$to at ${line}:${col}"
  else
    # Non-zero exit with NO named test failure: the mutant never reached a test,
    # the COMPILER rejected it (contract 2). Correct-by-construction, so no test
    # owes anything — but it is NOT a kill, because crediting the suite for the
    # compiler's work is this gate's false-green mode.
    build_refused=$((build_refused + 1))
    printf '%s\t%s:%s\t%s\t%s>%s\n' "$relpath" "$line" "$col" "$family" "$from" "$to" >> "$REFUSED_LOG"
    echo "    BUILD-REFUSED (the compiler rejects this mutant — correct-by-construction, not scored as a kill) $family $from->$to at ${line}:${col}"
  fi
done < "$MUTANTS"

# ── survivor patches (the promotion path into the sabotage corpus) ───────────
if [[ -n "$EMIT_DIR" && -s "$SURVIVOR_LOG" ]]; then
  mkdir -p "$EMIT_DIR"
  n=0
  while IFS=$'\t' read -r relpath line col family from to lsha app tests; do
    n=$((n + 1))
    slug="$(basename "${relpath%.ex}" | tr '._' '-')-l${line}c${col}-$(echo "$family" | tr 'A-Z' 'a-z')"
    patch="$EMIT_DIR/$(printf '%03d' "$n")-survivor-$slug.patch"
    snap="$WORK/emit.$(echo "$relpath" | tr '/' '_')"
    cp "$REPO_ROOT/$relpath" "$snap"
    (cd "$REPO_ROOT" && elixir "$ENGINE" apply "$relpath" "$line" "$col" "$from" "$to") >/dev/null 2>&1
    {
      echo "# SABOTAGE: mutation-gate SURVIVOR — $relpath:$line ($family $from -> $to)."
      echo "# The owning suite ($tests) does NOT kill this mutation. This patch is NOT"
      echo "# a shipped sabotage yet: write the test that kills it, put that test's name in"
      echo "# MUST_FAIL, re-run scripts/mutate.sh --file $relpath to confirm the mutant now"
      echo "# dies, and only then move this file into scripts/sabotages/."
      echo "# APP: $app"
      echo "# TEST_FILES: $tests"
      echo "# MUST_FAIL: TODO — name the test that kills this mutant (the gate refuses a TODO)"
      (cd "$REPO_ROOT" && git diff -- "$relpath")
    } > "$patch"
    cp "$snap" "$REPO_ROOT/$relpath"
  done < "$SURVIVOR_LOG"
  echo ""
  echo "MUTATION GATE: wrote $n survivor patch(es) to $EMIT_DIR (promotion path: write the test, fill MUST_FAIL, move into scripts/sabotages/)"
fi

# ── report ───────────────────────────────────────────────────────────────────
scored=$((killed + survived + exempted))
echo ""
echo "── mutation report ──────────────────────────────────────────────────────"
echo "  targets           : $target_count"
echo "  mutants run       : $sel_mutants"
echo "  killed            : $killed"
echo "  survived (unexempt): $survived"
echo "  survived (ledger) : $exempted"
echo "  build-refused     : $build_refused   [compiler rejects the mutant — not scored as kills, contract 2]"
[[ $no_verdict -eq 0 ]] || echo "  no verdict        : $no_verdict   [the test process was ended by a signal, contract 6]"
if [[ -s "$TIMING" ]]; then
  # one line per target, in the column order of scripts/mutation/rates.tsv: path, seconds per mutant
  while IFS= read -r t; do
    echo "  seconds per mutant: $(timing_line "$t")"
  done < <(cut -f1 "$TIMING" | awk '!seen[$0]++')
fi
if [[ $scored -gt 0 ]]; then
  echo "  mutation score    : $((killed * 100 / scored))% of scored mutants killed by their OWNING tests"
fi

if [[ -s "$EVIDENCE" ]]; then
  echo ""
  echo "── which test actually guards which line ────────────────────────────────"
  awk -F'\t' '{ printf "  %s %s %s %s\n     killed by: %s\n", $1, $2, $3, $4, $5 }' "$EVIDENCE"
fi

if [[ -s "$REFUSED_LOG" ]]; then
  echo ""
  echo "── BUILD-REFUSED mutants — the compiler rejects them, so no test owes a kill ──"
  awk -F'\t' '{ printf "  %s %s %s %s\n", $1, $2, $3, $4 }' "$REFUSED_LOG"
fi

if [[ -s "$SURVIVOR_LOG" ]]; then
  echo ""
  echo "── SURVIVORS (unexempt) — each is a hole next to a guarantee this repo claims ──"
  while IFS=$'\t' read -r relpath line col family from to lsha app tests; do
    echo "  $relpath:$line:$col  $family  $from -> $to"
    echo "     owning tests that FAILED to notice: $tests"
    echo "     source: $(sed -n "${line}p" "$REPO_ROOT/$relpath")"
    echo "     ledger key (if genuinely equivalent): $relpath	$lsha	$col	$family	$from>$to"
  done < "$SURVIVOR_LOG"
  echo ""
  echo "Close a survivor ONE of two honest ways:"
  echo "  (a) write the test that kills it (then --emit-patches promotes it to a committed sabotage), or"
  echo "  (b) if the mutation is genuinely EQUIVALENT (no behaviour change), add the printed"
  echo "      ledger key to scripts/mutation/ledger.tsv with class EQUIVALENT and a reason."
  echo "Never widen the owning-test set to make a survivor disappear — that hides the hole."
  fail "$survived mutant(s) survived their owning tests with no ledger entry (contract 4)"
fi

if [[ -s "$OBSOLETE" && $OBSOLETE_ENFORCED -eq 1 ]]; then
  echo ""
  echo "── OBSOLETE ledger entries — the mutant is now KILLED, the exemption is dead weight ──"
  while IFS= read -r k; do
    echo "  $k"
    echo "     $(ledger_lookup "$k" | cut -f1): $(ledger_lookup "$k" | cut -f2 | cut -c1-100)"
  done < "$OBSOLETE"
  echo ""
  echo "Delete these rows from $LEDGER_FILE. An exemption that outlives the gap it excused"
  echo "is how a ledger stops being a debt list and becomes a blindfold."
  fail "$(grep -c '' "$OBSOLETE") ledger entry(ies) are obsolete — their mutants are now killed"
fi

# Contract 6, from the counters of this process and not from the files of the work directory.
[[ $no_verdict -eq 0 ]] || fail "$no_verdict mutant(s) got no verdict: the test process was ended by a signal (contract 6)"
[[ $((killed + exempted + build_refused)) -eq $sel_mutants ]] \
  || fail "$((killed + exempted + build_refused)) of $sel_mutants planned mutants have a verdict that passes (contract 6)"

echo ""
if [[ $FILTER_ACTIVE -eq 1 ]]; then
  echo "MUTATION GATE: ALL PASSED ($killed killed, $exempted ledger-exempt — FILTERED: $(filter_label))"
else
  echo "MUTATION GATE: ALL PASSED ($killed of $scored scored mutants killed by their owning tests; $exempted ledger-exempt; byte-exact restores)"
fi
