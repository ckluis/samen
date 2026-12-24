defmodule SamenKmsAws.Keys do
  @moduledoc """
  The keys of Amazon's key service that the store may use, from the environment:

      SAMEN_KMS_AWS_KEYS="aws2:arn:aws:kms:eu-west-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab,aws1:arn:..."

  Each entry is a name (`aws` and 1 to 6 digits), a colon and the ARN of a symmetric KMS key. The first is the one new keys are
  wrapped under. The names never meet those of `Samen.Kms.Keyring` (`k1`, `k2`), so both may be in use at once.

  An ARN is no secret. It is the ARN of a key, never of an alias: an alias can be pointed at another key, and what was wrapped
  under the first one would no longer open. The region of the request is the one in the ARN.
  """

  @variable "SAMEN_KMS_AWS_KEYS"
  @name ~r/\Aaws[0-9]{1,6}\z/
  @arn ~r/\Aarn:(aws|aws-cn|aws-us-gov):kms:([a-z]{2}(?:-[a-z]+)+-[0-9]+):[0-9]{12}:key\/[A-Za-z0-9-]{1,128}\z/

  @type key :: %{version: String.t(), arn: String.t(), region: String.t(), host: String.t()}

  @doc "The environment variable."
  @spec variable() :: String.t()
  def variable, do: @variable

  @doc "The keys, the current one first."
  @spec load() :: {:ok, [key(), ...]} | {:error, :not_configured | :aws_keys_malformed | :aws_key_duplicate}
  def load, do: @variable |> System.get_env("") |> parse()

  @doc false
  def parse(text) do
    entries = text |> String.split(",") |> Enum.map(&String.trim/1)

    if entries == [""] do
      {:error, :not_configured}
    else
      keys = Enum.map(entries, &entry/1)

      cond do
        :error in keys -> {:error, :aws_keys_malformed}
        repeated?(keys, & &1.version) or repeated?(keys, & &1.arn) -> {:error, :aws_key_duplicate}
        true -> {:ok, keys}
      end
    end
  end

  defp repeated?(keys, by), do: Enum.uniq_by(keys, by) != keys

  defp entry(text) do
    with [version, arn] <- String.split(text, ":", parts: 2),
         true <- version =~ @name,
         [_, partition, region] <- Regex.run(@arn, arn) do
      %{version: version, arn: arn, region: region, host: "kms.#{region}.amazonaws.com" <> if(partition == "aws-cn", do: ".cn", else: "")}
    else
      _ -> :error
    end
  end
end
