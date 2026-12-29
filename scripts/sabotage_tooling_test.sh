#!/usr/bin/env bash
# scripts/sabotage_tooling_test.sh — red-path harness for `scripts/sabotage new` and `scripts/sabotage reanchor`
# (ADR-053 P3; C8 is the re-anchor refusal).
#
# Every case runs the REAL scripts (sabotage, sabotage.sh, sabotage_lint.sh, double-sweep.sh, counts,
# sabotage_new.sh, sabotage_reanchor.py) copied into a throwaway git repo that has an `origin/main` ref and a
# FAKE `mix` on PATH — no Elixir, no DB, seconds. The fake `mix test` flips a named test when its lib file
# carries a marker, fails to compile on `BROKEN`, and can be told to stop flipping (FAKE_MIX_NOFLIP=1) or to
# fail its baseline (FAKE_MIX_RED=1). Each refusal is paired with a positive control (a case that succeeds)
# and asserts the tree is left EXACTLY as it was.
#
#   new        N1 happy path (header format, byte-exact restore, next number, counts) · N2 an interpolated
#              MUST_FAIL · N3 a MUST_FAIL absent from the test source · N4 a compile/migration breaker ·
#              N5 a captured UNSTAGED fix · N6 the staged-fix workflow (positive control: the staged fix is
#              neither captured nor lost) · N7 no anchor against origin/main · N8 a sabotage that flips
#              nothing · N9 no edit against the index / an untracked file · N10 the wrong test named ·
#              N11 numbering · N12 unstaged WIP beside the sabotage is captured but never LOST (kept copy) ·
#              N13 a double sweep that cannot run is reported as that, with its reason · N15 an emptied file, a deleted module · N16 more than 80 deleted lines
#   ledger     L1 a LISTED patch whose build is refused with the required substring is KILLED (a pass) · L2 refused
#              WITHOUT the substring: wrong refusal · L3 listed but the build SUCCEEDS: stale entry, whatever the tests
#              do · L4 refused and NOT listed: fails exactly as before (no global leniency) · L5 an entry naming a patch
#              that does not exist / an empty substring / a duplicate fails at the start · L6 a KILLED patch is
#              restored byte-exact and the other listed patches are still replayed
#   reanchor   R0 already applies · R1 re-anchored (3-way, header byte-identical, proven) · R2 a conflict ·
#              R3 (C8) the named test no longer fails under the re-anchored patch · R4 the named test is gone ·
#              R5 a red baseline · R6 unknown / ambiguous numbers · R7 (C8) a patch outside the corpus
#
#   reauthor   A1 a hand re-authored patch whose header is byte-identical, applies and still flips its named test PASSES
#              (patch and tree untouched) · A2 a header changed by one byte is refused · A3 a mutation that no longer flips
#              is refused · A4 a patch that does not apply is refused · A5 a patch new on this branch has no header to
#              compare, says so, and is still proven by its flip
#
# Usage: scripts/sabotage_tooling_test.sh [new|new-counts|new-refusals|new-refusals-b|new-tree|reanchor|reauthor|ledger|go-on]    (default: all)
#   new = new-counts (N1) + new-refusals (N2-N13, N15, N16) + new-tree (N14); each part builds its own fixtures    Residue: none (temp dir).
set -uo pipefail

