#!/usr/bin/env bash
# scripts/sabotage_selection_test.sh — regression harness for sabotage.sh's SELECTION
# logic (ADR-047 batch A4, fold (a)).
#
# THE BUG THIS PINS. `--changed [<ref>]` is the verifier primitive ("replay the
# sabotages relevant to my diff"). It derived its touched set from
# `git diff --name-only <ref>`, which lists ONLY TRACKED paths — so any batch that ADDS
# files silently under-selected. A3 hit this for real: its own new patches 247, 248 and
# 249 touch `samen_core/lib/samen/ai/agent/{tool_result,tools}.ex`, which were BRAND NEW,
# so `--changed HEAD` selected 11 patches and MISSED three of that batch's four. A
# verifier who trusted `--changed` alone would have certified A3 without ever replaying
# its own tool-result sabotages. An under-selecting selector is worse than no selector,
# because it reports a confident green over a hole.
#
# THE FIX. `--changed` now unions `git diff --name-only <ref>` with
# `git ls-files --others --exclude-standard`, and the FILTERED banner/label says
# `changed=<ref>+untracked` so the union is visible in the run's own output.
#
# WHAT THIS SCRIPT PROVES (all via `--list`, so NO patch is ever applied and no test runs):
#
#   1. POSITIVE — an untracked patch whose touched file is itself UNTRACKED IS selected
#      by `--changed HEAD`. This is the exact A3 miss, reproduced and closed.
#   2. THE MECHANISM IS THE UNION, not an accident — the same probe path is asserted
#      ABSENT from `git diff --name-only HEAD` (it is untracked, so git diff cannot see
#      it) and PRESENT in `git ls-files --others --exclude-standard`. Without this the
#      positive case could pass merely because the file happened to be tracked.
#   3. NEGATIVE CONTROL (anti-tautology) — a patch touching a path that is NEITHER
#      changed NOR untracked is NOT selected. Without this, "selects everything" would
#      pass assertion 1.
#   4. THE BANNER IS HONEST — the `--list` header for a `--changed` run names the union
#      (`changed=HEAD+untracked`), so a reader can never mistake it for the tracked-only
#      selector that shipped before.
#   5. FILTERS STILL COMPOSE AS AN INTERSECTION — `--changed HEAD --range` narrows to the
#      intersection and does not resurrect the probe patch.
#   6. `--not-app X` IS THE COMPLEMENT OF `--app X` (issue #30) — together they partition
#      the corpus exactly (disjoint, total, name for name); the flag refuses repetition
#      and composes as an intersection.
#   7. `--shard <i>/<n>` PARTITIONS the selection (disjoint, total, name for name; composes with
#      `--range`; bad specs and repeats refused) — the split the N-lane corpus runs one shard per lane on.
#
# Usage: scripts/sabotage_selection_test.sh
# Exit:  0 if every assertion passes; non-zero + FAIL lines otherwise.
# Residue: NONE — every scratch file is created under scripts/sabotages/ + samen_core/lib/
# with a distinctive `__sabotage_selection_probe` name and removed on EVERY exit path
# (trap covering EXIT/INT/TERM). Nothing tracked is ever modified.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SABOTAGE="$REPO_ROOT/scripts/sabotage.sh"

PROBE_SRC_REL="samen_core/lib/samen/__sabotage_selection_probe.ex"
PROBE_SRC="$REPO_ROOT/$PROBE_SRC_REL"
# Six digits keep the probes out of every real --range window and off every number a patch has (the lint refuses a shared one).
PROBE_PATCH="$REPO_ROOT/scripts/sabotages/999999-sabotage-selection-probe.patch"
ABSENT_PATCH="$REPO_ROOT/scripts/sabotages/999998-sabotage-selection-absent-probe.patch"
ABSENT_REL="samen_core/lib/samen/__sabotage_selection_absent.ex"

