#!/usr/bin/env bash
# T107 — interrupt-proof harness of the gen probes' guard. Run by hand: it generates a real app.
#
# A probe writes only into the app it generates, in a scratch directory. A signal that ends the BEAM runs none of the probe's
# own cleanup, so scripts/gen_probe_guard.sh (sourced here and by every gen probe step: the same code) has a trap on
# SIGINT/SIGTERM/ERR/EXIT which removes the scratch directory, the databases the probe made, the snapshot, the private Hex home
# and the private temporary directory, and proves the framework's samen_core/priv/abbrev_registry.json byte-identical.
#
# Because this environment has no working process-group job control (`set -m` fails: "can't
# change option: -m"), the harness locates the REAL target process directly — it walks the
# process tree from the launcher's PID down to the `beam.smp` (BEAM VM) descendant the
# `mix run` chain execs into, and signals THAT PID specifically. This is deliberately
# surgical: it never touches any other process on the machine, only the one descendant
# chain this harness itself launched.
#
# WRAPPED (positive) case: `run_gen_probe` in a background `bash -c`; when the generated app has its files and its database, the requested
# signal goes to the beam.smp descendant. Nothing may be left, and the registry has the bytes it had.
#
# UNWRAPPED (negative control) case: the SAME probe without the wrapper (SAMEN_T107_DISABLE_INNER_TRAP=1 turns off the probe's own
# SIGTERM cleanup too). Killing it MUST leave its scratch directory and its database behind: the positive assertions above are not vacuous.
#
# Usage: scripts/interrupt_probe_test.sh
# Exit:  0 if all positive assertions pass AND the negative control leaves residue;
#        non-zero + a FAIL line otherwise. The residue of the negative control is removed, its database by the name
#        it was recorded under.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGISTRY="$REPO_ROOT/samen_core/priv/abbrev_registry.json"
PROBE_REL="priv/gen_post_probe.exs"
GENERATE_TIMEOUT_S=600

# a private temporary directory: the guard's own files are counted in it, and another probe's are not
WORK="$(mktemp -d "${TMPDIR:-/tmp}/t107_harness.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# the record of the databases of the run without the guard; the guard's own record is in the probe's private directory
UNWRAPPED_RECORD="$WORK/unwrapped_databases"
source "$REPO_ROOT/scripts/gen_probe_guard.sh"
PRISTINE_SHA="$(shasum -a 256 "$REGISTRY" | awk '{print $1}')"

pass_count=0
fail_count=0

note() { echo "== $* =="; }
ok() { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

residue() { ls -d "$REPO_ROOT"/_gen_post_scratch* "$WORK"/samen_ci_* 2>/dev/null || true; }

# database_made: "<name>" once the probe has made the first database it recorded: one with that name, and not the one before it
database_made() {
  local name before now
  IFS=$'\t' read -r name before < <(head -1 "$WORK"/samen_ci_probe_tmp.*/databases "$UNWRAPPED_RECORD" 2>/dev/null | grep "$(printf '\t')") || return 1
  now="$(gen_probe_sql "SELECT oid FROM pg_database WHERE datname = '$name'")" || return 1
  [[ -n "$now" && "$now" != "$before" ]] && echo "$name"
}

# database_there <name>: 0 when the server has it, 1 when it has not, 2 when it could not be asked
database_there() {
  local oid
  oid="$(gen_probe_sql "SELECT oid FROM pg_database WHERE datname = '$1'")" || return 2
  [[ -n "$oid" ]]
}

cleanup_residue() { rm -rf "$REPO_ROOT"/_gen_post_scratch* "$WORK"/samen_ci_*; }

# find_beam_descendant <root-pid>: walks the process tree from <root-pid> down (following
# the first child at each level — this launcher's chain is strictly linear: bash -c ->
# [subshell ->] mix -> elixir -> erl -> beam.smp) looking for the beam.smp VM process.
# Prints its PID and returns 0, or returns 1 if not found within 6 hops.
find_beam_descendant() {
  local pid="$1"
  local hop
  for hop in 1 2 3 4 5 6; do
    local cmd
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)"
    if [[ "$cmd" == *beam.smp* ]]; then
      echo "$pid"
      return 0
    fi
    local kids
    kids="$(pgrep -P "$pid" 2>/dev/null)"
    if [[ -z "$kids" ]]; then
      return 1
    fi
    pid="$(echo "$kids" | head -1)"
  done
  return 1
}

