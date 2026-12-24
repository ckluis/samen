defmodule Samen.Meta.GateVerdictTest do
  @moduledoc """
  What the last lines of the mutation gate and of the sabotage harness may say, as named tests that a sabotage can flip. The cases
  themselves, with their positive controls, are `MUTSTOP` (ADR-049, contract 6) and `SABGOON` in `scripts/ci_test.sh`: the real scripts
  in a throwaway checkout, with stubs for the engine and the tests. They have a file of their own so that a replay runs these cases and
  not every case of the CI driver.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../../scripts/ci_test.sh", __DIR__)
  # An outer run's settings must not reach the nested one.
  @scrub Enum.map(~w(SAMEN_CI_HOME SAMEN_CI_MANIFEST SAMEN_CI_REPO SAMEN_CI_DRIVER SAMEN_MUTATE_LOCK_PID SAMEN_MUTATION_RUNNER), &{&1, nil})

  test "MUTSTOP mutate.sh passes only when every planned mutant has a verdict", do: run_case!("MUTSTOP")

  test "SABGOON sabotage.sh goes on after a patch that does not flip and names every failed patch", do: run_case!("SABGOON")

  defp run_case!(name) do
    {out, code} = System.cmd("bash", [@script, name], env: @scrub, stderr_to_stdout: true)
    assert code == 0 and out =~ "CASE #{name}: PASS", out
  end
end
