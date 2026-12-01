defmodule Samen.Meta.DepAuditTest do
  @moduledoc """
  `scripts/dep_audit` (the `dep_audit` gate step): every locked package of every mix project is audited against the signed Hex
  registry, and the step fails when it cannot get fresh verified data. This module gives the case `DEPAUDIT` of
  `scripts/ci_test.sh` a name the sabotage harness can flip; it is its own file so a sabotage replay runs only this case.
  The case replays registry bytes captured from the real service (`scripts/dep_audit_fixtures/`).
  """
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../..", __DIR__)
  @script Path.join(@repo_root, "scripts/ci_test.sh")
  @scrub ~w(SAMEN_CI_HOME SAMEN_CI_MANIFEST SAMEN_CI_REPO SAMEN_CI_DRIVER SAMEN_CI_TOOLCHAIN SAMEN_SABOTAGE_ROOT
            SAMEN_CI_TEST_HOLD_LAUNCH SAMEN_CI_TEST_HOLD_KIND SAMEN_CI_TEST_HOLD_LIMIT_S)
         |> Enum.map(&{&1, nil})

  test "DEPAUDIT every mix project is audited for advisories and retired packages, and one that cannot be audited fails" do
    {out, rc} = System.cmd("bash", [@script, "DEPAUDIT"], stderr_to_stdout: true, env: @scrub)

    assert rc == 0 and out =~ "CASE DEPAUDIT: PASS", "scripts/ci_test.sh DEPAUDIT failed (exit #{rc}):\n#{String.slice(out, -3000, 3000)}"
  end
end
