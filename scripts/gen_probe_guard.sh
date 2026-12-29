#!/usr/bin/env bash
# The wrapper of the generator probes (samen_core/priv/gen_*_probe.exs).
#
# A probe generates an app into a scratch directory of its own, and the app keeps its storage abbrevs in its own
# `priv/abbrev_registry.json` (ADR-062). So a probe writes nothing that is committed, and probes run at the same time.
# This wrapper proves the first and gives each probe what it must not share:
#
#   * the framework's samen_core/priv/abbrev_registry.json has the same bytes (SHA-256) after the probe as before. A difference
#     is repaired from the snapshot and FAILS the probe (exit 2), however the probe ended;
#   * a Hex home and a temporary directory of its own;
#   * the probe's scratch directory is removed after an interrupt too. A signal that ends the BEAM runs no Elixir cleanup, and
#     SIGINT cannot be trapped inside it (`System.trap_signal/3` has no :sigint clause), so the trap here covers
#     SIGINT/SIGTERM/ERR/EXIT and acts once. Only THIS probe's `_gen_*_scratch` is swept: another probe may be running;
#   * the databases the probe made are dropped, on the same exits. `Samen.TestDb.record!/1` writes each name into the file named by
#     SAMEN_TEST_DB_RECORD before the database is made, with the oid of a database that has the name already. Only those names are
#     dropped, only when they are names of this probe, and never a database that still has the oid it had before the run.
#
# Sourced by root ci.sh AND by scripts/interrupt_probe_test.sh (the T107 interrupt-proof
# harness) — both exercise this exact same code, not a reimplementation, so a proof
# against the harness is a proof against the real ci.sh path. Requires REPO_ROOT to
# already be set by the sourcing script.

: "${REPO_ROOT:?gen_probe_guard.sh: REPO_ROOT must be set before sourcing}"

GEN_PROBE_REGISTRY="$REPO_ROOT/samen_core/priv/abbrev_registry.json"
GEN_PROBE_SNAP=""
GEN_PROBE_PRISTINE_SHA=""
GEN_PROBE_LABEL=""
GEN_PROBE_RESTORED=1 # 1 = nothing pending (guards double-fire + spurious no-op calls)
GEN_PROBE_SCRATCH="" # this probe's scratch-dir stem (_gen_<x>_scratch)
GEN_PROBE_HEX_HOME="" # this probe's private HEX_HOME ("" = none made)
GEN_PROBE_TMP="" # this probe's private temporary directory ("" = none made)
GEN_PROBE_DB_PATTERN="" # the names this probe gives its databases ("" = it makes none)
GEN_PROBE_DB_RECORD="" # the file the databases of this run are written into ("" = none kept)

# gen_probe_scratch_stem <probe-relative-path> — the `_gen_<x>_scratch` stem the probe mktemp's under REPO_ROOT.
gen_probe_scratch_stem() {
  case "$1" in
    # one part of the probe (GEN_FLAGSHIP_PART) has a stem of its own, so a part that finishes never sweeps a concurrent part's dir
    *gen_app_flagship_probe*) echo "_gen_flagship${GEN_FLAGSHIP_PART:+_$GEN_FLAGSHIP_PART}_scratch" ;;
    *gen_post_probe*) echo _gen_post_scratch ;;
    *gen_app_deploy_probe*) echo _gen_deploy_scratch ;;
    *gen_app_key_store_probe*) echo "_gen_key_store${GEN_KEY_STORE_PART:+_$GEN_KEY_STORE_PART}_scratch" ;;
    # gen_agent_probe: scratch lives under samen_core/lib + test and cleans itself; gen_app_tag_probe: in the private TMPDIR
    *) echo "" ;;
  esac
}

# gen_probe_database_pattern <probe-relative-path> — an anchored pattern of the names the probe's apps give their databases ("" =
# none): the test database of `Gen<x>…`, the scratch database of `mix samen.verify.migrations`, and the two of the flagship probe.
gen_probe_database_pattern() {
  local app
  case "$1" in
    *gen_app_flagship_probe*) app=genflag ;;
    *gen_post_probe*) app=genpost ;;
    *gen_app_deploy_probe*) app=gendeploy ;;
    *gen_app_key_store_probe*) app=genkeys ;;
    *gen_resource_type_menu_probe*) app=gentype ;;
    *gen_app_gate_probe*) app=genprobe ;;
    *) return 0 ;;
  esac
  echo "^${app}[a-z0-9_]*_test(_downcheck_[0-9a-f]{8}|_scratch_flag(dev|prod)_[0-9]+)?\$"
}

# gen_probe_sql <statement> — on the server the generated apps use (their config names localhost)
gen_probe_sql() {
  psql -X -w -h "${PGHOST:-localhost}" -d postgres -v ON_ERROR_STOP=1 -qAt -c "$1" 2>&1 </dev/null
}

