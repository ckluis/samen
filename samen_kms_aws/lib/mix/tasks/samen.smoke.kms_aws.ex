defmodule Mix.Tasks.Samen.Smoke.KmsAws do
  @moduledoc """
  Try Amazon's key service with your own account: wrap a throwaway key under every key of `SAMEN_KMS_AWS_KEYS`, open it again, and
  see that it does not open for another subject. It uses no database and stores nothing. A person runs it; no CI step does.

      SAMEN_KMS_AWS_LIVE=1 mix samen.smoke.kms_aws

  It ends with one of:

    * `KMS-AWS-SMOKE: PASSED` (exit 0): Amazon did all of it, for every key;
    * `KMS-AWS-SMOKE: SKIPPED` (exit 0): the variable above is not set, so nothing was asked;
    * `KMS-AWS-SMOKE: FAILED` (exit 1): with what is wrong.
  """
  use Mix.Task

  alias SamenKmsAws.{Keys, Wrapper}

  @shortdoc "Try AWS KMS with your own account (SAMEN_KMS_AWS_LIVE=1)"

  @impl Mix.Task
  def run(_args) do
    if System.get_env("SAMEN_KMS_AWS_LIVE") == "1" do
      {:ok, _} = Application.ensure_all_started(:req)

      with {:ok, keys} <- Keys.load(),
           nil <- Enum.find_value(keys, &failed/1) do
        say("PASSED")
      else
        {:error, cause} -> failed!(Wrapper.describe(cause))
        {version, what} -> failed!("#{version}: #{what}")
      end
    else
      say("SKIPPED (set SAMEN_KMS_AWS_LIVE=1 to ask Amazon)")
    end
  end

  # `nil`, or `{version, what went wrong}`
  defp failed(key) do
    dek = :crypto.strong_rand_bytes(32)

    with {:ok, wrapped} <- Wrapper.wrap_under(key, "smoke-a", dek),
         {:ok, ^dek} <- Wrapper.unwrap("smoke-a", key.version, wrapped),
         {:error, :decrypt_failed} <- Wrapper.unwrap("smoke-b", key.version, wrapped) do
      say("#{key.version} wraps and opens")
      nil
    else
      {:ok, _other} -> {key.version, "the key opened as other bytes, or for another subject"}
      {:error, cause} -> {key.version, Wrapper.describe(cause)}
    end
  end

  defp failed!(what) do
    say("FAILED (#{what})")
    exit({:shutdown, 1})
  end

  defp say(text), do: Mix.shell().info("KMS-AWS-SMOKE: " <> text)
end
