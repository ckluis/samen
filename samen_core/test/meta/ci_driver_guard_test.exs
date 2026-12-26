defmodule Samen.Meta.CiDriverGuard do
  @moduledoc """
  ADR-053 — the CI driver's red paths, as NAMED ExUnit tests so the sabotage harness can flip them.

  The driver (`scripts/ci` → `scripts/ci_driver.py`) and the `./ci.sh` / `./ci-fast.sh` wrappers
  are root-level scripts, but `scripts/sabotage.sh` proves a guard by running `mix test` in an APP
  and requiring NAMED tests to fail. This module is that app-level owner: each test runs one case
  of `scripts/ci_test.sh` — the REAL driver against a throwaway git repo and a FAKE manifest (no
  mix, no DB, seconds) — and asserts it passed. The sabotages `scripts/sabotages/496-…` onward
  each break one contract in the driver or a wrapper and name the test below that must go red.

  The cases themselves (and every positive control) live in `scripts/ci_test.sh`; this file only
  gives them names the harness can match. `scripts/ci`'s `ci_selftest` step runs the same script
  directly at the root. One module per case, so ExUnit runs the cases concurrently (tests inside a
  single module run one after another).
  """
  import ExUnit.Assertions

  @repo_root Path.expand("../../..", __DIR__)
  @script Path.join(@repo_root, "scripts/ci_test.sh")

  # The nested driver must not inherit an outer run's state dir / manifest / repo override.
  @scrub ~w(SAMEN_CI_HOME SAMEN_CI_MANIFEST SAMEN_CI_REPO SAMEN_CI_DRIVER SAMEN_CI_TOOLCHAIN SAMEN_SABOTAGE_ROOT
         SAMEN_CI_TEST_HOLD_LAUNCH SAMEN_CI_TEST_HOLD_KIND SAMEN_CI_TEST_HOLD_LIMIT_S)
         |> Enum.map(&{&1, nil})

  # The case's output goes to a log file, not a pipe held by this process: when ExUnit kills the test at its timeout (the
  # case hung, or the machine is too busy) the `on_exit` below still prints what the case had said so far and stops it. A
  # timeout used to leave no output at all, so nobody could say which command was slow.
  def run_case!(name) do
    log = Path.join(System.tmp_dir!(), "samen_ci_case_#{name}_#{System.unique_integer([:positive])}.log")
    pidfile = log <> ".pid"
    ExUnit.Callbacks.on_exit(fn -> report_unfinished(name, log, pidfile) end)

    {_, rc} =
      System.cmd(
        "bash",
        ["-c", ~s(echo $$ > "$3"; exec bash "$0" "$1" > "$2" 2>&1), @script, name, log, pidfile],
        env: @scrub
      )

    out = File.read!(log)
    File.rm(log)
    File.rm(pidfile)

    assert rc == 0 and out =~ "CASE #{name}: PASS",
           "scripts/ci_test.sh #{name} failed (exit #{rc}):\n#{out}"
  end

  # Reached with the log still there only when the test did not get to read it: it was killed (timeout) while the case ran.
  defp report_unfinished(name, log, pidfile) do
    if File.exists?(log) do
      with {:ok, pid} <- File.read(pidfile), do: System.cmd("kill", [String.trim(pid)], stderr_to_stdout: true)
      IO.puts("scripts/ci_test.sh #{name} did not finish; its output so far:\n" <> File.read!(log))
      File.rm(log)
      File.rm(pidfile)
    end
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C1Budget do
  use ExUnit.Case, async: true

  test "C1 budget/resume never reports PASS over a deferred, interrupted or unrun step" do
    Samen.Meta.CiDriverGuard.run_case!("C1")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C1BudgetOrphan do
  use ExUnit.Case, async: true

  test "C1 budget/resume never reports PASS over a deferred, interrupted or unrun step (the orphaned step of a SIGKILLed driver and a concurrent driver)" do
    Samen.Meta.CiDriverGuard.run_case!("C1ORPH")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C1BudgetInterrupts do
  use ExUnit.Case, async: true

  test "C1 budget/resume never reports PASS over a deferred, interrupted or unrun step (the interrupted and the SIGTERM-swallowing step)" do
    Samen.Meta.CiDriverGuard.run_case!("C1INT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C2Cache do
  use ExUnit.Case, async: true

  test "C2 the cache invalidates on any input change, an untracked file, a definition change" do
    Samen.Meta.CiDriverGuard.run_case!("C2")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C2CacheMovingInputs do
  use ExUnit.Case, async: true

  test "C2 the cache invalidates on any input change, an untracked file, a definition change (inputs that move mid-run and the base-keyed step)" do
    Samen.Meta.CiDriverGuard.run_case!("C2MISC")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C2CacheDefinitionKey do
  use ExUnit.Case, async: true

  test "C2 the cache invalidates on any input change, an untracked file, a definition change (the step definition, toolchain and environment)" do
    Samen.Meta.CiDriverGuard.run_case!("C2DEF")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C3NoFailCache do
  use ExUnit.Case, async: true

  test "C3 a failing step is never cached" do
    Samen.Meta.CiDriverGuard.run_case!("C3")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C4QuickNotPrReady do
  use ExUnit.Case, async: true

  test "C4 quick never prints a PR-ready verdict" do
    Samen.Meta.CiDriverGuard.run_case!("C4")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C5Flaky do
  use ExUnit.Case, async: true

  test "C5 a flaky test still fails the run" do
    Samen.Meta.CiDriverGuard.run_case!("C5")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C6Wrapper do
  use ExUnit.Case, async: true

  test "C6 a wrapper never prints ALL PASSED after a failed step, concurrent ones included" do
    Samen.Meta.CiDriverGuard.run_case!("C6")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C9Selection do
  use ExUnit.Case, async: true

  test "C9 quick selection follows the dependency graph and sees untracked files" do
    Samen.Meta.CiDriverGuard.run_case!("C9")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.Locks do
  use ExUnit.Case, async: true

  test "steps sharing a lock never overlap and a serial step runs alone" do
    Samen.Meta.CiDriverGuard.run_case!("LOCKS")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.Equiv do
  use ExUnit.Case, async: true

  test "the wrappers keep the pre-ADR-053 step list and markers" do
    Samen.Meta.CiDriverGuard.run_case!("EQUIV")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.A1ActionsPlan do
  use ExUnit.Case, async: true

  test "A1 the Actions plan is a partition: a step in no job, in two, or excluded without a reason fails" do
    Samen.Meta.CiDriverGuard.run_case!("A1")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.A2ActionsCoverage do
  use ExUnit.Case, async: true

  test "A2 the Actions aggregate fails unless every planned step ran once, PASS, on the PR base" do
    Samen.Meta.CiDriverGuard.run_case!("A2")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.A3ActionsSlices do
  use ExUnit.Case, async: true

  test "A3 sliced corpus: the sum of what the slices processed must equal the selected total" do
    Samen.Meta.CiDriverGuard.run_case!("A3")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.WaeLibWarnings do
  use ExUnit.Case, async: true

  test "WAE every product project's lib is compiled with --warnings-as-errors by a pr step" do
    Samen.Meta.CiDriverGuard.run_case!("WAE")
  end
end

# ── ADR-053 P3 — sabotage/mutation ergonomics ─────────────────────────────────────────────────────

defmodule Samen.Meta.CiDriverGuardTest.EstShardSlot do
  use ExUnit.Case, async: true

  test "EST a shard's estimate is expected * the learned per-item rate, never a stale slot wall-clock" do
    Samen.Meta.CiDriverGuard.run_case!("EST")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C7LaneAccounting do
  use ExUnit.Case, async: true

  test "C7 the N-lane corpus fails unless the patches processed across its lanes equal the selected count" do
    Samen.Meta.CiDriverGuard.run_case!("C7")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C7LaneAccountingLaneDatabases do
  use ExUnit.Case, async: true

  test "C7 the N-lane corpus fails unless the patches processed across its lanes equal the selected count (every test database name appends the lane suffix)" do
    Samen.Meta.CiDriverGuard.run_case!("C7DB")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C7LaneAccountingLaneTrees do
  use ExUnit.Case, async: true

  test "C7 the N-lane corpus fails unless the patches processed across its lanes equal the selected count (the lane trees, deps and checkouts)" do
    Samen.Meta.CiDriverGuard.run_case!("C7B")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C8Reanchor do
  use ExUnit.Case, async: true

  test "C8 reanchor refuses, and leaves the original, when the named tests no longer fail under it" do
    Samen.Meta.CiDriverGuard.run_case!("C8")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.C10Counts do
  use ExUnit.Case, async: true

  test "C10 CLAUDE.md's counts are derived and drift fails the check" do
    Samen.Meta.CiDriverGuard.run_case!("C10")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SabotageNew do
  use ExUnit.Case, async: true

  test "SABNEW sabotage new refuses an unprovable patch and leaves the tree exactly as it was" do
    Samen.Meta.CiDriverGuard.run_case!("SABNEW")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SabotageNewWholeTree do
  use ExUnit.Case, async: true

  test "SABNEW sabotage new refuses an unprovable patch and leaves the tree exactly as it was (the whole-tree contract and an interrupt)" do
    Samen.Meta.CiDriverGuard.run_case!("SABNEWTREE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SabotageNewRefusalsKeepEdit do
  use ExUnit.Case, async: true

  test "SABNEW sabotage new refuses an unprovable patch and leaves the tree exactly as it was (refusals N8-N13)" do
    Samen.Meta.CiDriverGuard.run_case!("SABNEWKEPT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SabotageNewRefusalsKeepTree do
  use ExUnit.Case, async: true

  test "SABNEW sabotage new refuses an unprovable patch and leaves the tree exactly as it was (refusals N2-N7)" do
    Samen.Meta.CiDriverGuard.run_case!("SABNEWREFUSE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.BuildRefusedLedger do
  use ExUnit.Case, async: true

  test "LEDGER a mutation refused at build time is killed only when it is listed with the refusal's required message" do
    Samen.Meta.CiDriverGuard.run_case!("LEDGER")
  end
end

# ── ADR-053 P4 — docs match the tooling ───────────────────────────────────────────────────────────

defmodule Samen.Meta.CiDriverGuardTest.DocDrift do
  use ExUnit.Case, async: true

  test "DOCS the CI docs cannot name a subcommand, flag, step id or path the tooling does not have" do
    Samen.Meta.CiDriverGuard.run_case!("DOCS")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.LocalPaths do
  use ExUnit.Case, async: true

  test "LOCALPATHS no tracked file names a path on someone's machine" do
    Samen.Meta.CiDriverGuard.run_case!("LOCALPATHS")
  end
end

# ── ADR-053 P5 — follow-ups ───────────────────────────────────────────────────────────────────────

defmodule Samen.Meta.CiDriverGuardTest.GenProbeIsolation do
  use ExUnit.Case, async: true

  test "GENPROBE the gen probes leave the framework's registry alone and sweep only their own scratch dirs" do
    Samen.Meta.CiDriverGuard.run_case!("GENPROBE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenHexIsolation do
  use ExUnit.Case, async: true

  test "GENHEX each gen probe gets its own HEX_HOME so concurrent mix deps.get cannot race on cache.ets" do
    Samen.Meta.CiDriverGuard.run_case!("GENHEX")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenHexCleanupNeverMasksRegistry do
  use ExUnit.Case, async: true

  test "GENHEXRO a failed HEX_HOME cleanup under set -e can never skip the abbrev-registry verify and repair" do
    Samen.Meta.CiDriverGuard.run_case!("GENHEXRO")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.NarrowedInputs do
  use ExUnit.Case, async: true

  test "NARROW a step's *_test.exs exclusion drops only test modules, never anything Mix compiles" do
    Samen.Meta.CiDriverGuard.run_case!("NARROW")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.RechunkKeepsFinished do
  use ExUnit.Case, async: true

  test "RECHUNK a resume never discards a finished chunk when the learned per-item rate rises" do
    Samen.Meta.CiDriverGuard.run_case!("RECHUNK")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.RechunkKeepsFinishedEmptyClass do
  use ExUnit.Case, async: true

  test "RECHUNK a resume never discards a finished chunk when the learned per-item rate rises (a class never splits into empty sub-classes)" do
    Samen.Meta.CiDriverGuard.run_case!("RECHUNKEMPTY")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.RechunkKeepsFinishedModulo do
  use ExUnit.Case, async: true

  test "RECHUNK a resume never discards a finished chunk when the learned per-item rate rises (modulo classes)" do
    Samen.Meta.CiDriverGuard.run_case!("RECHUNKMOD")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.CostWeightedChunks do
  use ExUnit.Case, async: true

  test "COSTW chunks are weighted by what each item last cost, not by the slowest item's rate" do
    Samen.Meta.CiDriverGuard.run_case!("COSTW")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.ActionsTimeouts do
  use ExUnit.Case, async: true

  # it builds the nightly plan, which lists every mutant of the watch-list
  @moduletag timeout: 300_000

  test "TIMEOUT every Actions job has a timeout from observed runs, never a flat 350" do
    Samen.Meta.CiDriverGuard.run_case!("TIMEOUT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SelectionTimeouts do
  use ExUnit.Case, async: true

  test "SELTMO a --changed job's timeout scales with its selection, floored at history and capped at 360" do
    Samen.Meta.CiDriverGuard.run_case!("SELTMO")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.MutationRates do
  use ExUnit.Case, async: true

  @moduletag timeout: 180_000

  test "MUTRATE a mutation job is sized from per-target measured rates and sliced past the per-job ceiling" do
    Samen.Meta.CiDriverGuard.run_case!("MUTRATE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.WatchlistCost do
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000

  test "WLCOST the nightly watch-list slices are balanced by measured cost, not mutant count" do
    Samen.Meta.CiDriverGuard.run_case!("WLCOST")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.MutationOverhead do
  use ExUnit.Case, async: true

  test "MUTOVH a sharded step's fixed invocation cost is paid once per chunk, not charged to every item" do
    Samen.Meta.CiDriverGuard.run_case!("MUTOVH")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCache do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPS")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCacheRaces do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry (locks, a moved lock and the wiring)" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPSRACE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCacheCorruptMore do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry (corrupt entries (no COMPLETE, manifest, foreign))" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPSCORRUPT2")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCacheCorrupt do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry (corrupt entries (flip, delete, extra))" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPSCORRUPT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCacheStoreSeed do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry (store and seed)" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPSSTORE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GenDepsCacheKeyInputs do
  use ExUnit.Case, async: true

  test "GENDEPS the gen probes' compiled-dependency cache is keyed, hex-only, and fails closed on a corrupt entry (the key inputs)" do
    Samen.Meta.CiDriverGuard.run_case!("GENDEPSKEY")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SelfTestEscape do
  use ExUnit.Case, async: true

  test "ESCAPE the self-test fails closed on an unusable temp root and can never write to the repo it tests" do
    Samen.Meta.CiDriverGuard.run_case!("ESCAPE")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.MutationLintScan do
  use ExUnit.Case, async: true

  test "MUTLINT the mutation lint's MUTATION_OWNS scan survives odd file names, ignores scratch and fails closed" do
    Samen.Meta.CiDriverGuard.run_case!("MUTLINT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.MutationLintApps do
  use ExUnit.Case, async: true

  test "MUTAPPS the mutation lint refuses a watch-list row whose app a mutation job on Actions does not fetch" do
    Samen.Meta.CiDriverGuard.run_case!("MUTAPPS")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.MutationRunLock do
  use ExUnit.Case, async: true

  test "MUTLOCK mutate.sh refuses a second run in the same checkout and takes nothing from another checkout or a read-only list" do
    Samen.Meta.CiDriverGuard.run_case!("MUTLOCK")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.LaunchRecord do
  use ExUnit.Case, async: true

  test "LAUNCHREC a step is released only once the driver has recorded it, so a killed driver leaves no unrecorded orphan" do
    Samen.Meta.CiDriverGuard.run_case!("LAUNCHREC")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.LaunchSeam do
  use ExUnit.Case, async: true

  test "LAUNCHSEAM the launch-hold test seam is bounded, interruptible and never reaches a step" do
    Samen.Meta.CiDriverGuard.run_case!("LAUNCHSEAM")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.RerunRecord do
  use ExUnit.Case, async: true

  test "RERUNREC the flaky rerun is released only once the driver has recorded it, so a killed driver leaves no unrecorded rerun" do
    Samen.Meta.CiDriverGuard.run_case!("RERUNREC")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GroupKill do
  use ExUnit.Case, async: true

  test "GROUPKILL an interrupted driver stops the whole process group, not just its leader" do
    Samen.Meta.CiDriverGuard.run_case!("GROUPKILL")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.GroupKillRerun do
  use ExUnit.Case, async: true

  test "GROUPKILL an interrupted driver stops the whole process group, not just its leader (the flaky rerun)" do
    Samen.Meta.CiDriverGuard.run_case!("GROUPKILLRERUN")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.KillWait do
  use ExUnit.Case, async: true

  test "KILLWAIT after SIGKILL the driver waits until the whole group is gone, and says so loudly when it is not" do
    Samen.Meta.CiDriverGuard.run_case!("KILLWAIT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.KillWaitLoud do
  use ExUnit.Case, async: true

  test "KILLWAIT after SIGKILL the driver waits until the whole group is gone, and says so loudly when it is not (a group or leader that outlives SIGKILL)" do
    Samen.Meta.CiDriverGuard.run_case!("KILLWAITLOUD")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SeamGuard do
  use ExUnit.Case, async: true

  test "SEAMGUARD a test seam never changes a real run silently: refused without the self-test marker, refused when malformed" do
    Samen.Meta.CiDriverGuard.run_case!("SEAMGUARD")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.FlagParts do
  use ExUnit.Case, async: true

  test "FLAGPARTS the parts of the flagship probe divide its phases and each part has one step" do
    Samen.Meta.CiDriverGuard.run_case!("FLAGPARTS")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SuiteSplit do
  use ExUnit.Case, async: true

  test "SUITESPLIT the shares of a divided suite hold every test file once and a short share fails" do
    Samen.Meta.CiDriverGuard.run_case!("SUITESPLIT")
  end
end

defmodule Samen.Meta.CiDriverGuardTest.SliceTarget do
  use ExUnit.Case, async: true

  test "SLICETGT a selection is cut into jobs of the target size, never past the job limit" do
    Samen.Meta.CiDriverGuard.run_case!("SLICETGT")
  end
end
