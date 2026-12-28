#!/usr/bin/env bash
# scripts/sabotage_lint.sh — fast header preflight for scripts/sabotages/*.patch.
#
# T75 closing round: patch 67 shipped missing its `# MUST_FAIL:` header (the
# ONLY one of 75), which made `scripts/sabotage.sh`'s per-patch check abort
# mid-loop on patch 67 and never reach patches 68-75 at all. This script
# checks EVERY patch's APP/TEST_FILES/MUST_FAIL headers up front — milliseconds,
# no `git apply`, no `mix test` — so a missing header is caught by name before
# any patch is applied, and a single bad patch can never silently swallow the
# rest of the harness run.
#
# It refuses a patch that empties or deletes a file, or deletes a whole module (one that is moved or renamed stays): every test of the
# module fails then, so the flip of the named one says nothing about the guarantee.
#
# It refuses a patch that deletes more than 80 lines (MAX_DELETED): a sabotage is a small change to one guarantee. Measured 2026-12-26 over
# the 4,052 patches: the median deletes 1 line, 99 of 100 at most 9, the largest four 40, 42, 46 and 75. A line that is changed counts as deleted.
#
# It refuses two patches with one number: `--range N-N` would replay both, and `sabotage reanchor N` could not tell which one is meant.
#
# It also validates the BUILD_REFUSED.tsv ledger (scripts/sabotages/BUILD_REFUSED.tsv): an entry naming a patch that
# does not exist, an empty required substring or reason, a malformed row or a patch listed twice fails here, at the
# start of every replay.
#
# `scripts/sabotage.sh` calls this FIRST and aborts if it fails; run it
# directly for a standalone, instant header check.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SABOTAGE_DIR="$REPO_ROOT/scripts/sabotages"
MAX_DELETED=80

meta() { # meta <patch> <key> -> values, one per line
  sed -n "s/^# $2: //p" "$1"
}