# gen_probe_drop_databases — drop what this run recorded. A failure is a warning: it changes no result.
#
# The record is closed first, so a process of the probe that outlives it makes no database any more (`record!/1` raises). One that
# was past that point can still finish, so the names are looked at again, one and two seconds after the last drop. (The exit code
# does not tell: a VM that got SIGINT ends with 0.)
# A database in use is tried again for at most 12 seconds: `scripts/ci` gives a stopped step 20.
gen_probe_drop_databases() {
  local record="$GEN_PROBE_DB_RECORD" pattern="$GEN_PROBE_DB_PATTERN"
  GEN_PROBE_DB_RECORD=""
  if [[ -z "$record" || -z "$pattern" ]]; then return 0; fi
  if ! mv "$record" "$record.closed"; then
    echo "==> warn: the record of the probe's databases is gone; none was dropped" >&2
    return 0
  fi
  local names name before now said left clean=0 deadline=$((SECONDS + 12))
  while :; do
    # the first line of a name says what was there before the run
    names="$(cat "$record.closed" "$record" 2>/dev/null | awk -F'\t' '!seen[$1]++')"
    if [[ -z "$names" ]]; then return 0; fi
    left=""
    while IFS=$'\t' read -r name before; do
      if [[ ! "$name" =~ $pattern || ! "$before" =~ ^(-|[0-9]+)$ ]]; then
        if [[ "$clean" == 0 ]]; then echo "==> warn: \"$name\" is no database name of this probe; not dropped" >&2; fi
        continue
      fi
      if [[ "${GEN_PROBE_KEEP_DATABASES:-0}" == 1 ]]; then echo "==> kept database $name (GEN_PROBE_KEEP_DATABASES=1)"; continue; fi
      if ! now="$(gen_probe_sql "SELECT oid FROM pg_database WHERE datname = '$name'")"; then
        left="$left$name: $now"$'\n'
        continue
      fi
      # gone already, or the very database that was there before the run
      if [[ -z "$now" || "$now" == "$before" ]]; then continue; fi
      if said="$(gen_probe_sql "DROP DATABASE IF EXISTS \"$name\"")"; then
        echo "==> dropped database $name"
      else
        left="$left$name: $said"$'\n'
      fi
    done <<<"$names"
    if [[ "${GEN_PROBE_KEEP_DATABASES:-0}" == 1 ]]; then return 0; fi
    if [[ -z "$left" ]]; then clean=$((clean + 1)); fi
    if [[ "$clean" -ge 3 ]]; then return 0; fi
    if [[ "$SECONDS" -ge "$deadline" ]]; then break; fi
    sleep 1
  done
  if [[ -n "$left" ]]; then echo "==> warn: databases of this probe were not dropped:"$'\n'"$left" >&2; fi
}

# gen_probe_sweep_scratch — remove this probe's scratch directory (and no other probe's); 1 = it is still there.
# A signal ends the probe's own VM, not the `mix` it was waiting for: that one may write into the app while and after it is
# removed, so it is looked at again half a second later, for at most 8 seconds.
gen_probe_sweep_scratch() {
  if [[ -z "$GEN_PROBE_SCRATCH" ]]; then return 0; fi
  local deadline=$((SECONDS + 8))
  while [[ "$SECONDS" -lt "$deadline" ]]; do
    if rm -rf "$REPO_ROOT/$GEN_PROBE_SCRATCH" "$REPO_ROOT/$GEN_PROBE_SCRATCH".* 2>/dev/null; then sleep 0.5; else sleep 1; fi
    if ! compgen -G "$REPO_ROOT/$GEN_PROBE_SCRATCH*" >/dev/null; then return 0; fi
  done
  return 1
}

# gen_probe_make_hex_home — a PRIVATE HEX_HOME for this probe (stdout: its path).
#
# The probes run `mix deps.get` in a freshly generated app (no mix.lock, so Hex resolves against the registry and then
# persists its registry cache with an IN-PLACE `:ets.tab2file` onto `$HEX_HOME/cache.ets`, no temp file, no rename).
# Probes run concurrently (and so may another session or an unrelated `mix deps.get` step), and two of them persisting
# at the same moment kill the loser's Hex.Registry.Server with `{:error, :eaccess}` — a failed probe that is not a
# product failure. The registry cache is therefore never shared: each probe gets its own HEX_HOME, seeded with the
# downloaded package tarballs (`packages/`, content-addressed, so nothing is re-downloaded) and `hex.config`, but NOT
# `cache.ets` (the very file that is raced; copying it while another process writes it could even seed a torn file —
# Hex rebuilds its registry cache from the network instead). Nothing is written back to the shared home. Seeded with an
# APFS clone (`cp -c`) where available, a plain copy otherwise.
gen_probe_make_hex_home() {
  local src="${HEX_HOME:-$HOME/.hex}" dst
  dst="$(mktemp -d "${TMPDIR:-/tmp}/samen_ci_hex_home.XXXXXX")" || return 1
  if [[ -d "$src/packages" ]]; then
    cp -cR "$src/packages" "$dst/packages" 2>/dev/null || cp -R "$src/packages" "$dst/packages" || true
  fi
  if [[ -f "$src/hex.config" ]]; then cp "$src/hex.config" "$dst/hex.config" || true; fi
  printf '%s\n' "$dst"
}

