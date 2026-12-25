#!/usr/bin/env bash
# scripts/sabotage.sh — WS-E E2i.1 sabotage harness (gate automation).
#
# Replays every SHIPPED gate sabotage as a committed patch and proves each still
# FLIPS its named tests — the standing anti-tautology ritual of the E1.4/E2.3
# (and every earlier) adversarial gate, converted from by-hand judgment into
# permanent infrastructure. For each scripts/sabotages/*.patch:
#
#   1. SHA-256 every file the patch touches (the byte-exact baseline),
#   2. apply the patch (git apply),
#   3. run `mix test <TEST_FILES>` in the patch's APP — the run MUST fail,
#   4. every MUST_FAIL substring MUST appear among the failed-test headers
#      (the named tests flipped — not just "something broke"),
#   5. revert (git apply -R) and re-SHA — byte-exact restore, zero residue.
#
# EXCEPTION, strictly ledgered (scripts/sabotages/BUILD_REFUSED.tsv): a patch whose mutation a named compile-time rule
# refuses at BUILD time cannot flip a test. A patch LISTED there is KILLED by the refusal — `KILLED (build refused:
# <substring>)` — when the build is refused and the compiler output contains the entry's required substring; it FAILS
# on a refusal without it (wrong refusal) and on a build that succeeds (a stale entry: the rule no longer refuses
# it), whatever the tests do. An UNLISTED patch whose build is refused fails exactly as before: no global leniency.
#
# Patch metadata lives in `# KEY: value` header lines inside each .patch
# (git apply ignores everything before the first `diff --git`):
#   APP:        the app dir to run tests in (samen_core | samen_web | ...)
#   TEST_FILES: space-separated test files (relative to APP) that hold the named tests
#   MUST_FAIL:  a substring of a test (or property) name that MUST be among the
#               failures (repeatable)
#
# ── SELECTION / FILTER MODES (additive; DEFAULT no-arg run is UNCHANGED) ──────
# With no flags this replays ALL patches, in filename order, exactly as before.
# Flags narrow the set — a FILTERED run certifies ONLY its subset; total
# coverage still requires a full (unfiltered) run, which at 212 patches exceeds
# the 600s single tool-call ceiling and so must be run BACKGROUNDED or in
# `--app`/`--range` CHUNKS (see docs/adr/ADR-045 §4.2). Different FLAGS compose
# as an intersection (e.g. --app + --range); repeating the SAME flag is an
# error — use two separate runs for two ranges.
#   --app <name>            only patches whose APP: header == <name>
#   --not-app <name>        only patches whose APP: header != <name> — the
#                             complement of --app, so `--app X` and `--not-app X`
#                             PARTITION the corpus (issue #30: the two lanes of
#                             scripts/sabotage-lanes.sh)
#   --range <lo>-<hi>       only patches whose FILENAME number (the NNN in
#   --from <lo> --to <hi>     NNN-slug.patch — stable, matches how we say
#                             "sabotage 205") is in [lo,hi] INCLUSIVE. --from/
#                             --to are an alternate spelling; a lone --from is
#                             lo..∞, a lone --to is 0..hi.
#   --touching <path>...    only patches whose touched-file set (the +++ b/…
#   --touching-file <file>    paths) INTERSECTS the given repo-relative paths
#                             (or the newline-separated paths in <file>).
#   --changed [<ref>]       derive the touched set from the UNION of `git diff
#                             --name-only <ref>` and `git ls-files --others
#                             --exclude-standard` (default ref: origin/main if it
#                             exists, else HEAD~1) — "certify the sabotages
#                             relevant to my diff". Selects patches touching any
#                             changed file. The untracked half is LOAD-BEARING:
#                             `git diff` never lists new files, so without it a
#                             batch that ADDS a module + its sabotages selects
#                             NONE of them (the A3 247/248/249 miss). The banner
#                             says `changed=<ref>+untracked` so the union is
#                             visible in the run's own output.
#   --shard <i>/<n>         a DETERMINISTIC 1-based partition of whatever the other filters
#                             selected (position mod n == i-1, in the listing's order): the n
#                             shards are disjoint and their union is the selection. The N-lane
#                             corpus (scripts/sabotage-lanes.sh) runs one shard per lane.
#   --tier before-merge     (with --changed) only the patches that meet what the change touches (scripts/break_tiers.py, ADR-053
#                             section 9): the patch file is added or edited, the change alters the test it names, or it edits a
#                             function or block the change edits. Every other one is DEFERRED: named by --list, counted by
#                             `SABOTAGE DEFERRED: n` (in --list and in the run), replayed after the merge, never called passed.
#   --merged-since <ref>    the after-merge selection: all of these, for every path any merge since <ref> touched, nothing deferred.
#   --list, --dry-run       print the SELECTED patch set (name + resolved APP,
#                             and the count) and EXIT — no patch is applied and
#                             no test runs. Fast proof of what a filter will run.
#
# The header preflight (scripts/sabotage_lint.sh) ALWAYS runs over ALL patches,
# even on a filtered run: a missing APP/TEST_FILES/MUST_FAIL header anywhere is
# a latent bug (the "patch 67 missing header aborts silently" class), so it is
# checked regardless of which subset was selected.
#
# A filtered run's success line is deliberately DISTINCT from the full-harness
# line so a partial run can never be mistaken for full certification, e.g.
#   SABOTAGE HARNESS: ALL PASSED (97 of 212 sabotages — FILTERED: app=samen_web)
# vs the full-run line:
#   SABOTAGE HARNESS: ALL PASSED (212 sabotages flipped their named tests; byte-exact restores)
#
# ── PROCESSED-vs-SELECTED ACCOUNTING (the harness must not over-report itself) ─
# A patch that does not do what it claims (its suite passes, its named test does not flip,
# its build is refused without an entry) FAILS the run and does not end it: the tree is
# as it was, the patches after it are replayed too, and the end of the run names every one:
#   SABOTAGE HARNESS: FAILED PATCHES (<k> of <m>): <patch> <patch> …
# A patch that will not apply, or that leaves residue, ends the run at once: nothing may
# run on a tree that is not as it was. Without the accounting below, such an abort three
# patches into a 34-patch selection printed
# output INDISTINGUISHABLE from full coverage of that selection. Two real runs were
# read that way: a `--touching` run that SELECTED 34 and EXERCISED 3 (aborted at
# `243-…`), and a full run that SELECTED 324 and EXERCISED 34 (aborted at `121-…`).
#
# The failing patch's NUMBER is no help, because the selection is iterated in the
# glob's LEXICOGRAPHIC order — `240-` sorts before `44-`, `121-` before `13-` — so
# "it died at 243" says nothing about how far the run got. (The order is deliberately
# left as-is: it is the order `--list` prints and the order every gate log records.)
#
# Therefore EVERY exit path — success and abort — prints
#   SABOTAGE HARNESS: PROCESSED <n> of <m> SELECTED
# and an abort additionally NAMES the patches that were never exercised. A failed patch is
# processed, not passed: `n == m` WITH the ALL PASSED line is the only shape that
# certifies the selection; `n < m` is an abort and says so in words. A reader (or a script grepping that line) can no longer mistake an early
# abort for coverage.
#
# Wiring: a permanent OPT-IN root ci.sh step, gated by SAMEN_SABOTAGE=1 (the
# WS-D generative probes run unconditionally; this one deliberately breaks the
# tree and re-runs targeted suites, so it is opt-in — gates run it explicitly).
# ci.sh invokes it with NO flags → the full run, unchanged. Direct invocation
# runs regardless of the env var.
#
# Later gates: add the new sabotage as a .patch here (headers + git diff),
# re-run this harness, and spend gate judgment ONLY on new vacuity hunting.
#
# Needs: local Postgres (the targeted suites are DB-backed). Exits non-zero when any
# sabotage fails to flip, fails to name its tests, or leaves residue — and on an
# unknown flag or an empty selection.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SABOTAGE_DIR="$REPO_ROOT/scripts/sabotages"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/samen_sabotage.XXXXXX")"