# wait_for_app <launcher-pid>: until the probe's app has its registry and its database, named in LAST_DATABASE (up to GENERATE_TIMEOUT_S), or the launcher exits first.
wait_for_app() {
  local launcher_pid="$1" waited_ms=0
  while :; do
    kill -0 "$launcher_pid" 2>/dev/null || return 1
    if compgen -G "$REPO_ROOT/_gen_post_scratch*/*/priv/abbrev_registry.json" >/dev/null && LAST_DATABASE="$(database_made)"; then
      echo "  (the app is generated and has the database $LAST_DATABASE)"
      return 0
    fi
    sleep 0.1
    waited_ms=$((waited_ms + 100))
    if [[ "$waited_ms" -gt $((GENERATE_TIMEOUT_S * 1000)) ]]; then return 1; fi
  done
}

LAST_FINAL_SHA=""
LAST_RESIDUE=""
LAST_DATABASE=""

# kill_probe <signal> <launcher command>: start it, signal its BEAM while the app is generated, and record what is left.
kill_probe() {
  local signal="$1" launch="$2" beam_pid
  cleanup_residue
  LAST_DATABASE=""
  : >"$UNWRAPPED_RECORD"
  TMPDIR="$WORK" bash -c "$launch" &
  local launcher_pid=$!

  if ! wait_for_app "$launcher_pid"; then
    bad "$signal: the probe made no app with a database within ${GENERATE_TIMEOUT_S}s, or the launcher exited early"
    wait "$launcher_pid" 2>/dev/null
    return 1
  fi

  if ! beam_pid="$(find_beam_descendant "$launcher_pid")"; then
    bad "$signal: could not locate the beam.smp descendant to signal"
    kill -SIGKILL "$launcher_pid" 2>/dev/null || true
    wait "$launcher_pid" 2>/dev/null
    return 1
  fi

  echo "  (signaling beam.smp pid=$beam_pid with $signal)"
  kill -s "$signal" "$beam_pid"
  wait "$launcher_pid" 2>/dev/null
  LAST_FINAL_SHA="$(shasum -a 256 "$REGISTRY" | awk '{print $1}')"
  LAST_RESIDUE="$(residue)"
}

WRAPPED="REPO_ROOT='$REPO_ROOT'; export SAMEN_T107_DISABLE_INNER_TRAP=1; source '$REPO_ROOT/scripts/gen_probe_guard.sh'; run_gen_probe '$PROBE_REL' 'T107 interrupt harness (wrapped)'"
UNWRAPPED="cd '$REPO_ROOT/samen_core' && SAMEN_T107_DISABLE_INNER_TRAP=1 SAMEN_TEST_DB_RECORD='$UNWRAPPED_RECORD' mix run '$PROBE_REL'"

for sig in SIGINT SIGTERM; do
  note "Positive test: kill the probe with $sig (run_gen_probe)"
  kill_probe "$sig" "$WRAPPED" || continue
  if [[ "$LAST_FINAL_SHA" == "$PRISTINE_SHA" ]]; then ok "$sig (wrapped): the framework's registry is byte-identical"; else bad "$sig (wrapped): the framework's registry changed"; fi
  if [[ -z "$LAST_RESIDUE" ]]; then ok "$sig (wrapped): nothing left behind"; else bad "$sig (wrapped): left behind: $LAST_RESIDUE"; fi
  database_there "$LAST_DATABASE"
  case $? in 1) ok "$sig (wrapped): the database $LAST_DATABASE is gone" ;; 0) bad "$sig (wrapped): the database $LAST_DATABASE is left" ;; *) bad "$sig (wrapped): the server could not be asked" ;; esac
done

for sig in SIGINT SIGTERM; do
  note "Negative control: kill the probe with $sig, without the guard"
  kill_probe "$sig" "$UNWRAPPED" || continue
  if [[ "$LAST_FINAL_SHA" == "$PRISTINE_SHA" ]]; then ok "$sig (unwrapped): the framework's registry is byte-identical here too, a probe never writes it"; else bad "$sig (unwrapped): the framework's registry changed"; fi
  if [[ -n "$LAST_RESIDUE" ]]; then ok "$sig (unwrapped): the scratch app stays behind without the guard"; else bad "$sig (unwrapped): nothing left behind, so the positive proof above would be vacuous"; fi
  if database_there "$LAST_DATABASE"; then ok "$sig (unwrapped): the database $LAST_DATABASE stays behind without the guard"; else bad "$sig (unwrapped): no database left behind, so the positive proof above would be vacuous"; fi
  # what the guard does, on the record of this run
  GEN_PROBE_DB_RECORD="$UNWRAPPED_RECORD"
  GEN_PROBE_DB_PATTERN="$(gen_probe_database_pattern "$PROBE_REL")"
  gen_probe_drop_databases
  rm -f "$UNWRAPPED_RECORD.closed"
done

cleanup_residue

echo ""
echo "== T107 interrupt-proof harness: $pass_count passed, $fail_count failed =="
# twelve assertions, all run: a harness that skipped one proves less than it says
[[ "$fail_count" -eq 0 && "$pass_count" -eq 12 ]]
