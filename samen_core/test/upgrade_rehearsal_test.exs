defmodule Samen.UpgradeRehearsalTest do
  @moduledoc """
  The rehearsal of the upgrade guide (`scripts/upgrade_rehearsal.sh`, step D36), as far as it can be proven without building an app:
  it covers every step of the guide, and each check it decides by refuses what it has to refuse. The rehearsal itself is the CI steps
  `upgrade_rehearsal_first` and `upgrade_rehearsal_second`, every night.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../scripts/upgrade_rehearsal_test.py", __DIR__)

  defp passes(name) do
    {out, code} = System.cmd("python3", [@script, name], stderr_to_stdout: true)
    assert code == 0, out
    assert out =~ "UPGRADE REHEARSAL SELF-TEST: #{name} passed"
  end

  test "every step of groups A to D is done or left out with a reason", do: passes("steps")
  test "the steps are done in the order of the guide", do: passes("order")
  test "the site is down in the lines the guide says", do: passes("day")
  test "the statements are the ones the guide prints", do: passes("statements")
  test "a table that lost a row is noticed", do: passes("rows")
  test "an audit chain that does not verify is noticed", do: passes("chain")
  test "only the line a dry run prints is run", do: passes("dry_run")
  test "a row, a number or a page that is not as it was is noticed on the day of one set", do: passes("one_set")
  test "a step that finds nothing to change fails", do: passes("edits")
  test "a page that is not the page asked for is a failure", do: passes("browser")
  test "a moment without an answer is noticed", do: passes("visitor")
  test "a release that does not start is a failure with its reason", do: passes("release")
  test "a check that does not hold ends the rehearsal", do: passes("verdict")

  test "every case of the self-test is run here" do
    {out, 0} = System.cmd("python3", [@script, "--list"])
    here = Regex.scan(~r/passes\("(\w+)"\)/, File.read!(__ENV__.file), capture: :all_but_first)
    assert Enum.sort(String.split(out)) == here |> List.flatten() |> Enum.sort()
  end
end
