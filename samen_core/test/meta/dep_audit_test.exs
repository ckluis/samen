defmodule Samen.Meta.DepAuditTest do
  @moduledoc """
  `scripts/dep_audit` (the `dep_audit` gate step): every locked package of every mix project is audited against the signed Hex
  registry, and the step fails when it cannot get fresh verified data. This module gives the cases `DEPAUDIT`, `DEPAUDITLOCKS` and
  `DEPAUDITFLOORS` of `scripts/ci_test.sh` names the sabotage harness can flip; it is its own file so a sabotage replay runs only them
  (three tests, so each stays well under the test timeout).
  The case replays registry bytes captured from the real service (`scripts/dep_audit_fixtures/`).
  """
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../..", __DIR__)
  @script Path.join(@repo_root, "scripts/ci_test.sh")
  @scrub ~w(SAMEN_CI_HOME SAMEN_CI_MANIFEST SAMEN_CI_REPO SAMEN_CI_DRIVER SAMEN_CI_TOOLCHAIN SAMEN_SABOTAGE_ROOT
            SAMEN_CI_TEST_HOLD_LAUNCH SAMEN_CI_TEST_HOLD_KIND SAMEN_CI_TEST_HOLD_LIMIT_S)
         |> Enum.map(&{&1, nil})

  defp run_case!(name) do
    {out, rc} = System.cmd("bash", [@script, name], stderr_to_stdout: true, env: @scrub)

    assert rc == 0 and out =~ "CASE #{name}: PASS",
           "scripts/ci_test.sh #{name} failed (exit #{rc}):\n#{String.slice(out, -3000, 3000)}"
  end

  test "DEPAUDIT every mix project is audited for advisories and retired packages, and one that cannot be audited fails" do
    run_case!("DEPAUDIT")
  end

  test "DEPAUDITLOCKS a lock that is not the file Mix writes, an unlisted mix.exs and a changed git environment are refused" do
    run_case!("DEPAUDITLOCKS")
  end

  test "DEPAUDITFLOORS a package with an advisory needs a requirement that keeps it above the fix, and a record changed after signing fails" do
    run_case!("DEPAUDITFLOORS")
  end
end