# ONE awk pass over every patch (a process per header per patch, 2,187 patches, was 18 s of the 60 s a guard test may take)
total=0
for patch in "$SABOTAGE_DIR"/*.patch; do [[ -e "$patch" ]] && total=$((total + 1)); done
lint_out="$(find "$SABOTAGE_DIR" -maxdepth 1 -name '*.patch' -print0 | LC_ALL=C sort -z | xargs -0 awk -v max="$MAX_DELETED" '
  FNR == 1 { if (name != "") report(); n = FILENAME; sub(/.*\//, "", n); name = n; app = tf = mf = gone = cut = 0; empties = "" }
  /^# APP: ./ { app = 1 }
  /^# TEST_FILES: ./ { tf = 1 }
  /^# MUST_FAIL: ./ { mf = 1 }
  /^diff --git / { file = $NF; sub(/^b\//, "", file) }
  /^deleted file mode / || /^@@ -[0-9,]+ \+0,0 @@/ { empties = file }
  /^-/ && !/^--- (a\/|\/dev\/null)/ { cut++ }
  /^-[ \t]*defmodule / { gone++ }
  /^\+[ \t]*defmodule / { gone-- }
  function report(   m) { m = ""; if (!app) m = m " APP"; if (!tf) m = m " TEST_FILES"; if (!mf) m = m " MUST_FAIL"
    if (m != "") printf "SABOTAGE LINT: %s — missing header(s):%s\n", name, m
    if (empties != "") printf "SABOTAGE LINT: %s — leaves %s empty: a sabotage changes what the code does, it does not take the file away\n", name, empties
    else if (gone > 0) printf "SABOTAGE LINT: %s — deletes a whole module: every test of it fails, so the named one proves nothing\n", name
    else if (cut > max) printf "SABOTAGE LINT: %s — deletes %d lines, more than the %d a sabotage may: change the one thing that holds the guarantee\n", name, cut, max }
  END { if (name != "") report() }
')"
bad=0
if [[ -n "$lint_out" ]]; then
  printf '%s\n' "$lint_out"
  bad=$(printf '%s\n' "$lint_out" | wc -l | tr -d ' ')
fi

# One number, one patch (a leading zero makes no other number). Read from the names in one list: xargs may split the pass above.
taken="$(ls "$SABOTAGE_DIR" | sed -n 's/^0*\([0-9][0-9]*\)-.*\.patch$/\1 &/p' | sort -n | awk '
  $1 == n { printf "SABOTAGE LINT: %s — its number %s is taken by %s; give it a free one (git mv keeps its content)\n", $2, $1, first; next }
  { n = $1; first = $2 }')"
if [[ -n "$taken" ]]; then
  printf '%s\n' "$taken"
  bad=$((bad + $(printf '%s\n' "$taken" | wc -l)))
fi

# The ledger: `patch<TAB>required substring<TAB>reason`; `#` comments and blank lines are skipped.
LEDGER="$SABOTAGE_DIR/BUILD_REFUSED.tsv"
ledger_bad=0
if [[ -f "$LEDGER" ]]; then
  ledger_errs="$(awk -F'\t' -v dir="$SABOTAGE_DIR" '
    /^[[:space:]]*$/ || /^#/ { next }
    NF != 3 { printf "SABOTAGE LINT: BUILD_REFUSED.tsv:%d — want exactly 3 tab-separated columns (patch, required substring, reason)\n", NR; next }
    { if ($1 !~ /^[A-Za-z0-9._-]+$/ || system("test -f \"" dir "/" $1 "\"") != 0) printf "SABOTAGE LINT: BUILD_REFUSED.tsv:%d — names a patch that does not exist: \047%s\047\n", NR, $1 }
    $2 ~ /^[[:space:]]*$/ { printf "SABOTAGE LINT: BUILD_REFUSED.tsv:%d — %s has an empty required substring\n", NR, $1 }
    $3 ~ /^[[:space:]]*$/ { printf "SABOTAGE LINT: BUILD_REFUSED.tsv:%d — %s has an empty reason\n", NR, $1 }
    ($1 in seen) { printf "SABOTAGE LINT: BUILD_REFUSED.tsv:%d — %s is listed twice\n", NR, $1 }
    { seen[$1] = 1 }
  ' "$LEDGER")"
  if [[ -n "$ledger_errs" ]]; then
    printf '%s\n' "$ledger_errs"
    ledger_bad=$(printf '%s\n' "$ledger_errs" | wc -l | tr -d ' ')
  fi
fi

# The Actions rate table (scripts/sabotages/rates.tsv: `<APP>:<TEST_FILES, comma-joined> <TAB> seconds <TAB> source`): a row whose
# test file no longer exists is a stale rate that the plan's lookup would silently ignore.
RATES="$SABOTAGE_DIR/rates.tsv"
rates_bad=0
if [[ -f "$RATES" ]]; then
  rates_errs="$(awk -F'\t' -v root="$REPO_ROOT" '
    /^[[:space:]]*$/ || /^#/ { next }
    NF != 3 { printf "SABOTAGE LINT: rates.tsv:%d — want exactly 3 tab-separated columns (kind, seconds, source)\n", NR; next }
    { n = split($1, k, ":"); if (n != 2 || k[1] == "" || k[2] == "") { printf "SABOTAGE LINT: rates.tsv:%d — the kind must be <APP>:<test files>: \047%s\047\n", NR, $1; next }
      m = split(k[2], f, ",")
      for (i = 1; i <= m; i++) if (system("test -f \"" root "/" k[1] "/" f[i] "\"") != 0) printf "SABOTAGE LINT: rates.tsv:%d — %s/%s does not exist\n", NR, k[1], f[i] }
    ($1 in seen) { printf "SABOTAGE LINT: rates.tsv:%d — %s is listed twice\n", NR, $1 }
    { seen[$1] = 1 }
  ' "$RATES")"
  if [[ -n "$rates_errs" ]]; then
    printf '%s\n' "$rates_errs"
    rates_bad=$(printf '%s\n' "$rates_errs" | wc -l | tr -d ' ')
  fi
fi

if [[ $total -eq 0 ]]; then
  echo "SABOTAGE LINT: FAILED — no patches found in $SABOTAGE_DIR"
  exit 1
fi

if [[ $bad -gt 0 ]]; then
  echo ""
  echo "SABOTAGE LINT: FAILED — $bad of $total problem(s) in $total patch(es) above"
  exit 1
fi

if [[ $ledger_bad -gt 0 ]]; then
  echo ""
  echo "SABOTAGE LINT: FAILED — $ledger_bad invalid BUILD_REFUSED.tsv problem(s) above"
  exit 1
fi

if [[ $rates_bad -gt 0 ]]; then
  echo ""
  echo "SABOTAGE LINT: FAILED — $rates_bad invalid rates.tsv problem(s) above"
  exit 1
fi

echo "SABOTAGE LINT: ALL PASSED ($total patches, headers present)"
