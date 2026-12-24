defmodule SamenKmsAws.SmokeTest do
  @moduledoc "`mix samen.smoke.kms_aws` against the stand-in: it passes only when every key wraps and opens, and asks nothing unless told to."
  use SamenKmsAws.Case, async: false

  alias SamenKmsAws.{Case, StandIn}

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      System.delete_env("SAMEN_KMS_AWS_LIVE")
    end)
  end

  defp smoke do
    result = catch_exit(exit(Mix.Tasks.Samen.Smoke.KmsAws.run([])))
    {result, said([])}
  end

  defp said(lines) do
    receive do
      {:mix_shell, :info, [line]} -> said([line | lines])
    after
      0 -> lines |> Enum.reverse() |> Enum.join("\n")
    end
  end

  test "asks nothing unless told to" do
    assert {_, "KMS-AWS-SMOKE: SKIPPED" <> _} = smoke()
    assert StandIn.requests() == []
  end

  test "passes when every key wraps and opens, and names the one that does not" do
    System.put_env("SAMEN_KMS_AWS_LIVE", "1")
    assert {_, out} = smoke()
    assert out == "KMS-AWS-SMOKE: aws2 wraps and opens\nKMS-AWS-SMOKE: aws1 wraps and opens\nKMS-AWS-SMOKE: PASSED"

    StandIn.key_state(Case.arn1(), :disabled)
    assert {{:shutdown, 1}, out} = smoke()
    assert out =~ "KMS-AWS-SMOKE: FAILED (aws1: "
    refute out =~ "PASSED"

    System.delete_env("SAMEN_KMS_AWS_KEYS")
    assert {{:shutdown, 1}, "KMS-AWS-SMOKE: FAILED" <> _} = smoke()
  end
end