APPLIED_PATCH=""

# ── run accounting (see PROCESSED-vs-SELECTED in the header) ─────────────────
# SEL_COUNT stays -1 until a selection actually exists, so a failure BEFORE that
# (header preflight, no patches on disk) prints no accounting line it cannot honour.
SEL_COUNT=-1
PROCESSED=0
KILLED_BY_REFUSAL=0
FAILED_PATCHES=()
SELECTED_NAMES=""

cleanup() {
  # Never leave a sabotaged tree behind — revert the in-flight patch on ANY exit.
  if [[ -n "$APPLIED_PATCH" ]]; then
    echo "!! cleanup: reverting in-flight patch $APPLIED_PATCH"
    (cd "$REPO_ROOT" && git apply -R "$APPLIED_PATCH") || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT   # a failed patch does not end the run; an interrupted one does

# coverage_report <ABORT|OK> — say, on EVERY exit path, how much of the SELECTED
# set this run actually EXERCISED. An abort names what it never reached: silence
# there is what let two real runs be read as coverage they never had.
coverage_report() {
  [[ $SEL_COUNT -ge 0 ]] || return 0   # died before a selection existed — nothing to account for
  local mode="$1"
  local missed=$((SEL_COUNT - PROCESSED))
  echo "SABOTAGE HARNESS: PROCESSED $PROCESSED of $SEL_COUNT SELECTED"
  [[ "$mode" == "ABORT" ]] || return 0
  if [[ ${#FAILED_PATCHES[@]} -gt 0 ]]; then
    echo "SABOTAGE HARNESS: FAILED PATCHES (${#FAILED_PATCHES[@]} of $SEL_COUNT): ${FAILED_PATCHES[*]}"
  fi
  if [[ $missed -le 0 ]]; then
    echo "  (every selected patch was exercised; $((PROCESSED - ${#FAILED_PATCHES[@]})) of them passed)"
    return 0
  fi
  echo "  !! NOT COVERAGE: $missed of the $SEL_COUNT selected patches were NEVER EXERCISED."
  echo "     This run certifies ONLY the $((PROCESSED - ${#FAILED_PATCHES[@]})) patch(es) that passed above the failure."
  echo "     The failing patch's NUMBER is not progress: the run order is the glob's"
  echo "     LEXICOGRAPHIC order ('240-' sorts before '44-'), not numeric."
  echo "  NOT EXERCISED (the first is the patch that FAILED; the rest never ran):"
  if [[ -n "$SELECTED_NAMES" && -s "$SELECTED_NAMES" ]]; then
    tail -n +"$((PROCESSED + 1))" "$SELECTED_NAMES" | head -20 | sed 's/^/    - /'
    if [[ $missed -gt 20 ]]; then
      echo "    … and $((missed - 20)) more — re-run the same flags with --list for the full set."
    fi
  else
    echo "    (selection listing unavailable)"
  fi
  return 0
}

fail() {
  echo ""
  echo "SABOTAGE HARNESS: FAILED — $1"
  coverage_report ABORT
  exit 1
}

usage() {
  echo "Usage: sabotage.sh [--app <name>] [--not-app <name>] [--range <lo>-<hi> | --from <lo> --to <hi>]"
  echo "                   [--shard <i>/<n>] [--touching <path>... | --touching-file <file> | --changed [<ref>] [--tier before-merge] | --merged-since <ref>]"
  echo "                   [--list | --dry-run]"
  echo ""
  sed -n '22,52p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

arg_err() {
  echo "sabotage.sh: $1" >&2
  echo "" >&2
  echo "Run 'sabotage.sh --list' to preview a selection, or see the header of this" >&2
  echo "script for the full flag reference." >&2
  exit 2
}

meta() { # meta <patch> <key> -> values, one per line
  sed -n "s/^# $2: //p" "$1"
}

# touched_paths <patch> -> repo-relative paths the patch writes, one per line.
# Normalizes the plain-diff `+++ b/path<TAB>timestamp` form (6 patches ship this
# way) down to the bare path — so the SHA baseline actually hashes a real file
# (not a tab-suffixed non-path that silently skips the check) AND so --touching
# matching compares clean repo-relative paths.
touched_paths() { # touched_paths <patch>
  sed -n 's|^+++ b/||p' "$1" | sed 's/\t.*//'
}

sha_files() { # sha_files <listfile> <outfile>
  : > "$2"
  while IFS= read -r f; do
    shasum -a 256 "$REPO_ROOT/$f" >> "$2"
  done < "$1"
}

# ── BUILD_REFUSED ledger ─────────────────────────────────────────────────────
# scripts/sabotages/BUILD_REFUSED.tsv lists the patches whose mutation is refused AT BUILD TIME by a named compile-time
# rule (a DslError from a transformer): no test can flip, so the refusal itself is the kill — but ONLY for a listed
# patch, and only when the compiler output carries the entry's required substring. Its rows are validated by
# scripts/sabotage_lint.sh (run first, below). An unlisted patch whose build is refused still fails as ever.
LEDGER="$SABOTAGE_DIR/BUILD_REFUSED.tsv"
ledger_substring() { # ledger_substring <patch name> -> the required substring ("" when the patch is not listed)
  [[ -f "$LEDGER" ]] || return 0
  awk -F'\t' -v p="$1" '/^#/ { next } $1 == p { print $2; exit }' "$LEDGER"
}

# ── argument parsing ─────────────────────────────────────────────────────────
FILTER_APP=""
FILTER_NOT_APP=""
RANGE_LO=""
RANGE_HI=""
RANGE_ACTIVE=0
TOUCH_MODE=0
TOUCH_DESC=""
TOUCH_SET="$WORK/touch_set"
: > "$TOUCH_SET"
LIST_ONLY=0
SEEN_APP=0; APP_FIRST=""
SEEN_NOT_APP=0; NOT_APP_FIRST=""
SEEN_RANGE=0; RANGE_FIRST=""
SEEN_FROM=0; FROM_FIRST=""
SEEN_TO=0; TO_FIRST=""
SEEN_TOUCHING_FILE=0; TOUCHING_FILE_FIRST=""
SEEN_CHANGED=0; CHANGED_FIRST=""
SEEN_SHARD=0; SHARD_FIRST=""
SHARD_I=""; SHARD_N=""
TIER=""; MERGED_SINCE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      shift; [[ $# -gt 0 ]] || arg_err "--app requires a name"
      if [[ $SEEN_APP -eq 1 ]]; then
        arg_err "--app given twice: '$APP_FIRST' and '$1' — repeating the same flag is an error; run separate invocations for separate apps"
      fi
      FILTER_APP="$1"; APP_FIRST="$1"; SEEN_APP=1; shift ;;
    --not-app)
      shift; [[ $# -gt 0 ]] || arg_err "--not-app requires a name"
      if [[ $SEEN_NOT_APP -eq 1 ]]; then
        arg_err "--not-app given twice: '$NOT_APP_FIRST' and '$1' — repeating the same flag is an error"
      fi
      FILTER_NOT_APP="$1"; NOT_APP_FIRST="$1"; SEEN_NOT_APP=1; shift ;;
    --range)
      shift; [[ $# -gt 0 ]] || arg_err "--range requires <lo>-<hi>"
      if [[ "$1" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        if [[ $SEEN_RANGE -eq 1 ]]; then
          arg_err "--range given twice: '$RANGE_FIRST' and '$1' — repeating the same flag is an error; use two separate runs for two ranges"
        fi
        RANGE_LO="${BASH_REMATCH[1]}"; RANGE_HI="${BASH_REMATCH[2]}"; RANGE_ACTIVE=1
        RANGE_FIRST="$1"; SEEN_RANGE=1
      else
        arg_err "--range wants <lo>-<hi> (e.g. --range 200-212), got: $1"
      fi
      shift ;;
    --from)
      shift; [[ $# -gt 0 ]] || arg_err "--from requires a number"
      [[ "$1" =~ ^[0-9]+$ ]] || arg_err "--from wants a number, got: $1"
      if [[ $SEEN_FROM -eq 1 ]]; then
        arg_err "--from given twice: '$FROM_FIRST' and '$1' — repeating the same flag is an error; use two separate runs for two ranges"
      fi
      RANGE_LO="$1"; RANGE_ACTIVE=1; FROM_FIRST="$1"; SEEN_FROM=1; shift ;;
    --to)
      shift; [[ $# -gt 0 ]] || arg_err "--to requires a number"
      [[ "$1" =~ ^[0-9]+$ ]] || arg_err "--to wants a number, got: $1"
      if [[ $SEEN_TO -eq 1 ]]; then
        arg_err "--to given twice: '$TO_FIRST' and '$1' — repeating the same flag is an error; use two separate runs for two ranges"
      fi
      RANGE_HI="$1"; RANGE_ACTIVE=1; TO_FIRST="$1"; SEEN_TO=1; shift ;;
    --touching)
      shift
      [[ $# -gt 0 && "$1" != --* ]] || arg_err "--touching requires one or more repo-relative paths"
      local_paths=0
      while [[ $# -gt 0 && "$1" != --* ]]; do
        printf '%s\n' "$1" >> "$TOUCH_SET"; local_paths=$((local_paths + 1)); shift
      done
      TOUCH_MODE=1
      TOUCH_DESC="touching=${local_paths} path(s)" ;;
    --touching-file)
      shift; [[ $# -gt 0 ]] || arg_err "--touching-file requires a file"
      [[ -f "$1" ]] || arg_err "--touching-file: no such file: $1"
      if [[ $SEEN_TOUCHING_FILE -eq 1 ]]; then
        arg_err "--touching-file given twice: '$TOUCHING_FILE_FIRST' and '$1' — repeating the same flag is an error; run separate invocations for separate files"
      fi
      grep -v '^[[:space:]]*$' "$1" >> "$TOUCH_SET" || true
      TOUCH_MODE=1
      TOUCH_DESC="touching-file=$(basename "$1")"
      TOUCHING_FILE_FIRST="$1"; SEEN_TOUCHING_FILE=1; shift ;;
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
      if [[ $SEEN_CHANGED -eq 1 ]]; then
        arg_err "--changed given twice: '$CHANGED_FIRST' and '$changed_ref' — repeating the same flag is an error; run separate invocations for separate refs"
      fi
      # The changed set is the UNION of tracked modifications AND untracked-but-not-
      # ignored files. `git diff --name-only` lists ONLY tracked paths, so a batch that
      # ADDS files (a new lib module + the sabotages that target it) silently
      # under-selected: A3's own new patches 247/248/249 were missed by `--changed`
      # because their only touched files were brand-new, and a verifier trusting
      # `--changed` alone would have certified the batch without ever replaying them.
      # An under-selecting verifier primitive is worse than no primitive, so the union
      # is taken here (and reflected in --list and in the FILTERED banner below).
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
      if [[ "$1" =~ ^([0-9]+)/([0-9]+)$ ]] && (( 10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 10#${BASH_REMATCH[2]} )); then
        if [[ $SEEN_SHARD -eq 1 ]]; then
          arg_err "--shard given twice: '$SHARD_FIRST' and '$1' — repeating the same flag is an error"
        fi
        SHARD_I=$((10#${BASH_REMATCH[1]})); SHARD_N=$((10#${BASH_REMATCH[2]})); SHARD_FIRST="$1"; SEEN_SHARD=1
      else
        arg_err "--shard wants <i>/<n> with 1 <= i <= n (e.g. --shard 2/4), got: $1"
      fi
      shift ;;
    --list|--dry-run)
      LIST_ONLY=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      arg_err "unknown flag: $1" ;;
  esac
done

[[ -z "$TIER" || $SEEN_CHANGED -eq 1 ]] || arg_err "--tier needs --changed <ref>: a tier is a property of a change"
[[ -z "$MERGED_SINCE" || ( -z "$TIER" && $TOUCH_MODE -eq 0 ) ]] || arg_err "--merged-since is a selection of its own: not with --changed, --touching or --tier"

# Normalize a one-sided --from/--to into a full inclusive range.
if [[ $RANGE_ACTIVE -eq 1 ]]; then
  [[ -n "$RANGE_LO" ]] || RANGE_LO=0
  [[ -n "$RANGE_HI" ]] || RANGE_HI=999999
  if (( RANGE_LO > RANGE_HI )); then
    arg_err "--range/--from/--to: lo ($RANGE_LO) is greater than hi ($RANGE_HI)"
  fi
fi

FILTER_ACTIVE=0
[[ -n "$FILTER_APP" || -n "$FILTER_NOT_APP" || $RANGE_ACTIVE -eq 1 || $TOUCH_MODE -eq 1 || -n "$SHARD_I" || -n "$MERGED_SINCE" ]] && FILTER_ACTIVE=1

# Human-readable selection label (for the effective-selection line + success line).
filter_label() {
  local parts=()
  [[ -n "$FILTER_APP" ]] && parts+=("app=$FILTER_APP")
  [[ -n "$FILTER_NOT_APP" ]] && parts+=("not-app=$FILTER_NOT_APP")
  [[ $RANGE_ACTIVE -eq 1 ]] && parts+=("range=${RANGE_LO}-${RANGE_HI}")
  [[ $TOUCH_MODE -eq 1 ]] && parts+=("$TOUCH_DESC")
  [[ -n "$TIER" ]] && parts+=("tier=$TIER")
  [[ -n "$MERGED_SINCE" ]] && parts+=("merged-since=$MERGED_SINCE")
  [[ -n "$SHARD_I" ]] && parts+=("shard=${SHARD_I}/${SHARD_N}")
  local IFS=', '
  echo "${parts[*]}"
}

# patch_touches <patch> — 0 if the patch's touched set intersects $TOUCH_SET.
patch_touches() {
  local pf
  while IFS= read -r pf; do
    [[ -n "$pf" ]] || continue
    grep -qxF "$pf" "$TOUCH_SET" && return 0
  done < <(touched_paths "$1")
  return 1
}

# select_patch <patch> — 0 if the patch passes EVERY active filter (intersection).
select_patch() {
  local patch="$1" name num n app
  name="${patch##*/}"

  if [[ -n "$FILTER_APP" ]]; then
    app="$(meta "$patch" APP)"
    [[ "$app" == "$FILTER_APP" ]] || return 1
  fi

  if [[ -n "$FILTER_NOT_APP" ]]; then
    app="$(meta "$patch" APP)"
    [[ "$app" != "$FILTER_NOT_APP" ]] || return 1
  fi

  if [[ $RANGE_ACTIVE -eq 1 ]]; then
    num="${name%%-*}"
    [[ "$num" =~ ^[0-9]+$ ]] || return 1
    n=$((10#$num))
    (( n >= RANGE_LO && n <= RANGE_HI )) || return 1
  fi

  if [[ $TIERED -eq 1 ]]; then
    case "$TIER_KEEP" in *"/$name/"*) ;; *) return 1 ;; esac
  elif [[ $TOUCH_MODE -eq 1 ]]; then
    patch_touches "$patch" || return 1
  fi

  return 0
}

# ── header preflight ─────────────────────────────────────────────────────────
# ALWAYS lint ALL patches, even under a filter: a missing header anywhere is a
# latent bug (patch 67 shipped this way once and silently swallowed patches
# 68-75). Cheap (milliseconds, no git apply / mix test), so filtering never
# lowers this protection.
"$REPO_ROOT/scripts/sabotage_lint.sh" || fail "header preflight failed (see above) — no patch was applied"

# ── the tiers: one process answers for every patch; it failing is this run failing, never "nothing selected" ──
TIERED=0; TIER_KEEP="/"; DEFERRED_COUNT=0
: > "$WORK/deferred"
if [[ -n "$TIER" || -n "$MERGED_SINCE" ]]; then
  TIERED=1
  if [[ -n "$TIER" ]]; then tier_args=(--changed "$CHANGED_FIRST"); else tier_args=(--merged-since "$MERGED_SINCE"); fi
  python3 -I "$REPO_ROOT/scripts/break_tiers.py" sabotages "${tier_args[@]}" > "$WORK/tiers" \
    || fail "the tiers could not be read (see above) — no patch was applied"
  if [[ -n "$TIER" ]]; then
    awk -F'\t' '$1 != "before" { printf "  deferred to after the merge: %s (%s)\n", $2, $3 }' "$WORK/tiers" > "$WORK/deferred"
    DEFERRED_COUNT="$(grep -c '' "$WORK/deferred" || true)"
    TIER_KEEP="/$(awk -F'\t' '$1 == "before" { printf "%s/", $2 }' "$WORK/tiers")"
  else
    TIER_KEEP="/$(awk -F'\t' '{ printf "%s/", $2 }' "$WORK/tiers")"
  fi
fi
deferred_line() {
  [[ -z "$TIER" ]] || echo "SABOTAGE DEFERRED: $DEFERRED_COUNT patches of this change run after the merge (not run here, not passed)"
}

# ── build the selection ──────────────────────────────────────────────────────
grand_total=0
selected=()
shard_pos=0
for patch in "$SABOTAGE_DIR"/*.patch; do
  [[ -e "$patch" ]] || continue
  grand_total=$((grand_total + 1))
  if select_patch "$patch"; then
    # --shard partitions what every OTHER filter selected, by position in this order
    if [[ -n "$SHARD_I" ]]; then
      shard_pos=$((shard_pos + 1))
      (( (shard_pos - 1) % SHARD_N == SHARD_I - 1 )) || continue
    fi
    selected+=("$patch")
  fi
done
[[ $grand_total -gt 0 ]] || fail "no patches found in $SABOTAGE_DIR"
sel_count=${#selected[@]}

# ── --list / --dry-run: prove the selection, apply/run nothing ───────────────
if [[ $LIST_ONLY -eq 1 ]]; then
  if [[ $FILTER_ACTIVE -eq 1 ]]; then
    echo "SABOTAGE SELECTION (FILTERED: $(filter_label)) — $sel_count of $grand_total patches:"
  else
    echo "SABOTAGE SELECTION (default: full harness) — $sel_count of $grand_total patches:"
  fi
  if [[ $sel_count -gt 0 ]]; then
    # headers read in ONE awk pass over the selection (a process per header per patch was ~30 s over the 2,187-patch corpus):
    # `<name> <APP> <kind>` per patch, in the selection's order
    kinds="$(printf '%s\0' "${selected[@]}" | xargs -0 awk '
      FNR == 1 { if (name != "") emit(); n = FILENAME; sub(/.*\//, "", n); name = n; app = ""; tf = "" }
      app == "" && /^# APP: / { app = substr($0, 8) }
      /^# TEST_FILES: / { v = substr($0, 15); gsub(/ +/, ",", v); tf = (tf == "" ? v : tf "," v) }
      function emit() { printf "%s\t%s\t%s:%s\n", name, app, app, tf }
      END { if (name != "") emit() }
    ')"
    printf '%s\n' "$kinds" | awk -F'\t' '{ printf "  %-64s app=%s kind=%s\n", $1, $2, $3 }'
    # per-kind counts for the Actions plan (`shard_rate_item` of ci/steps.conf): a patch's cost is a function of the tests it runs,
    # which its header names, so the plan prices a selection per `<APP>:<TEST_FILES, comma-joined>` (scripts/sabotages/rates.tsv)
    echo ""
    echo "  seconds-per-patch kinds (the key of scripts/sabotages/rates.tsv):"
    printf '%s\n' "$kinds" | cut -f3 | LC_ALL=C sort | uniq -c | awk '{ printf "  %s %d patches\n", $2, $1 }'
  fi
  echo ""
  cat "$WORK/deferred"
  deferred_line
  echo "SABOTAGE SELECTION: $sel_count of $grand_total patches selected (dry-run — nothing applied)"
  exit 0
fi

# An empty selection certifies nothing — fail loudly (never a silent green).
if [[ $sel_count -eq 0 ]]; then
  fail "selection is empty ($sel_count of $grand_total) for filter [$(filter_label)] — nothing to certify"
fi

# Arm the PROCESSED-vs-SELECTED accounting: from here on every exit path can and must
# say how much of this selection was exercised. The names are written in the SAME order
# the replay loop walks them, so `tail -n +<PROCESSED+1>` on abort is exactly the
# never-exercised tail — no re-derivation, no chance of listing a different set.
SEL_COUNT=$sel_count
SELECTED_NAMES="$WORK/selected_names"
: > "$SELECTED_NAMES"
for patch in "${selected[@]}"; do
  basename "$patch" >> "$SELECTED_NAMES"
done

# Announce the effective selection at the start of any FILTERED run (the default
# full run stays byte-identical: it prints no such preamble).
if [[ $FILTER_ACTIVE -eq 1 ]]; then
  echo "SABOTAGE HARNESS: FILTERED run — $sel_count of $grand_total patches selected [$(filter_label)]"
  deferred_line
  echo "  (a filtered run certifies ONLY this subset; full coverage needs an unfiltered/background run)"
fi

# What to run for a patch: its TEST_FILES, whole. One file is the exception. In the driver's guard every test runs one self-contained
# case of scripts/ci_test.sh, and all 64 of them take minutes (164 s per patch on Actions, 151 patches), so only the tests a MUST_FAIL
# names are run, as `<file>:<line>:<line>`. What is demanded of them does not change: each one must fail. A name that is found on no
# `test "` line of the file runs the whole file. Reads $WORK/must_fail.
CASE_FILE="samen_core/test/meta/ci_driver_guard_test.exs"
named_cases() { # app, test files
  local lines="" must found
  if [[ "$1/$2" == "$CASE_FILE" ]]; then
    while IFS= read -r must; do
      found="$(grep -nF -- "  test \"$must" "$REPO_ROOT/$CASE_FILE" | cut -d: -f1 | tr '\n' ':')"
      [[ -n "$found" ]] || { echo "$2"; return; }
      lines="$lines:${found%:}"
    done < "$WORK/must_fail"
  fi
  echo "$2$lines"
}

# ── the judgement of one replayed patch ──────────────────────────────────────
# patch_failed <reason> — the patch does not do what it claims. The tree is as it was (checked before the judgement), so the run
# goes on: one failure must not hide the others. It can no longer pass (see the end of the file).
patch_failed() {
  echo "SABOTAGE HARNESS: FAILED — $1"
  FAILED_PATCHES+=("$name")
}

# judge_patch — reads $name, $status, $out and $WORK/must_fail of the replay loop
judge_patch() {
  local required must
  required="$(ledger_substring "$name")"
  if [[ -n "$required" ]]; then
    # LISTED in BUILD_REFUSED.tsv. "Build refused" = the suite failed without ever running a test: no test-failure
    # header and no ExUnit `Finished in` line (a compile error, or a transformer's DslError).
    if [[ $status -eq 0 ]] || grep -qE '^[[:space:]]*[0-9]+\) (test|property) |^Finished in ' "$out"; then
      tail -20 "$out"
      patch_failed "$name: STALE BUILD_REFUSED.tsv entry — the build SUCCEEDED under the sabotage (the rule no longer refuses this mutation); the tests are not the proof for a listed patch. Fix the rule, or re-anchor the patch and drop the entry"
      return
    fi
    # the compiler may colour its output: match on the plain text
    sed $'s/\x1b\\[[0-9;]*m//g' "$out" > "$WORK/refusal_plain"
    if grep -qF -- "$required" "$WORK/refusal_plain"; then
      echo "    KILLED (build refused: $required)"
      KILLED_BY_REFUSAL=$((KILLED_BY_REFUSAL + 1))
    else
      tail -30 "$out"
      patch_failed "$name: WRONG REFUSAL — the build was refused but the output does not contain the required substring from BUILD_REFUSED.tsv: $required"
    fi
    return
  fi

  if [[ $status -eq 0 ]]; then
    tail -20 "$out"
    patch_failed "$name: suite PASSED under sabotage — the guarantee did not flip (vacuous gate)"
    return
  fi

  # 4. The NAMED tests are among the failures (not just any breakage).
  #
  # `property` as well as `test`: ExUnit prints a failing StreamData property as
  # `  1) property <name> (<Module>)`, not `  1) test ...`, so a MUST_FAIL naming a
  # property matched NOTHING and the patch was rejected as "named test did not flip"
  # while the property had in fact flipped (sabotage 369, the first to name one).
  # Purely additive: this only ever captures MORE failure headers, so every existing
  # patch's `grep -qF` match is unaffected.
  grep -E '^[[:space:]]*[0-9]+\) (test|property) ' "$out" > "$WORK/failed_tests" || {
    tail -30 "$out"
    patch_failed "$name: suite failed but no test-failure headers found (compile error?)"
    return
  }

  while IFS= read -r must; do
    if grep -qF "$must" "$WORK/failed_tests"; then
      echo "    flip confirmed: $must"
    else
      cat "$WORK/failed_tests"
      patch_failed "$name: named test did not flip: $must"
      return
    fi
  done < "$WORK/must_fail"
}

# ── replay the selected patches ──────────────────────────────────────────────
idx=0

for patch in "${selected[@]}"; do
  idx=$((idx + 1))
  name="$(basename "$patch")"
  app="$(meta "$patch" APP)"
  test_files="$(meta "$patch" TEST_FILES)"
  [[ -n "$app" && -n "$test_files" ]] || fail "$name: missing APP/TEST_FILES header"
  meta "$patch" MUST_FAIL > "$WORK/must_fail"
  [[ -s "$WORK/must_fail" ]] || fail "$name: no MUST_FAIL headers"

  echo ""
  # [k/m] is the run's own progress meter: a log tail now shows where an abort
  # stopped without the reader having to count '==>' lines.
  echo "==> [$idx/$sel_count] sabotage $name (app: $app)"

  patch_t0=$SECONDS
  # 1. Byte-exact baseline of every file the patch touches.
  touched_paths "$patch" > "$WORK/touched"
  [[ -s "$WORK/touched" ]] || fail "$name: could not parse touched files"
  sha_files "$WORK/touched" "$WORK/sha_before"

  # 2. Apply.
  (cd "$REPO_ROOT" && git apply "$patch") || fail "$name: patch did not apply"
  APPLIED_PATCH="$patch"

  # 3. The targeted suite MUST fail under sabotage.
  out="$WORK/${name%.patch}.out"
  # shellcheck disable=SC2086
  (cd "$REPO_ROOT/$app" && mix test $(named_cases "$app" "$test_files")) > "$out" 2>&1
  status=$?

  # 5a. Revert before judging, so a failed assertion never strands a dirty tree. A tree that cannot be restored ends the run.
  (cd "$REPO_ROOT" && git apply -R "$patch") || fail "$name: revert failed — TREE MAY BE DIRTY"
  APPLIED_PATCH=""

  # 5b. Byte-exact restore — zero residue. Before judging too: a patch that fails below does not end the run, and the
  # next one may only start on a tree that is as it was.
  sha_files "$WORK/touched" "$WORK/sha_after"
  diff -q "$WORK/sha_before" "$WORK/sha_after" > /dev/null ||
    fail "$name: SHA mismatch after revert — residue left behind"
  echo "    restore: byte-exact (sha-256 verified)"

  judge_patch

  # A patch counts as PROCESSED when it was replayed, restored and judged, whatever the judgement: the failed ones are counted
  # beside it (FAILED_PATCHES). Anything that exits earlier leaves it in the not-exercised tail.
  echo "    elapsed: $((SECONDS - patch_t0))s"
  PROCESSED=$((PROCESSED + 1))
done

[[ $PROCESSED -gt 0 ]] || fail "no patches replayed"
# Every selected patch was replayed; now the ones that failed fail the run.
[[ ${#FAILED_PATCHES[@]} -eq 0 ]] || fail "${#FAILED_PATCHES[@]} of $PROCESSED patches do not do what they claim (each is named above with its reason)"
# Defensive invariant: ALL PASSED may never print over a short run.
[[ $PROCESSED -eq $sel_count ]] ||
  fail "accounting mismatch: exercised $PROCESSED of $sel_count selected patches without an earlier failure"

echo ""
[[ $KILLED_BY_REFUSAL -eq 0 ]] || echo "SABOTAGE HARNESS: $KILLED_BY_REFUSAL of $PROCESSED killed by a build refusal named in BUILD_REFUSED.tsv (no test flips for those)"
coverage_report OK
if [[ $FILTER_ACTIVE -eq 1 ]]; then
  echo "SABOTAGE HARNESS: ALL PASSED ($PROCESSED of $grand_total sabotages — FILTERED: $(filter_label))"
else
  echo "SABOTAGE HARNESS: ALL PASSED ($PROCESSED sabotages flipped their named tests; byte-exact restores)"
fi