gen_probe_restore() {
  if [[ "$GEN_PROBE_RESTORED" == 1 ]]; then
    return 0
  fi
  GEN_PROBE_RESTORED=1

  # nothing to restore, only to prove; a probe that wrote the committed file anyway is repaired here and fails below
  local post_sha
  post_sha="$(shasum -a 256 "$GEN_PROBE_REGISTRY" | awk '{print $1}')"
  if [[ "$post_sha" != "$GEN_PROBE_PRISTINE_SHA" ]]; then
    cp "$GEN_PROBE_SNAP" "$GEN_PROBE_REGISTRY"
  fi
  rm -f "$GEN_PROBE_SNAP"

  # The databases first: `scripts/ci` gives a stopped step 20 seconds, and a large app takes a while to remove. Before the private
  # directory, which holds the record. In a condition, so that no failure in it ends the trap.
  if ! gen_probe_drop_databases; then echo "==> warn: the databases of this probe were not looked at" >&2; fi

  if ! gen_probe_sweep_scratch; then echo "==> warn: could not remove $REPO_ROOT/$GEN_PROBE_SCRATCH.* (left behind)" >&2; fi

  # The private Hex home goes LAST: the registry verify/repair above is the HANDS-OFF invariant and must run whatever this
  # cleanup does. Under the driver's `set -e` a failing `rm -rf` (a read-only directory copied from the shared Hex home)
  # would otherwise end the trap before the registry was ever compared. Read-only entries get u+w and one more try; a
  # cleanup that still fails is REPORTED, never fatal and never able to mask the registry result.
  if [[ -n "$GEN_PROBE_HEX_HOME" ]]; then
    rm -rf "$GEN_PROBE_HEX_HOME" 2>/dev/null || { chmod -R u+w "$GEN_PROBE_HEX_HOME" 2>/dev/null; rm -rf "$GEN_PROBE_HEX_HOME"; } ||
      echo "==> warn: could not remove the private HEX_HOME $GEN_PROBE_HEX_HOME (left behind; the registry check above still ran)" >&2
    GEN_PROBE_HEX_HOME=""
  fi

  if [[ -n "$GEN_PROBE_TMP" ]]; then
    rm -rf "$GEN_PROBE_TMP" 2>/dev/null || { chmod -R u+w "$GEN_PROBE_TMP" 2>/dev/null; rm -rf "$GEN_PROBE_TMP"; } ||
      echo "==> warn: could not remove the private temporary directory $GEN_PROBE_TMP (left behind)" >&2
    GEN_PROBE_TMP=""
  fi

  if [[ "$post_sha" != "$GEN_PROBE_PRISTINE_SHA" ]]; then
    echo "==> FATAL: ${GEN_PROBE_LABEL:-gen_app probe} left $GEN_PROBE_REGISTRY changed" \
      "(pristine=$GEN_PROBE_PRISTINE_SHA after the probe=$post_sha). It was repaired from the snapshot; a probe writes only its" \
      "own app's registry." >&2
    exit 2
  fi
}