pass_count=0
fail_count=0
ok()  { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

cleanup() {
  rm -f "$PROBE_SRC" "$PROBE_PATCH" "$ABSENT_PATCH"
}
trap cleanup EXIT INT TERM

# A probe patch carrying the house header set (APP/TEST_FILES/MUST_FAIL) so the ALWAYS-ON
# header preflight (scripts/sabotage_lint.sh) stays green while these probes exist. The
# body is never applied — every assertion below runs `--list`.
write_probe_patch() { # write_probe_patch <patch-path> <touched-rel-path>
  cat > "$1" <<EOF
# SABOTAGE: scripts/sabotage_selection_test.sh scratch probe — NEVER applied (every
# assertion in that harness runs --list, which applies nothing). Present only for the
# lifetime of that script; removed on every exit path.
# APP: samen_core
# TEST_FILES: test/ai/agent_tools_test.exs
# MUST_FAIL: sabotage selection probe
diff --git a/$2 b/$2
--- a/$2
+++ b/$2
@@ -1,1 +1,1 @@
-# probe
+# probe (sabotaged)
EOF
}

echo "== sabotage.sh --changed selection: untracked files must be in the touched set =="

# The probe SOURCE file is created but NEVER `git add`ed — it is untracked, exactly like
# a brand-new module mid-batch.
printf '# probe\n' > "$PROBE_SRC"
write_probe_patch "$PROBE_PATCH" "$PROBE_SRC_REL"
# ...and a second probe patch touching a path that does not exist and was never changed.
write_probe_patch "$ABSENT_PATCH" "$ABSENT_REL"

listing="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --changed HEAD --list 2>&1)"
list_status=$?

if [[ $list_status -ne 0 ]]; then
  echo "$listing"
  bad "--changed HEAD --list exited $list_status (expected 0)"
else
  ok "--changed HEAD --list exited 0"
fi

# 2. THE MECHANISM: git diff cannot see the probe; ls-files --others can.
if (cd "$REPO_ROOT" && git diff --name-only HEAD) | grep -qxF "$PROBE_SRC_REL"; then
  bad "precondition broken: $PROBE_SRC_REL is TRACKED — assertion 1 would be vacuous"
else
  ok "precondition: git diff --name-only HEAD does NOT list the untracked probe (the old selector's blind spot)"
fi

if (cd "$REPO_ROOT" && git ls-files --others --exclude-standard) | grep -qxF "$PROBE_SRC_REL"; then
  ok "git ls-files --others --exclude-standard DOES list the untracked probe (the union's second half)"
else
  bad "git ls-files --others --exclude-standard did not list $PROBE_SRC_REL"
fi

# 1. POSITIVE: the untracked-file patch is selected.
if grep -qF "999999-sabotage-selection-probe.patch" <<<"$listing"; then
  ok "--changed HEAD SELECTS a patch whose only touched file is UNTRACKED (the A3 247/248/249 miss, closed)"
else
  echo "$listing"
  bad "--changed HEAD did NOT select the untracked-file patch — the union regressed"
fi

# 3. NEGATIVE CONTROL: a patch touching a neither-changed-nor-untracked path is NOT
#    selected. Without this, a selector that returned every patch would pass above.
if grep -qF "999998-sabotage-selection-absent-probe.patch" <<<"$listing"; then
  echo "$listing"
  bad "--changed HEAD selected a patch touching an UNCHANGED, UNTRACKED-ABSENT path — the filter is vacuous"
else
  ok "NEGATIVE CONTROL: a patch touching a neither-changed-nor-untracked path is NOT selected"
fi

# 4. THE BANNER IS HONEST about what the touched set actually contains.
if grep -qF "changed=HEAD+untracked" <<<"$listing"; then
  ok "the FILTERED selection banner names the union (changed=HEAD+untracked) — no silent widening"
else
  echo "$listing"
  bad "the --changed banner does not disclose the untracked half of the union"
fi

# 5. FILTERS STILL COMPOSE AS AN INTERSECTION (the union widened the touched set, it did
#    not turn --changed into a union WITH the other filters).
narrowed="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --changed HEAD --range 1-2 --list 2>&1)"
if grep -qF "999999-sabotage-selection-probe.patch" <<<"$narrowed"; then
  echo "$narrowed"
  bad "--changed + --range did not intersect: the out-of-range probe survived"
else
  ok "filters still COMPOSE as an intersection (--changed HEAD --range 1-2 excludes the probe)"
fi

# 6. --not-app IS THE COMPLEMENT OF --app (issue #30: the two lanes of
#    scripts/sabotage-lanes.sh). The pair must PARTITION the corpus: disjoint, and
#    together total. A gap would let the lanes certify a subset as the full run.
cleanup
names() { bash "$SABOTAGE" "$@" --list 2>&1 | sed -n 's/^  \([0-9][^ ]*\.patch\).*/\1/p' | sort; }
all_names="$(cd "$REPO_ROOT" && names)"
core_names="$(cd "$REPO_ROOT" && names --app samen_core)"
rest_names="$(cd "$REPO_ROOT" && names --not-app samen_core)"
n_all=$(grep -c . <<<"$all_names"); n_core=$(grep -c . <<<"$core_names"); n_rest=$(grep -c . <<<"$rest_names")
if [[ $n_core -gt 0 && $n_rest -gt 0 && $((n_core + n_rest)) -eq $n_all ]]; then
  ok "--app samen_core ($n_core) + --not-app samen_core ($n_rest) = the whole corpus ($n_all)"
else
  bad "--app/--not-app do not sum to the corpus: $n_core + $n_rest != $n_all"
fi
if [[ -z "$(comm -12 <(echo "$core_names") <(echo "$rest_names"))" ]]; then
  ok "--app and --not-app are DISJOINT (no patch in both lanes)"
else
  bad "a patch is selected by both --app and --not-app"
fi
if [[ "$(sort <<<"$core_names"$'\n'"$rest_names" | grep .)" == "$(grep . <<<"$all_names")" ]]; then
  ok "their union is exactly the default selection, name for name"
else
  bad "the --app/--not-app union differs from the default selection"
fi
twice="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --not-app samen_core --not-app samen_web --list 2>&1)"; rc=$?
if [[ $rc -eq 2 ]] && grep -qF -- "--not-app given twice" <<<"$twice"; then
  ok "--not-app twice is an error (exit 2), like every other repeated flag"
else
  bad "--not-app twice was accepted (exit $rc)"
fi
empty="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --app samen_core --not-app samen_core --list 2>&1 | tail -1)"
if grep -qF "SABOTAGE SELECTION: 0 of" <<<"$empty"; then
  ok "--app X --not-app X composes as an intersection (empty)"
else
  echo "$empty"; bad "--app X --not-app X did not intersect to empty"
fi

# 7. --shard <i>/<n> PARTITIONS whatever the other filters selected (ADR-053 P3: one shard per lane of the
#    N-lane corpus). Disjoint, total, name for name; composes with --range as an intersection; a bad spec or a
#    repeated flag is a usage error.
for n in 3 4; do
  union=""; sizes=""
  for i in $(seq 1 "$n"); do
    part="$(cd "$REPO_ROOT" && names --shard "$i/$n")"
    union+="$part"$'\n'; sizes+="$(grep -c . <<<"$part") "
  done
  if [[ "$(sort <<<"$union" | grep .)" == "$(grep . <<<"$all_names")" ]]; then
    ok "--shard 1..$n/$n: the union is exactly the default selection, name for name (sizes: ${sizes% })"
  else
    bad "--shard $n: the shards' union differs from the default selection"
  fi
  if [[ -z "$(sort <<<"$union" | grep . | uniq -d)" ]]; then ok "--shard x/$n: the shards are DISJOINT"; else bad "--shard x/$n: a patch is in two shards"; fi
done
r_all="$(cd "$REPO_ROOT" && names --range 100-140)"
r_u="$( (cd "$REPO_ROOT" && for i in 1 2 3; do names --range 100-140 --shard "$i/3"; done) | sort | grep .)"
if [[ "$r_u" == "$(grep . <<<"$r_all")" ]]; then ok "--shard composes with --range (the union of the shards = the range's selection)"; else bad "--shard x/3 --range does not partition the range"; fi
for spec in 0/3 4/3 1/0 a/b 2; do
  out="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --shard "$spec" --list 2>&1)"; rc=$?
  if [[ $rc -eq 2 ]] && grep -qF -- "--shard wants" <<<"$out"; then ok "--shard $spec is refused (exit 2)"; else bad "--shard $spec was accepted (exit $rc)"; fi
done
twice="$(cd "$REPO_ROOT" && bash "$SABOTAGE" --shard 1/2 --shard 2/2 --list 2>&1)"; rc=$?
[[ $rc -eq 2 ]] && grep -qF -- "--shard given twice" <<<"$twice" && ok "--shard twice is an error (exit 2)" || bad "--shard twice was accepted (exit $rc)"

cleanup

# Residue check: the probes are gone and the tree is exactly as we found it.
if [[ -e "$PROBE_SRC" || -e "$PROBE_PATCH" || -e "$ABSENT_PATCH" ]]; then
  bad "scratch residue left behind"
else
  ok "zero residue (probe source + both probe patches removed)"
fi

echo ""
echo "sabotage-selection harness: $pass_count passed, $fail_count failed"
[[ $fail_count -eq 0 ]] || { echo "SABOTAGE SELECTION HARNESS: FAILED"; exit 1; }
echo "SABOTAGE SELECTION HARNESS: ALL PASSED"