# the fixture must never act on the REAL repo (SAMEN_SABOTAGE_ROOT points sabotage_new.sh at one)
unset SAMEN_SABOTAGE_ROOT

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WHICH="${1:-all}"
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPTS_DIR/fixture_guard.sh" || { echo "sabotage_tooling_test: cannot load fixture_guard.sh" >&2; exit 1; }
T="$(fixture_mktemp samen_sabotage_tooling)" || { echo "sabotage_tooling_test: no usable temp root — refusing to run, nothing was touched" >&2; exit 1; }
fixture_arm "$T" "$(cd "$SCRIPTS_DIR/.." && pwd)" sabotage_tooling_test || exit 1
_fg_exit() { local rc=$?; fixture_finish || rc=1; rm -rf "$T"; trap - EXIT; exit "$rc"; }
trap _fg_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass_count=0; fail_count=0
ok()  { pass_count=$((pass_count + 1)); echo "PASS: $*"; }
bad() { fail_count=$((fail_count + 1)); echo "FAIL: $*"; }
eq()  { if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$3 — got [$1], want [$2]"; fi; }
says()   { if grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3 — never said: $2"; sed 's/^/      | /' "$1" | tail -15; fi; }
silent() { if grep -qF -- "$2" "$1"; then bad "$3 — wrongly said: $2"; else ok "$3"; fi; }

BIN="$T/bin"; mkdir -p "$BIN"
cat > "$BIN/mix" <<'FAKE'
#!/usr/bin/env bash
[[ "$1" == test ]] || exit 0
shift
f=lib/a.ex
if [[ -n "${FAKE_MIX_HOLD:-}" ]] && ! grep -q 'def limit, do: 11' "$f"; then   # interruptible while the tree is NOT sabotaged (the baseline run): announce, wait for the release file
  : > "$FAKE_MIX_HOLD"; while [[ ! -e "$FAKE_MIX_HOLD.release" ]]; do sleep 0.1; done
fi
if [[ -n "${FAKE_MIX_RESIDUE:-}" ]] && grep -q "def limit, do: $FAKE_MIX_RESIDUE" "$f"; then echo "# residue" >> "$f"; fi
if grep -q BROKEN "$f"; then echo "** (CompileError) lib/a.ex: boom"; exit 1; fi
if grep -q REFUSED "$f"; then
  printf '== Compilation error in file lib/a.ex ==\n** (Spark.Error.DslError) [A]\n  reveal action violates the probe rule: :reveal_x takes the identity argument :actor_id: nope\n'; exit 1
fi
fails=()
if [[ -z "${FAKE_MIX_NOFLIP:-}" ]]; then
  grep -q 'def ok?, do: false' "$f" && fails+=("ok is true")
  grep -q 'def limit, do: 11' "$f" && fails+=("limit is ten")
fi
[[ -n "${FAKE_MIX_RED:-}" ]] && fails+=("ok is true")
for a in "$@"; do
  [[ "$a" == test/name_test.exs ]] && ! grep -q 'def name, do: "b"' "$f" && fails+=("name is b")
done
(( ${#fails[@]} )) || { echo "all tests passed"; exit 0; }
i=0; for t in "${fails[@]}"; do i=$((i + 1)); echo "  $i) test $t (ATest)"; done
exit 2
FAKE
chmod +x "$BIN/mix"
# a `tar` that can be told to fail (FAKE_TAR_FAIL=1): the double sweep's extract of the base then fails for real
REAL_TAR="$(command -v tar)"
printf '#!/usr/bin/env bash\n[[ -n "${FAKE_TAR_FAIL:-}" ]] && exit 1\nexec "%s" "$@"\n' "$REAL_TAR" > "$BIN/tar"; chmod +x "$BIN/tar"
# counts.py asks `elixir <engine> list <file>` for a file's mutants: three, always
printf '#!/usr/bin/env bash\nprintf "m1\\nm2\\nm3\\n"\n' > "$BIN/elixir"; chmod +x "$BIN/elixir"

F="$T/fx"
git_() { git -C "$F" -c user.email=t@t -c user.name=t "$@"; }

# Everything scripts/counts derives a number from, in miniature: ONE patch (naming the driver guard test), one
# watch-list row, two ADRs, two verifiers, the four gate scripts, CLAUDE.md's six counts and the seven front-door
# docs. All current at the base; adding a patch makes `sabotages`, `corpus_targets` and `corpus_mutants` stale in
# CLAUDE.md and `sabotages` stale in README.md and docs/guides/cookbook.md.
mkcounts_fixture() {
  mkdir -p "$F/scripts/mutation" "$F/docs/adr" "$F/docs/guides" "$F/samen_core/lib/mix/tasks" "$F/samen_core/priv/templates" "$F/driftwood" "$F/pawchart"
  printf 'defmodule ADriverGuardTest do\n  test "guard", do: assert(true)\nend\n' > "$F/app1/test/ci_driver_guard_test.exs"
  : > "$F/scripts/mutation/mutate.exs"
  cat > "$F/scripts/mutate.sh" <<'STUB'
#!/usr/bin/env bash
corpus=0; for a in "$@"; do [[ "$a" == --corpus ]] && corpus=1; done
rows=1; (( corpus )) && rows=$(ls scripts/sabotages/*.patch | wc -l | tr -d ' ')
echo "MUTATION TARGETS: $rows rows"
for ((i = 1; i <= rows; i++)); do printf 'app1/lib/a.ex\tx%d\n' "$i"; done
STUB
  : > "$F/docs/adr/ADR-001-a.md"; : > "$F/docs/adr/ADR-002-b.md"
  : > "$F/samen_core/lib/mix/tasks/samen.verify.one.ex"; : > "$F/samen_core/lib/mix/tasks/samen.verify.two.ex"
  printf 'echo "--- step 1/3: a"\n' > "$F/samen_core/priv/templates/ci_sh.eex"
  printf 'echo "--- step 1/4: a"\n' > "$F/samen_core/priv/templates/ci_sh_api.eex"
  printf 'echo "--- step 1/5: a"\n' > "$F/driftwood/ci.sh"; printf 'echo "--- step 1/6: a"\n' > "$F/pawchart/ci.sh"
  local ad='<!--count:adrs-->2<!--/count-->' ve='<!--count:verifiers-->2<!--/count-->' ga='<!--count:gate_steps_app-->3<!--/count-->'
  local gi='<!--count:gate_steps_app_api-->4<!--/count-->' gd='<!--count:gate_steps_driftwood-->5<!--/count-->' gp='<!--count:gate_steps_pawchart-->6<!--/count-->' sa='<!--count:sabotages-->1<!--/count-->'
  printf '# doc\n- total %s\n- driver <!--count:driver_sabotages-->1–1<!--/count-->\n- watch <!--count:watchlist_modules-->1<!--/count--> <!--count:watchlist_mutants-->3<!--/count-->\n- corpus <!--count:corpus_targets-->1<!--/count--> <!--count:corpus_mutants-->3<!--/count-->\n' "$sa" > "$F/CLAUDE.md"
  printf '%s %s %s\n' "$ad" "$gi" "$sa" > "$F/README.md"
  printf '%s\n' "$ad" > "$F/docs/README.md"; printf '%s\n' "$ad" > "$F/docs/adr/README.md"
  printf '%s %s %s %s\n' "$ve" "$ga" "$gd" "$gp" > "$F/docs/guides/gate-failures.md"
  printf '%s\n' "$ga" > "$F/docs/guides/getting-started.md"; printf '%s %s\n' "$ga" "$sa" > "$F/docs/guides/cookbook.md"
  printf '%s\n' "$ga" > "$F/docs/guides/generators.md"
}

build_fixture() { # build the pristine fixture repo at $F (done ONCE; see mkfix)
  rm -rf "$F"; mkdir -p "$F/scripts/sabotages" "$F/app1/lib" "$F/app1/test"
  local f
  for f in sabotage sabotage.sh sabotage_lint.sh sabotage_new.sh sabotage_reanchor.sh sabotage_reanchor.py double-sweep.sh counts counts.py; do
    cp "$SCRIPTS/$f" "$F/scripts/$f"
  done
  : > "$F/app1/mix.exs"
  cat > "$F/app1/lib/a.ex" <<'EOF'
defmodule A do
  def ok?, do: true
  def name, do: "a"
  # filler one
  # filler two
  # filler three
  # filler four
  # filler five
end
EOF
  cat > "$F/app1/test/a_test.exs" <<'EOF'
defmodule ATest do
  test "ok is true", do: assert(A.ok?())
end
EOF
  mkcounts_fixture
  git -C "$F" init -q -b main
  # the one existing patch (ok? -> false), generated by git itself so its index lines are real
  sed -i.bak 's/def ok?, do: true/def ok?, do: false/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  { printf '# SABOTAGE: existing\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs test/ci_driver_guard_test.exs\n# MUST_FAIL: ok is true\n'
    git -C "$F" add -N app1/lib/a.ex; git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/1-existing.patch"
  git -C "$F" rm -q --cached app1/lib/a.ex 2>/dev/null; git -C "$F" reset -q 2>/dev/null
  sed -i.bak 's/def ok?, do: false/def ok?, do: true/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  git_ add -A; git_ commit -q -m base
  git_ update-ref refs/remotes/origin/main HEAD
  # the branch under test adds a function (far below ok?) and its test
  python3 - "$F" <<'PY'
import sys
r = sys.argv[1]
p = r + "/app1/lib/a.ex"
s = open(p).read().replace("  # filler five\nend\n", "  # filler five\n  def limit, do: 10\n\n  # doc\n  def max, do: 99\nend\n")
open(p, "w").write(s)
p = r + "/app1/test/a_test.exs"
s = open(p).read().replace("end\n", '  test "limit is ten", do: assert(A.limit() == 10)\nend\n')
open(p, "w").write(s)
PY
  git_ add -A; git_ commit -q -m branch
}
# Every case starts from the SAME pristine fixture, so it is built once (~60 files, a git init, two commits) and
# each case gets a copy-on-write clone of it (one clonefile(2) per tree on APFS, a plain copy elsewhere). Building
# it 14 times was a few hundred file creations and renames, and file creation is what stalls on a loaded disk.
TPL="$T/tpl"
mkfix() {
  if [[ ! -d "$TPL" ]]; then
    local real_f="$F"; F="$TPL"; build_fixture; F="$real_f"
  fi
  rm -rf "$F"
  if [[ "$(uname)" == Darwin ]]; then cp -Rpc "$TPL" "$F" 2>/dev/null || { rm -rf "$F"; cp -Rp "$TPL" "$F"; }
  else cp -a --reflink=auto "$TPL" "$F"; fi
}
sab() { # sab <outfile> <args…> — run the fixture's scripts/sabotage; RC
  local o="$1"; shift
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/sabotage "$@" ) > "$o" 2>&1; RC=$?
}
sabotage_limit() { sed -i.bak 's/def limit, do: 10/def limit, do: 11/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; }
sha_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
tree_state() { { git -C "$F" status --porcelain; git -C "$F" diff; git -C "$F" diff --cached; } | shasum -a 256 | cut -d' ' -f1; }
no_patch() { [[ -z "$(ls "$F/scripts/sabotages" | grep -v '^1-existing.patch$' | grep -v '^2-limit-eleven.patch$')" ]]; }
NEWARGS=(limit-eleven --app app1 --test-file test/a_test.exs --must-fail "limit is ten")

run_new() { run_new_counts; run_new_refusals; run_new_refusals_b; run_new_tree; }

run_new_counts() {
  echo "== new: the happy path and its counts =="
  # N1 ─ happy path
  mkfix; sabotage_limit
  sab "$T/n1" new "${NEWARGS[@]}" --description "the limit guard is dropped" -- app1/lib/a.ex
  eq "$RC" 0 "N1: a sabotage edit becomes a patch"
  says "$T/n1" "SABOTAGE NEW: CREATED scripts/sabotages/2-limit-eleven.patch" "N1: ... numbered one past the highest (1 -> 2)"
  says "$T/n1" "anchored  : the patch does not apply at PREV" "N1: ... anchored by the double sweep itself"
  eq "$(head -6 "$F/scripts/sabotages/2-limit-eleven.patch")" "$(printf '# SABOTAGE: the limit guard is dropped\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: limit is ten')" "N1: ... in the exact existing header format"
  eq "$(sed -n 7p "$F/scripts/sabotages/2-limit-eleven.patch")" "diff --git a/app1/lib/a.ex b/app1/lib/a.ex" "N1: ... followed by the diff"
  ( cd "$F" && git diff --quiet -- app1/lib/a.ex ) && ok "N1: the lib file is restored byte-exact from the index" || bad "N1: a.ex still differs from the index"
  ( cd "$F" && git apply --check scripts/sabotages/2-limit-eleven.patch ) && ok "N1: the patch applies to the restored tree" || bad "N1: patch does not apply"
  eq "$(grep -c 'count:sabotages-->2<' "$F/CLAUDE.md")" 1 "N1: scripts/counts --write updated CLAUDE.md (1 -> 2), no hand edit"
  eq "$(git -C "$F" status --porcelain | LC_ALL=C sort | tr '\n' ' ')" " M CLAUDE.md  M README.md  M docs/guides/cookbook.md ?? scripts/sabotages/2-limit-eleven.patch " "N1: ... and nothing else in the tree changed but the counts' files"
  # the counts are ALL current when it succeeds: CLAUDE.md's six (the corpus ones move with the new patch) and the docs
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --check > "$T/n1c" 2>&1 ); eq "$?" 0 "N1: every count in CLAUDE.md is current after sabotage new (corpus targets and mutants included)"
  says "$T/n1c" "COUNTS: OK (6 count" "N1: ... all six checked"
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --check --docs > "$T/n1d" 2>&1 ); eq "$?" 0 "N1: the README/docs front-door numbers are current after sabotage new"
  # `sabotage new` writes the counts through ONE process (--all: CLAUDE.md's run, then the docs'); its output is exactly the two runs'
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --check > "$T/n1e" 2>&1; PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --check --docs >> "$T/n1e" 2>&1 )
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --check --all > "$T/n1f" 2>&1 ); eq "$?" 0 "N1: counts --check --all passes when both documents are current"
  eq "$(cat "$T/n1f")" "$(cat "$T/n1e")" "N1: ... and prints exactly what the two separate runs print"
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/counts --write --all --snapshot "$T/n1snap" > "$T/n1g" 2>&1 ); eq "$?" 0 "N1: counts --write --all --snapshot succeeds on a current tree"
  eq "$(cd "$T/n1snap" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" "./CLAUDE.md ./README.md ./docs/README.md ./docs/adr/README.md ./docs/guides/cookbook.md ./docs/guides/gate-failures.md ./docs/guides/generators.md ./docs/guides/getting-started.md " "N1: ... and the snapshot holds every file --write can rewrite"
  eq "$(grep -c 'count:sabotages-->2<' "$F/README.md")" 1 "N1: ... README.md's sabotage count moved 1 -> 2"
  eq "$(grep -c 'count:sabotages-->2<' "$F/docs/guides/cookbook.md")" 1 "N1: ... and the cookbook's"
  eq "$(grep -c 'count:corpus_targets-->2<' "$F/CLAUDE.md")" 1 "N1: ... and CLAUDE.md's corpus target count (not only the sabotage ones)"
}

run_new_refusals() {
  echo "== new: refusals leave the tree as it was =="
  # N2 ─ an interpolated MUST_FAIL
  mkfix; sabotage_limit; before="$(tree_state)"; sum="$(sha_of "$F/app1/lib/a.ex")"
  sab "$T/n2" new limit-eleven --app app1 --test-file test/a_test.exs --must-fail 'limit is #{n}' -- app1/lib/a.ex
  eq "$RC" 1 "N2: an interpolated MUST_FAIL is refused"
  says "$T/n2" "contains an interpolation" "N2: ... with the interpolation pitfall explained"
  says "$T/n2" "grep -F" "N2: ... naming the grep -F rule"
  eq "$(tree_state)" "$before" "N2: ... and the tree is exactly as it was"
  eq "$(sha_of "$F/app1/lib/a.ex")" "$sum" "N2: ... sabotage edit included"
  no_patch && ok "N2: ... and no patch was kept" || bad "N2: a patch was kept"

  # N3 ─ a MUST_FAIL that is not in the test source
  mkfix; sabotage_limit; before="$(tree_state)"
  sab "$T/n3" new limit-eleven --app app1 --test-file test/a_test.exs --must-fail 'limit is eleven' -- app1/lib/a.ex
  eq "$RC" 1 "N3: a MUST_FAIL absent from the test source is refused"
  says "$T/n3" "not found literally (grep -F)" "N3: ... saying why"
  eq "$(tree_state)" "$before" "N3: ... tree untouched"

  # N4 ─ a compile / migration breaker
  mkfix; sed -i.bak 's/def limit, do: 10/def limit, do: BROKEN/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  before="$(tree_state)"; sum="$(sha_of "$F/app1/lib/a.ex")"
  sab "$T/n4" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 1 "N4: a sabotage that breaks the compile is refused"
  says "$T/n4" "NO named test failure" "N4: ... because the harness cannot see a named flip"
  says "$T/n4" "compile or a migration" "N4: ... explained"
  eq "$(tree_state)" "$before" "N4: ... tree exactly as it was"
  eq "$(sha_of "$F/app1/lib/a.ex")" "$sum" "N4: ... the user's edit kept"
  no_patch && ok "N4: ... no patch kept" || bad "N4: a patch was kept"

  # N5 ─ an UNSTAGED fix captured into the patch
  mkfix; printf 'defmodule NameTest do\n  test "name is b", do: assert(A.name() == "b")\nend\n' > "$F/app1/test/name_test.exs"
  sed -i.bak 's/def name, do: "a"/def name, do: "b"/; s/def limit, do: 10/def limit, do: 11/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  before="$(tree_state)"; sum="$(sha_of "$F/app1/lib/a.ex")"
  sab "$T/n5" new limit-eleven --app app1 --test-file test/a_test.exs --test-file test/name_test.exs --must-fail "limit is ten" -- app1/lib/a.ex
  eq "$RC" 1 "N5: a patch that captured an unstaged fix is refused"
  says "$T/n5" "even WITHOUT the sabotage" "N5: ... because the baseline is red once the fix is restored away"
  says "$T/n5" "Stage the fix first" "N5: ... telling the author how to do it"
  eq "$(sha_of "$F/app1/lib/a.ex")" "$sum" "N5: ... and the fix is NOT lost: the working tree is as it was"
  eq "$(tree_state)" "$before" "N5: ... no residue"

  # N6 ─ positive control: STAGE the fix, then sabotage
  mkfix; printf 'defmodule NameTest do\n  test "name is b", do: assert(A.name() == "b")\nend\n' > "$F/app1/test/name_test.exs"
  sed -i.bak 's/def name, do: "a"/def name, do: "b"/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  git_ add app1/lib/a.ex; staged_before="$(git -C "$F" diff --cached | shasum -a 256)"
  sabotage_limit
  sab "$T/n6" new limit-eleven --app app1 --test-file test/a_test.exs --test-file test/name_test.exs --must-fail "limit is ten" -- app1/lib/a.ex
  eq "$RC" 0 "N6: with the fix STAGED the same edit becomes a patch"
  eq "$(grep -c '"b"' "$F/scripts/sabotages/2-limit-eleven.patch")" 0 "N6: ... which does not contain the staged fix"
  eq "$(git -C "$F" diff --cached | shasum -a 256)" "$staged_before" "N6: ... the index is untouched"
  eq "$(grep -c 'def name, do: "b"' "$F/app1/lib/a.ex")" 1 "N6: ... and the fix is still in the working tree"
  eq "$(grep -c 'limit, do: 10' "$F/app1/lib/a.ex")" 1 "N6: ... the sabotage is gone from it"

  # N7 ─ no anchor: sabotaging code AND naming a test that already exist at origin/main
  mkfix; sed -i.bak 's/def ok?, do: true/def ok?, do: false/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; before="$(tree_state)"
  sab "$T/n7" new ok-false --app app1 --test-file test/a_test.exs --must-fail "ok is true" -- app1/lib/a.ex
  eq "$RC" 1 "N7: a patch that fires in BOTH baselines is refused"
  says "$T/n7" "does not anchor 2-ok-false.patch against origin/main" "N7: ... by the double sweep's verdict"
  says "$T/n7" "APPLIES at PREV and every test it names ALREADY EXISTED" "N7: ... quoting its reason"
  eq "$(tree_state)" "$before" "N7: ... tree as it was"
  sab "$T/n7b" new ok-false --app app1 --test-file test/a_test.exs --must-fail "ok is true" --base nonexistent-ref -- app1/lib/a.ex
  eq "$RC" 1 "N7: an unknown --base is refused, not skipped"

  # N15 ─ a sabotage that takes the file or a module away (a changed module is a sabotage: N6)
  mkfix; : > "$F/app1/lib/a.ex"; before="$(tree_state)"
  sab "$T/n15" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 1 "N15: a sabotage that empties the file is refused"
  says "$T/n15" "leaves app1/lib/a.ex empty" "N15: ... naming the file"
  eq "$(tree_state)" "$before" "N15: ... tree as it was"
  no_patch && ok "N15: ... no patch kept" || bad "N15: a patch was kept"
  mkfix; printf '# nothing is here\n' > "$F/app1/lib/a.ex"
  sab "$T/n15b" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 1 "N15: a sabotage that deletes a whole module is refused"
  says "$T/n15b" "deletes a whole module" "N15: ... saying so"
  # N16 ─ the size limit: 81 deleted lines are refused, 80 are not (the module and the file stay in both)
  bulk() { # bulk <n>: n comment lines after the last function, committed, then deleted together with the sabotage of `limit`
    mkfix; sed -i.bak '$d' "$F/app1/lib/a.ex"; for ((i = 1; i <= $1; i++)); do echo "  # bulk $i"; done >> "$F/app1/lib/a.ex"; echo end >> "$F/app1/lib/a.ex"
    rm -f "$F/app1/lib/a.ex.bak"; git_ commit -q -am bulk; sed -i.bak '/# bulk /d' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; sabotage_limit
  }
  bulk 80; before="$(tree_state)"
  sab "$T/n16" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 1 "N16: a sabotage that deletes 81 lines is refused"
  says "$T/n16" "deletes 81 lines, more than the 80 a sabotage may" "N16: ... with the number and the limit"
  eq "$(tree_state)" "$before" "N16: ... tree as it was"
  bulk 79
  sab "$T/n16b" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 0 "N16: positive control — one that deletes 80 lines becomes a patch"
}

run_new_refusals_b() {
  echo "== new: refusals (continued) =="
  # N8 ─ a sabotage that flips nothing
  mkfix; sed -i.bak 's/def name, do: "a"/def name, do: "z"/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; before="$(tree_state)"
  sab "$T/n8" new name-z --app app1 --test-file test/a_test.exs --must-fail "limit is ten" -- app1/lib/a.ex
  # (an edit that anchors by its own new context but breaks no test)
  eq "$RC" 1 "N8: an edit that flips nothing is refused"
  eq "$(tree_state)" "$before" "N8: ... tree as it was"
  no_patch && ok "N8: ... no patch kept" || bad "N8: patch kept"

  # N9 ─ no edit / untracked
  mkfix; before="$(tree_state)"
  sab "$T/n9" new limit-eleven "${NEWARGS[@]:1}" -- app1/lib/a.ex
  eq "$RC" 1 "N9: a file with no edit against the index is refused"
  says "$T/n9" "git add your real fix" "N9: ... with the stage-first workflow"
  echo x > "$F/app1/lib/new.ex"
  sab "$T/n9b" new limit-eleven "${NEWARGS[@]:1}" -- app1/lib/new.ex
  eq "$RC" 1 "N9: an untracked file is refused"
  says "$T/n9b" "is not tracked" "N9: ... saying so"

  # N10 ─ the wrong test named: the suite fails, but not the named test
  mkfix; sabotage_limit
  sab "$T/n10" new limit-eleven --app app1 --test-file test/a_test.exs --must-fail "ok is true" -- app1/lib/a.ex
  eq "$RC" 1 "N10: naming a test that does not flip is refused"
  no_patch && ok "N10: ... no patch kept" || bad "N10: patch kept"

  # N11 ─ numbering
  mkfix; sabotage_limit
  sab "$T/n11a" new limit-eleven "${NEWARGS[@]:1}" --number 1 -- app1/lib/a.ex
  eq "$RC" 1 "N11: an explicit --number that is taken is refused"
  sab "$T/n11b" new limit-eleven "${NEWARGS[@]:1}" --number 40 -- app1/lib/a.ex
  eq "$RC" 0 "N11: an explicit free --number is used"
  [[ -f "$F/scripts/sabotages/40-limit-eleven.patch" ]] && ok "N11: ... as 40-limit-eleven.patch" || bad "N11: no 40-…"
  sab "$T/n11c" --range 40-40
  eq "$RC" 0 "N11: positive control — a number that one patch has is replayed"
  cp "$F/scripts/sabotages/40-limit-eleven.patch" "$F/scripts/sabotages/40-second.patch"
  sab "$T/n11d" --range 40-40
  eq "$RC" 1 "N11: a second patch with a number that is taken stops the run"
  says "$T/n11d" "40-second.patch — its number 40 is taken by 40-limit-eleven.patch" "N11: ... naming both"
  silent "$T/n11d" "==> [1/" "N11: ... before any patch was replayed"

  # N12 ─ unstaged work in progress next to the sabotage, which the named tests do not exercise: every check passes
  # (it cannot be told apart), so it lands in the patch and leaves the working tree — it must never be LOST
  mkfix
  sed -i.bak 's/  def max, do: 99/  def max, do: 100  # WIP, not staged/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  sabotage_limit; sum="$(sha_of "$F/app1/lib/a.ex")"
  sab "$T/n12" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 0 "N12: an edit with unstaged WIP beside the sabotage still becomes a patch (indistinguishable)"
  says "$T/n12" "|+  def max, do: 100  # WIP, not staged" "N12: ... and prints every line it captured (the WIP line included)"
  kept="$(git -C "$F" rev-parse --git-common-dir)"; kept="$(cd "$F" && cd "$kept" && pwd)/samen-sabotage-new/2-limit-eleven.patch/app1/lib/a.ex"
  eq "$(sha_of "$kept" 2>/dev/null)" "$sum" "N12: ... and the pre-command file (WIP included) is KEPT, byte-exact, where it says"
  says "$T/n12" "kept      : " "N12: ... naming where"

  # N13 ─ the double sweep itself cannot run (its archive of the base is not extracted): the refusal says THAT, with
  # the sweep's own reason, and not that the patch failed to anchor
  mkfix; sabotage_limit; before="$(tree_state)"
  FAKE_TAR_FAIL=1 sab "$T/n13" new "${NEWARGS[@]}" -- app1/lib/a.ex
  eq "$RC" 1 "N13: a double sweep that cannot run refuses the patch"
  says "$T/n13" "the double sweep could not run" "N13: ... saying the sweep did not run"
  says "$T/n13" "could not extract a pristine archive of origin/main" "N13: ... quoting the sweep's own reason"
  silent "$T/n13" "does not anchor" "N13: ... and not as a patch that failed to anchor"
  eq "$(tree_state)" "$before" "N13: ... tree as it was"
  no_patch && [[ ! -f "$F/scripts/sabotages/2-limit-eleven.patch" ]] && ok "N13: ... no patch kept" || bad "N13: a patch was kept"
}

run_new_tree() {
  echo "== new: the whole-tree contract =="
  # N14 ─ THE CONTRACT (header of scripts/sabotage_new.sh: "otherwise it is deleted and the working tree is left exactly as
  # it was, your sabotage edit included"): the unstaged edit is the user's, the tool moves it aside (checkout-index) to
  # test the patch and puts it back byte-exact on EVERY refusal path, and every refusal says what state the tree is in and
  # the one command that discards the edit if the user wants it gone. Each remaining refusal path, tree compared whole.
  n14() { # n14 <label> <expect-says> <args…> — a sabotaged a.ex, then `new`, then the whole tree must be as it was
    local label="$1" want="$2"; shift 2
    mkfix; sabotage_limit; before="$(tree_state)"; sum="$(sha_of "$F/app1/lib/a.ex")"
    sab "$T/n14$label" new "$@"
    eq "$RC" 1 "N14 $label: refused"
    says "$T/n14$label" "$want" "N14 $label: ... saying why"
    eq "$(tree_state)" "$before" "N14 $label: ... the tree (status, diff, index) is exactly as it was"
    eq "$(sha_of "$F/app1/lib/a.ex")" "$sum" "N14 $label: ... the sabotage edit is still there, byte-exact"
    says "$T/n14$label" "git checkout -- app1/lib/a.ex" "N14 $label: ... and the output names the one command that discards the edit"
    no_patch && ok "N14 $label: ... no patch kept" || bad "N14 $label: a patch was kept"
  }
  n14 app "no such app directory" limit-eleven --app nope --test-file test/a_test.exs --must-fail "limit is ten" -- app1/lib/a.ex
  n14 testfile "no such file in app1/" limit-eleven --app app1 --test-file test/missing_test.exs --must-fail "limit is ten" -- app1/lib/a.ex
  n14 number "is already taken" "${NEWARGS[@]}" --number 1 -- app1/lib/a.ex
  n14 base "does not exist here" "${NEWARGS[@]}" --base nonexistent-ref -- app1/lib/a.ex
  n14 wrongtest "NOT the test you named" limit-eleven --app app1 --test-file test/a_test.exs --must-fail "ok is true" -- app1/lib/a.ex
  # the refusal's tree report when the edit was never moved (cheap validation) is the same sentence
  mkfix; sabotage_limit; before="$(tree_state)"
  sab "$T/n14b" new limit-eleven --app app1 --test-file test/a_test.exs --must-fail 'limit is #{n}' -- app1/lib/a.ex
  says "$T/n14b" "git checkout -- app1/lib/a.ex" "N14 interpolation: the output names the one command that discards the edit"
  eq "$(tree_state)" "$before" "N14 interpolation: ... tree as it was"
  # a pre-existing patch file is never deleted by a refusal that mentions it
  mkfix; sabotage_limit; before="$(tree_state)"; psum="$(sha_of "$F/scripts/sabotages/1-existing.patch")"
  sab "$T/n14c" new existing --app app1 --test-file test/a_test.exs --must-fail "limit is ten" --number 1 -- app1/lib/a.ex
  eq "$RC" 1 "N14 existing: a taken number is refused"
  eq "$(sha_of "$F/scripts/sabotages/1-existing.patch")" "$psum" "N14 existing: ... and the patch that holds it is not deleted"
  # an interrupt in the middle of the replay (the edit is moved aside at that moment): SIGTERM puts it back, byte-exact
  mkfix; sabotage_limit; before="$(tree_state)"; sum="$(sha_of "$F/app1/lib/a.ex")"
  rm -f "$T/hold" "$T/hold.release"
  ( cd "$F" && PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" FAKE_MIX_HOLD="$T/hold" bash scripts/sabotage new sigcase --app app1 --test-file test/a_test.exs --must-fail "limit is ten" -- app1/lib/a.ex ) > "$T/n14sig" 2>&1 &
  sigpid=$!
  for _ in $(seq 1 300); do [[ -e "$T/hold" ]] && break; sleep 0.1; done
  if [[ -e "$T/hold" ]]; then
    ok "N14 interrupt: the run reached its first test run with the edit moved aside"
    [[ "$(sha_of "$F/app1/lib/a.ex")" != "$sum" ]] && ok "N14 interrupt: ... a.ex really is restored-from-index at that moment" || bad "N14 interrupt: a.ex still carried the edit mid-run (the test proves nothing)"
    pkill -TERM -f 'sabotage_new.sh sigcase' 2>/dev/null
    sleep 1
    : > "$T/hold.release"; wait "$sigpid" 2>/dev/null
    eq "$(sha_of "$F/app1/lib/a.ex")" "$sum" "N14 interrupt: ... SIGTERM puts the edit back, byte-exact"
    eq "$(tree_state)" "$before" "N14 interrupt: ... and the whole tree is as it was"
    no_patch && ok "N14 interrupt: ... no patch kept" || bad "N14 interrupt: a patch was kept"
  else
    : > "$T/hold.release"; wait "$sigpid" 2>/dev/null
    bad "N14 interrupt: the fake mix never announced itself — $(tail -3 "$T/n14sig")"
  fi
}

run_ledger() {
  echo "== ledger =="
  LEDGER_F="scripts/sabotages/BUILD_REFUSED.tsv"
  SUB='takes the identity argument :actor_id'
  # a committed corpus patch 3 whose mutation the fake compiler refuses (the marker REFUSED), and patch 4 whose
  # mutation builds and flips (ok? -> false would clash with patch 1, so it moves `max`)
  prepl() {
    mkfix
    sed -i.bak 's/  def name, do: "a"/  def name, do: "a"  # REFUSED/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
    { printf '# SABOTAGE: refused\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: ok is true\n'
      git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/3-refused.patch"
    git -C "$F" checkout -q -- app1/lib/a.ex
    git_ add -A; git_ commit -q -m "patch 3"
  }
  ledger() { printf '# header comment\n\n%s\t%s\t%s\n' "$1" "$2" "$3" > "$F/$LEDGER_F"; }

  # L1 ─ listed, refused, the required substring present: KILLED, a pass
  prepl; ledger 3-refused.patch "$SUB" "the probe rule refuses an identity argument"; before="$(tree_state)"
  sab "$T/l1" --range 3-3
  eq "$RC" 0 "L1: a listed patch whose build is refused with the required substring passes"
  says "$T/l1" "KILLED (build refused: $SUB)" "L1: ... reported as KILLED by the refusal, naming the substring"
  says "$T/l1" "restore: byte-exact" "L1: ... still restored byte-exact"
  says "$T/l1" "SABOTAGE HARNESS: ALL PASSED" "L1: ... a green run"
  says "$T/l1" "PROCESSED 1 of 1 SELECTED" "L1: ... counted as processed"
  eq "$(tree_state)" "$before" "L1: ... tree exactly as it was"

  # L2 ─ listed, refused, but the output lacks the substring: a wrong refusal
  prepl; ledger 3-refused.patch "a different refusal message" "x"
  sab "$T/l2" --range 3-3
  eq "$RC" 1 "L2: a listed patch refused WITHOUT the required substring fails"
  says "$T/l2" "WRONG REFUSAL" "L2: ... as a wrong refusal"
  silent "$T/l2" "KILLED" "L2: ... never KILLED"
  eq "$(git -C "$F" status --porcelain | grep -v BUILD_REFUSED)" "" "L2: ... tree restored"

  # patch 4: an ordinary sabotage that builds and flips "ok is true"
  mkbuilds() {
    sed -i.bak 's/def ok?, do: true/def ok?, do: false/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
    { printf '# SABOTAGE: builds\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: ok is true\n'
      git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/4-builds.patch"
    git -C "$F" checkout -q -- app1/lib/a.ex; git_ add -A; git_ commit -q -m "patch 4"
  }

  # L3 ─ listed, but the build SUCCEEDS (and the tests even flip): a stale entry
  prepl; mkbuilds
  ledger 4-builds.patch "$SUB" "x"
  sab "$T/l3" --range 4-4
  eq "$RC" 1 "L3: a listed patch whose build succeeds fails, whatever the tests do"
  says "$T/l3" "STALE BUILD_REFUSED.tsv entry" "L3: ... naming the entry as stale"
  says "$T/l3" "the rule no longer refuses this mutation" "L3: ... and why"
  silent "$T/l3" "flip confirmed" "L3: ... the flip is not accepted as the proof"

  # L4 ─ NOT listed, refused: fails exactly as today (positive control: the same patch passes once listed, L1)
  prepl; printf '# only comments\n' > "$F/$LEDGER_F"
  sab "$T/l4" --range 3-3
  eq "$RC" 1 "L4: an unlisted patch whose build is refused still fails (no global leniency)"
  says "$T/l4" "no test-failure headers found (compile error?)" "L4: ... with today's message"
  silent "$T/l4" "KILLED" "L4: ... never KILLED"
  rm -f "$F/$LEDGER_F"
  sab "$T/l4b" --range 3-3
  eq "$RC" 1 "L4: ... and with no ledger file at all"

  # L5 ─ a bad entry fails at the start, before any patch is applied
  prepl; ledger 99-nope.patch "$SUB" "x"
  sab "$T/l5a" --range 3-3
  eq "$RC" 1 "L5: an entry naming a patch file that does not exist fails"
  says "$T/l5a" "names a patch that does not exist: '99-nope.patch'" "L5: ... naming it"
  silent "$T/l5a" "==> [1/1] sabotage" "L5: ... before any patch was replayed"
  ledger 3-refused.patch "" "x"
  sab "$T/l5b" --range 3-3
  eq "$RC" 1 "L5: an entry with an empty substring fails"
  says "$T/l5b" "empty required substring" "L5: ... saying so"
  ledger 3-refused.patch "   " "x"
  sab "$T/l5c" --range 3-3
  eq "$RC" 1 "L5: ... a blank substring too"
  printf '3-refused.patch\t%s\tr\n3-refused.patch\t%s\tr\n' "$SUB" "$SUB" > "$F/$LEDGER_F"
  sab "$T/l5d" --range 3-3
  eq "$RC" 1 "L5: a patch listed twice fails"
  ledger 3-refused.patch "$SUB" ""
  sab "$T/l5e" --range 3-3
  eq "$RC" 1 "L5: an entry with an empty reason fails"
  ledger 3-refused.patch "$SUB" "r"
  sab "$T/l5f" --range 3-3
  eq "$RC" 0 "L5: positive control — the same entry, valid, passes"

  # L6 ─ a ledgered patch next to an ordinary one: both replayed, the ordinary one still has to flip
  prepl; mkbuilds; ledger 3-refused.patch "$SUB" "r"
  sab "$T/l6" --range 3-4
  eq "$RC" 0 "L6: a ledgered patch and an ordinary patch in one run both pass"
  says "$T/l6" "flip confirmed: ok is true" "L6: ... the ordinary patch still flips its named test"
  says "$T/l6" "PROCESSED 2 of 2 SELECTED" "L6: ... both counted"
  ( cd "$F" && FAKE_MIX_NOFLIP=1 PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/sabotage --range 3-4 ) > "$T/l6b" 2>&1; RC=$?
  eq "$RC" 1 "L6: ... and an ordinary patch that stops flipping still fails the run beside it"

  # L7 ─ no argument: the usage, never the whole corpus
  sab "$T/l7"
  eq "$RC" 2 "L7: scripts/sabotage without an argument is refused"
  says "$T/l7" "the whole corpus is scripts/ci full" "L7: ... it says how to run everything"
  eq "$(grep -c PROCESSED "$T/l7")" 0 "L7: ... and it replays nothing"
}

# A patch that does not do what it claims fails the run and does not hide the patches after it: the tree is as it was, so the run
# goes on and names every one of them at its end. A tree that is NOT as it was ends the run at once.
run_go_on() {
  echo "== a failed patch does not end the run =="
  patchfile() { # patchfile <file> <must fail> <sed expression>
    sed -i.bak "$3" "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
    { printf '# SABOTAGE: x\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: %s\n' "$2"
      git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/$1"
    git -C "$F" checkout -q -- app1/lib/a.ex
  }
  # 1 flips; 2 changes nothing a test sees; 3 flips another test than the one it names; 4 does not build; 5 flips
  mkfix
  patchfile 1-existing.patch "ok is true" 's/def ok?, do: true/def ok?, do: false/'
  patchfile 2-nothing.patch "ok is true" 's/# filler one/# filler 1/'
  patchfile 3-other.patch "ok is true" 's/def limit, do: 10/def limit, do: 11/'
  patchfile 4-broken.patch "ok is true" 's/# filler two/# BROKEN/'
  patchfile 5-limit.patch "limit is ten" 's/def limit, do: 10/def limit, do: 11/'
  git_ add -A; git_ commit -q -m "patches 1 to 5"; before="$(tree_state)"
  sab "$T/g1" --range 1-5
  eq "$RC" 1 "G1: a run with failed patches fails"
  says "$T/g1" "PROCESSED 5 of 5 SELECTED" "G1: ... after it replayed every patch"
  says "$T/g1" "[5/5] sabotage 5-limit.patch" "G1: ... the one after the failed ones too"
  eq "$(grep -c 'flip confirmed' "$T/g1")" 2 "G1: ... and the two good ones flipped"
  says "$T/g1" "SABOTAGE HARNESS: FAILED PATCHES (3 of 5): 2-nothing.patch 3-other.patch 4-broken.patch" "G1: ... naming all three failed patches in one line"
  says "$T/g1" "SABOTAGE HARNESS: FAILED — 2-nothing.patch: suite PASSED under sabotage" "G1: ... one that flipped nothing"
  says "$T/g1" "SABOTAGE HARNESS: FAILED — 3-other.patch: named test did not flip: ok is true" "G1: ... one that flipped another test"
  says "$T/g1" "SABOTAGE HARNESS: FAILED — 4-broken.patch: suite failed but no test-failure headers found" "G1: ... one that did not build"
  silent "$T/g1" "SABOTAGE HARNESS: ALL PASSED" "G1: ... and claims no pass"
  silent "$T/g1" "NOT EXERCISED" "G1: ... nor that a patch never ran"
  eq "$(tree_state)" "$before" "G1: ... and the tree is as it was"

  sab "$T/g2" --range 1-1
  eq "$RC" 0 "G2: positive control — a run without a failed patch passes"
  says "$T/g2" "SABOTAGE HARNESS: ALL PASSED" "G2: ... and says so"
  silent "$T/g2" "FAILED PATCHES" "G2: ... and lists no failed patch"

  # the tests of patch 3 leave a change in the file it touches: the revert works, and the bytes are not the old ones
  ( cd "$F" && FAKE_MIX_RESIDUE=11 PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/sabotage --range 2-5 ) > "$T/g3" 2>&1; RC=$?
  eq "$RC" 1 "G3: a tree that is not restored fails the run"
  says "$T/g3" "3-other.patch: SHA mismatch after revert" "G3: ... saying so"
  silent "$T/g3" "sabotage 4-broken.patch" "G3: ... at once: no patch runs on a tree that is not as it was"
  says "$T/g3" "PROCESSED 1 of 4 SELECTED" "G3: ... and the patch is not counted as processed"
  says "$T/g3" "FAILED PATCHES (1 of 4): 2-nothing.patch" "G3: ... the patch that failed before it is still named"
  says "$T/g3" "    - 4-broken.patch" "G3: ... and so are those that never ran"
  says "$T/g3" "certifies ONLY the 0 patch(es) that passed" "G3: ... a failed patch is not counted as passed"
}

run_reanchor() {
  echo "== reanchor =="
  # a fixture whose corpus holds patch 2 = the limit sabotage, committed and applying
  prep() {
    mkfix; sabotage_limit
    { printf '# SABOTAGE: limit\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: limit is ten\n'
      git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/2-limit-eleven.patch"
    git -C "$F" checkout -q -- app1/lib/a.ex
    git_ add -A; git_ commit -q -m "patch 2"
    P="$F/scripts/sabotages/2-limit-eleven.patch"; ORIG="$(sha_of "$P")"
  }
  drift() { sed -i.bak 's/  # doc$/  # documented/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; git_ commit -q -am "drift"; }

  # R0 ─ already applies
  prep
  sab "$T/r0" reanchor 2
  eq "$RC" 0 "R0: a patch that applies needs no re-anchor"
  says "$T/r0" "already applies" "R0: ... and says so"
  eq "$(sha_of "$P")" "$ORIG" "R0: ... untouched"

  # R1 ─ re-anchored: the context drifted, the lines it edits did not
  prep; drift
  ( cd "$F" && git apply --check scripts/sabotages/2-limit-eleven.patch 2>/dev/null ) && bad "R1: setup — the patch still applies" || ok "R1: setup — the patch no longer applies"
  hdr_before="$(sed -n '1,/^diff --git/p' "$P" | sed '$d' | shasum -a 256)"
  before="$(tree_state)"
  sab "$T/r1" reanchor 2
  eq "$RC" 0 "R1: a drifted patch is re-anchored"
  says "$T/r1" "REANCHOR 2-limit-eleven.patch: OK" "R1: ... reported"
  says "$T/r1" "flip confirmed: limit is ten" "R1: ... after the named test was seen to flip"
  eq "$(sed -n '1,/^diff --git/p' "$P" | sed '$d' | shasum -a 256)" "$hdr_before" "R1: ... header byte-identical"
  ( cd "$F" && git apply --check scripts/sabotages/2-limit-eleven.patch ) && ok "R1: ... and the rewritten patch applies" || bad "R1: rewritten patch does not apply"
  [[ "$(sha_of "$P")" != "$ORIG" ]] && ok "R1: ... and differs from the old one" || bad "R1: patch unchanged"
  grep -q 'documented' "$P" && ok "R1: ... carrying the NEW context" || bad "R1: new context missing"
  eq "$(git -C "$F" status --porcelain)" " M scripts/sabotages/2-limit-eleven.patch" "R1: ... only the patch changed; the tree is byte-exact after the replay"
  sab "$T/r1b" --range 2-2
  eq "$RC" 0 "R1: ... and scripts/sabotage.sh --range 2-2 replays it"

  # R2 ─ a conflict
  prep; sed -i.bak 's/def limit, do: 10/def limit, do: 12/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; git_ commit -q -am "limit moved"
  before="$(tree_state)"
  sab "$T/r2" reanchor 2
  eq "$RC" 1 "R2: a 3-way conflict is refused"
  says "$T/r2" "3-way merge CONFLICT" "R2: ... saying why"
  eq "$(sha_of "$P")" "$ORIG" "R2: ... original byte-identical"
  says "$T/r2" "original patch is untouched" "R2: ... and says so"
  eq "$(tree_state)" "$before" "R2: ... tree untouched"

  # R3 (C8) ─ re-anchored, but the named test no longer fails under it
  prep; drift; before="$(tree_state)"
  ( cd "$F" && FAKE_MIX_NOFLIP=1 PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/sabotage reanchor 2 ) > "$T/r3" 2>&1; RC=$?
  eq "$RC" 1 "R3 (C8): a re-anchor whose named tests no longer fail is REFUSED"
  says "$T/r3" "the named tests no longer fail" "R3 (C8): ... with that reason"
  eq "$(sha_of "$P")" "$ORIG" "R3 (C8): ... the original patch is byte-identical (nothing was rewritten)"
  eq "$(tree_state)" "$before" "R3 (C8): ... tree untouched"
  silent "$T/r3" "REANCHOR 2-limit-eleven.patch: OK" "R3 (C8): ... never an OK"

  # R4 ─ the named test is gone
  prep; drift; sed -i.bak '/limit is ten/d' "$F/app1/test/a_test.exs"; rm -f "$F/app1/test/a_test.exs.bak"; git_ commit -q -am "test removed"
  sab "$T/r4" reanchor 2
  eq "$RC" 1 "R4: a named test that no longer exists is refused"
  says "$T/r4" "the named test no longer exists" "R4: ... saying so"
  eq "$(sha_of "$P")" "$ORIG" "R4: ... original byte-identical"

  # R5 ─ a red baseline cannot prove "passes without it"
  prep; drift
  ( cd "$F" && FAKE_MIX_RED=1 PATH="$BIN:$PATH" SAMEN_COUNTS_CACHE="$T/cc" bash scripts/sabotage reanchor 2 ) > "$T/r5" 2>&1; RC=$?
  eq "$RC" 1 "R5: a red baseline is refused"
  says "$T/r5" "baseline is RED" "R5: ... saying so"
  eq "$(sha_of "$P")" "$ORIG" "R5: ... original byte-identical"

  # R6 ─ unknown / ambiguous numbers
  prep
  sab "$T/r6a" reanchor 99
  eq "$RC" 1 "R6: an unknown number is refused"
  cp "$P" "$F/scripts/sabotages/2-twin.patch"
  sab "$T/r6b" reanchor 2
  eq "$RC" 1 "R6: a number shared by two patches is refused as ambiguous"
  says "$T/r6b" "ambiguous" "R6: ... saying so"

  # R7 (C8) ─ a patch OUTSIDE the corpus: the proof replays the corpus patch with the same number, so a drifted
  # outside patch whose own edit flips nothing would be "proven" by corpus patch 2's flip and rewritten
  prep; mkdir -p "$T/out"
  sed -i.bak 's/def name, do: "a"/def name, do: "z"/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"
  { printf '# SABOTAGE: other\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: limit is ten\n'
    git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$T/out/2-other.patch"
  git -C "$F" checkout -q -- app1/lib/a.ex
  sed -i.bak 's/  # filler three$/  # filler 3/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; git_ commit -q -am drift
  sab "$T/r7a" reanchor 2; git_ commit -q -am "corpus patch 2 re-anchored"
  outside="$(sha_of "$T/out/2-other.patch")"
  sab "$T/r7" reanchor "$T/out/2-other.patch"
  eq "$RC" 1 "R7 (C8): a patch outside scripts/sabotages/ is refused (its proof would replay corpus patch 2)"
  says "$T/r7" "is not a numbered patch in scripts/sabotages/" "R7 (C8): ... saying why"
  eq "$(sha_of "$T/out/2-other.patch")" "$outside" "R7 (C8): ... and it is not rewritten"
}

run_reauthor() {
  echo "== reauthor =="
  prep() {  # the same corpus as run_reanchor: patch 2 = the limit sabotage, committed and applying
    mkfix; sabotage_limit
    { printf '# SABOTAGE: limit\n#\n# Flips the named test(s).\n# APP: app1\n# TEST_FILES: test/a_test.exs\n# MUST_FAIL: limit is ten\n'
      git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$F/scripts/sabotages/2-limit-eleven.patch"
    git -C "$F" checkout -q -- app1/lib/a.ex
    git_ add -A; git_ commit -q -m "patch 2"
    P="$F/scripts/sabotages/2-limit-eleven.patch"
  }
  drift() { sed -i.bak 's/  # doc$/  # documented/' "$F/app1/lib/a.ex"; rm -f "$F/app1/lib/a.ex.bak"; git_ commit -q -am "drift"; }
  # re-author by hand onto the drifted code: the same header, the mutation regenerated from a real edit
  rewrite() {
    sabotage_limit
    { sed -n '1,/^diff --git/p' "$P" | sed '$d'; git -C "$F" diff --no-color -- app1/lib/a.ex; } > "$T/ra.new"
    git -C "$F" checkout -q -- app1/lib/a.ex; cp "$T/ra.new" "$P"
  }

  # A1 ─ valid re-author: header identical, applies, flips, restores
  prep; drift; rewrite
  ( cd "$F" && git apply --check scripts/sabotages/2-limit-eleven.patch ) && ok "A1: setup — the re-authored patch applies" || bad "A1: setup — it does not apply"
  before="$(tree_state)"; psum="$(sha_of "$P")"
  sab "$T/a1" reauthor 2
  eq "$RC" 0 "A1: a valid re-authored patch passes"
  says "$T/a1" "REAUTHOR 2-limit-eleven.patch: PASS" "A1: ... on one PASS line"
  says "$T/a1" "flip confirmed: limit is ten" "A1: ... after the named test was seen to flip"
  says "$T/a1" "header byte-identical" "A1: ... with the header held to the committed one"
  eq "$(sha_of "$P")" "$psum" "A1: ... the command never edits the patch"
  eq "$(tree_state)" "$before" "A1: ... and the tree is byte-exact after the replay"

  # A2 ─ one byte of the header differs
  prep; drift; rewrite; sed -i.bak 's/^# MUST_FAIL: limit is ten$/# MUST_FAIL: limit is ten /' "$P"; rm -f "$P.bak"
  psum="$(sha_of "$P")"; before="$(tree_state)"
  sab "$T/a2" reauthor 2
  eq "$RC" 1 "A2: a header changed by one byte is refused"
  says "$T/a2" "REAUTHOR 2-limit-eleven.patch: FAIL" "A2: ... on one FAIL line"
  says "$T/a2" "the header differs from the one at HEAD" "A2: ... naming the header"
  eq "$(sha_of "$P")" "$psum" "A2: ... the patch is untouched"
  eq "$(tree_state)" "$before" "A2: ... and so is the tree"
  prep; drift; rewrite; sed -i.bak 's/^# Flips the named test(s)\.$/# Flips the named test./' "$P"; rm -f "$P.bak"
  sab "$T/a2b" reauthor 2
  eq "$RC" 1 "A2: ... the prose of the header counts too, not only APP/TEST_FILES/MUST_FAIL"

  # A3 ─ the mutation no longer flips the named test
  prep; drift; rewrite; sed -i.bak 's/def limit, do: 11/def limit, do: 12/' "$P"; rm -f "$P.bak"
  psum="$(sha_of "$P")"; before="$(tree_state)"
  sab "$T/a3" reauthor 2
  eq "$RC" 1 "A3: a mutation that no longer flips its named test is refused"
  says "$T/a3" "the named tests no longer fail" "A3: ... saying so"
  silent "$T/a3" "REAUTHOR 2-limit-eleven.patch: PASS" "A3: ... never a PASS"
  eq "$(sha_of "$P")" "$psum" "A3: ... the patch is untouched"
  eq "$(tree_state)" "$before" "A3: ... and the tree is as it was"

  # A4 ─ a patch that does not apply (nobody re-authored it)
  prep; drift
  sab "$T/a4" reauthor 2
  eq "$RC" 1 "A4: a patch that does not apply is refused"
  says "$T/a4" "does not apply to the working tree" "A4: ... saying so"

  # A5 ─ new on this branch: nothing to compare, and it says so; the flip is still required
  prep; cp "$P" "$F/scripts/sabotages/3-limit-twin.patch"
  sab "$T/a5" reauthor 3
  eq "$RC" 0 "A5: a patch new on this branch passes on its flip alone"
  says "$T/a5" "new on this branch: no committed header to compare" "A5: ... and says it compared nothing"
  sed -i.bak 's/def limit, do: 11/def limit, do: 12/' "$F/scripts/sabotages/3-limit-twin.patch"; rm -f "$F/scripts/sabotages/3-limit-twin.patch.bak"
  sab "$T/a5b" reauthor 3
  eq "$RC" 1 "A5: ... and a new patch that does not flip is refused all the same"

  # A6 ─ usage
  sab "$T/a6" reauthor
  eq "$RC" 2 "A6: no patch named is a usage error"
}

case "$WHICH" in
  new) run_new ;;
  new-counts) run_new_counts ;;
  new-refusals) run_new_refusals ;;
  new-refusals-b) run_new_refusals_b ;;
  new-tree) run_new_tree ;;
  reanchor) run_reanchor ;;
  reauthor) run_reauthor ;;
  ledger) run_ledger ;;
  go-on) run_go_on ;;
  all) run_new; run_reanchor; run_reauthor; run_ledger; run_go_on ;;
  *) echo "usage: sabotage_tooling_test.sh [new|new-counts|new-refusals|new-refusals-b|new-tree|reanchor|reauthor|ledger|go-on]" >&2; exit 2 ;;
esac

echo ""
echo "SABOTAGE TOOLING SELF-TEST ($WHICH): $pass_count passed, $fail_count failed"
[[ $fail_count -eq 0 ]] || { echo "SABOTAGE TOOLING SELF-TEST: FAILED"; exit 1; }
echo "SABOTAGE TOOLING SELF-TEST: ALL PASSED"