# run_gen_probe <probe-relative-path> <label>
# Snapshots the registry, installs the interrupt trap, runs `mix run <probe>` from
# samen_core, verifies and cleans up on every path, then reports PASSED/FAILED like the
# other ci.sh steps.
GEN_PROBE_BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gen_probe_bin"
run_gen_probe() {
  local probe_rel="$1"
  local label="$2"

  GEN_PROBE_SNAP="$(mktemp "${TMPDIR:-/tmp}/samen_ci_registry_snapshot.XXXXXX")"
  cp "$GEN_PROBE_REGISTRY" "$GEN_PROBE_SNAP"
  GEN_PROBE_PRISTINE_SHA="$(shasum -a 256 "$GEN_PROBE_REGISTRY" | awk '{print $1}')"
  GEN_PROBE_LABEL="$label"
  GEN_PROBE_SCRATCH="$(gen_probe_scratch_stem "$probe_rel")"
  # ADR-053 P6 — the generated app's COMPILED HEX dependencies come from a content-keyed cache
  # (scripts/gen_deps_cache.py: key = mix.lock + toolchain + MIX_ENV + build env + the deps' app env; immutable,
  # manifest-verified entries; samen_core/samen_web/the app always compile fresh). SAMEN_GEN_DEPS_CACHE=off disables it,
  # =<dir> relocates it; `scripts/ci` strips the HELPER seam so only this function can arm it.
  local -x SAMEN_GEN_DEPS_CACHE="${SAMEN_GEN_DEPS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/samen/gen_deps}"
  local -x SAMEN_GEN_DEPS_CACHE_HELPER="$REPO_ROOT/scripts/gen_deps_cache.py"
  if [[ "$SAMEN_GEN_DEPS_CACHE" == off ]]; then unset SAMEN_GEN_DEPS_CACHE_HELPER; fi
  # a private HEX_HOME for this probe's `mix deps.get` (see gen_probe_make_hex_home): GEN_PROBE_SHARED_HEX=1 keeps the
  # shared one (only for reproducing the collision, never set in ci.sh or by the driver)
  if [[ "${GEN_PROBE_SHARED_HEX:-0}" != 1 ]]; then
    GEN_PROBE_HEX_HOME="$(gen_probe_make_hex_home)" || { echo "==> $label: cannot make a private HEX_HOME" >&2; return 1; }
  fi
  # A private temporary directory: the development key store of a generated app defaults to a directory under the system
  # temp directory that every checkout of this machine shares, so a probe would read (and depend on) whatever another run
  # left there. The probe gets its own, removed with it. The path is resolved: the key directory rules refuse a symlink.
  GEN_PROBE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/samen_ci_probe_tmp.XXXXXX")" && GEN_PROBE_TMP="$(cd "$GEN_PROBE_TMP" && pwd -P)" ||
    { echo "==> $label: cannot make a private temporary directory" >&2; return 1; }
  # `Samen.TestDb` of every process the probe starts writes the databases it makes into this file
  GEN_PROBE_DB_RECORD=""
  GEN_PROBE_DB_PATTERN="$(gen_probe_database_pattern "$probe_rel")"
  local -x SAMEN_TEST_DB_RECORD=""
  if [[ -n "$GEN_PROBE_DB_PATTERN" ]]; then
    GEN_PROBE_DB_RECORD="$GEN_PROBE_TMP/databases"
    : >"$GEN_PROBE_DB_RECORD"
    SAMEN_TEST_DB_RECORD="$GEN_PROBE_DB_RECORD"
  fi
  GEN_PROBE_RESTORED=0

  # GEN_PROBE_GUARD_DISABLE_TRAP=1 skips installing the interrupt trap while keeping
  # everything else identical. NEVER set this
  # in ci.sh itself — it exists ONLY so scripts/interrupt_probe_test.sh's negative control
  # can prove the harness is refutable: same code path, trap removed, kill → residue.
  if [[ "${GEN_PROBE_GUARD_DISABLE_TRAP:-0}" != 1 ]]; then
    trap gen_probe_restore SIGINT SIGTERM ERR EXIT
  fi

  # samen_core is compiled BEFORE the probe gets its own temporary directory: Mix keeps its build lock under the system temp
  # directory, so two probes with private ones would not see each other's lock and could write one `_build` at the same time.
  # Once it is compiled, the probes only read it.
  local compiled
  if ! compiled="$(cd "$REPO_ROOT/samen_core" && mix compile 2>&1)"; then
    printf '%s\n' "$compiled"
    gen_probe_restore
    trap - SIGINT SIGTERM ERR EXIT
    echo "==> $label: FAILED (samen_core does not compile)"
    return 1
  fi

  # the probe's `mix deps.get` is asked again when Hex could not be reached, and only then (scripts/gen_probe_bin/mix)
  local -x GEN_PROBE_REAL_MIX
  GEN_PROBE_REAL_MIX="$(command -v mix)"
  local -x PATH="$GEN_PROBE_BIN:$PATH"
  local -x TMPDIR="$GEN_PROBE_TMP"

  echo ""
  echo "==> Running $label"
  local code=0
  # HEX_HOME is exported to the probe (and its generated app's `mix deps.get`) only when a private one was made
  if [[ -n "$GEN_PROBE_HEX_HOME" ]]; then local -x HEX_HOME="$GEN_PROBE_HEX_HOME"; fi
  (cd "$REPO_ROOT/samen_core" && mix run "$probe_rel") || code=$?

  gen_probe_restore
  trap - SIGINT SIGTERM ERR EXIT

  if [[ "$code" != 0 ]]; then
    echo "==> $label: FAILED (exit $code)"
    return "$code"
  fi
  echo "==> $label: PASSED"
}
