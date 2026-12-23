defmodule Samen.Meta.BreakTiersGuard do
  @moduledoc """
  ADR-053 section 9: the cases of `scripts/ci_test.sh` that prove when a break-the-code check runs, as named ExUnit tests
  so the sabotage harness can flip them. They have a file of their own because a sabotage replays its whole test file, and
  `ci_driver_guard_test.exs` runs every case of the driver. One module per case, so the cases run concurrently.
  """
  import ExUnit.Assertions

  @script Path.expand("../../../scripts/ci_test.sh", __DIR__)
  # A nested driver must not inherit an outer run's state, manifest, repository or test seams.
  @scrub ~w(SAMEN_CI_HOME SAMEN_CI_MANIFEST SAMEN_CI_REPO SAMEN_CI_DRIVER SAMEN_CI_TOOLCHAIN SAMEN_SABOTAGE_ROOT GITHUB_OUTPUT)
         |> Enum.map(&{&1, nil})

  def run_case!(name) do
    {out, rc} = System.cmd("bash", [@script, name], env: @scrub, stderr_to_stdout: true)

    assert rc == 0 and out =~ "CASE #{name}: PASS",
           "scripts/ci_test.sh #{name} failed (exit #{rc}):\n#{out}"
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.TierRegion do
  use ExUnit.Case, async: true

  test "TIERREGION a change reaches the function or block it edits, and the whole file when that cannot be decided" do
    Samen.Meta.BreakTiersGuard.run_case!("TIERREGION")
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.TierSel do
  use ExUnit.Case, async: true

  test "TIERSEL before a merge every check the change meets runs and every other one is named; after it all are replayed" do
    Samen.Meta.BreakTiersGuard.run_case!("TIERSEL")
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.TierTest do
  use ExUnit.Case, async: true

  test "TIERTEST a change that alters the test a sabotage names runs that sabotage before the merge" do
    Samen.Meta.BreakTiersGuard.run_case!("TIERTEST")
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.TierDefer do
  use ExUnit.Case, async: true

  test "TIERDEFER a deferred check is recorded as deferred and never as passed" do
    Samen.Meta.BreakTiersGuard.run_case!("TIERDEFER")
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.MainGate do
  use ExUnit.Case, async: true

  test "MAINGATE a red, overdue or unreadable main stops new merges, and the label is a visible exception" do
    Samen.Meta.BreakTiersGuard.run_case!("MAINGATE")
  end
end

defmodule Samen.Meta.BreakTiersGuardTest.MergedRange do
  use ExUnit.Case, async: true

  test "MERGEDRANGE the after-merge run starts where the last green run ended" do
    Samen.Meta.BreakTiersGuard.run_case!("MERGEDRANGE")
  end
end
