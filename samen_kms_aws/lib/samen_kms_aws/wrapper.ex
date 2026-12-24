defmodule SamenKmsAws.Wrapper do
  @moduledoc """
  A `Samen.Kms.Wrapper` whose master keys are kept by Amazon's key service, AWS KMS. A subject's key is wrapped and opened there;
  the master key never leaves it, so nobody keeps a copy.

  **Not yet run against AWS.** It is written after Amazon's documentation and tested against a stand-in on this machine
  (`SamenKmsAws.StandIn`), which checks the signature, the key, the encryption context and answers with the documented errors.

      config :samen_core, :kms_wrapper, SamenKmsAws.Wrapper
      # together with the master keys two people keep; the first of the list wraps new keys
      config :samen_core, :kms_wrapper, [SamenKmsAws.Wrapper, Samen.Kms.Wrapper.Local]

  The keys are named by `SAMEN_KMS_AWS_KEYS` (`SamenKmsAws.Keys`), the requests signed with `SamenKmsAws.Credentials`. Without
  either, every call answers `{:error, :not_configured}`.

  ## What Amazon is asked

  `Encrypt` with a key this app made, not `GenerateDataKey`: changing the master key wraps the same key again, so the wrapper is
  given the key and does not choose it. `Decrypt` always names the KMS key, so Amazon opens nothing wrapped under another one, and
  the answer must name it too.

  Every request carries an encryption context, which Amazon binds to the wrapped key: the version, and a hash of the subject's id.
  A context stands in plain text in the account's CloudTrail log, which outlives an erasure; the hash names nobody to a reader of it.

  ## What it costs

  Every read of a protected value asks Amazon once, and so does the start of the app for each key it holds. Nothing is kept
  between two reads: an erased person's key would be in that memory. While Amazon does not answer, protected values are not
  readable, no new person's data can be written, and the app does not start.
  """
  @behaviour Samen.Kms.Wrapper

  alias SamenKmsAws.{Client, Credentials, Keys}

  @key_bytes 32

  @impl true
  def wrap(subject_id, dek) do
    with {:ok, [key | _]} <- Keys.load(),
         {:ok, wrapped} <- wrap_under(key, subject_id, dek),
         do: {:ok, key.version, wrapped}
  end

  @doc "Wrap `dek` under `key`, which need not be the current one. The store calls `wrap/2`; this is for `mix samen.smoke.kms_aws`."
  @spec wrap_under(Keys.key(), String.t(), binary()) :: {:ok, binary()} | {:error, atom()}
  def wrap_under(key, subject_id, dek) when byte_size(dek) == @key_bytes,
    do: ask(key, "Encrypt", %{"Plaintext" => Base.encode64(dek)}, subject_id, "CiphertextBlob")

  @impl true
  def unwrap(subject_id, version, wrapped) do
    with {:ok, keys} <- Keys.load(),
         %{} = key <- Enum.find(keys, {:error, :unknown_version}, &(&1.version == version)),
         {:ok, dek} <- ask(key, "Decrypt", %{"CiphertextBlob" => Base.encode64(wrapped)}, subject_id, "Plaintext"),
         do: if(byte_size(dek) == @key_bytes, do: {:ok, dek}, else: {:error, :aws_unexpected_answer})
  end

  defp ask(key, operation, params, subject_id, wanted) do
    params = Map.merge(params, %{"KeyId" => key.arn, "EncryptionContext" => context(subject_id, key.version)})

    with {:ok, answer} <- Client.call(key, operation, params) do
      with %{"KeyId" => arn, ^wanted => encoded} when arn == key.arn and is_binary(encoded) <- answer,
           {:ok, <<_, _::binary>> = bytes} <- Base.decode64(encoded) do
        {:ok, bytes}
      else
        _ -> {:error, :aws_unexpected_answer}
      end
    end
  end

  @doc false
  def context(subject_id, version) do
    %{"samen:version" => version, "samen:subject" => Base.url_encode64(:crypto.hash(:sha256, "samen:kms:aws:subject:" <> subject_id), padding: false)}
  end

  @impl true
  def versions, do: with({:ok, keys} <- Keys.load(), do: {:ok, Enum.map(keys, & &1.version)})

  @doc "Whether it is configured. Asks Amazon nothing: the start check of the store opens a value under every key it holds."
  @impl true
  def readiness(opts) do
    with {:keys, {:ok, [key | _]}} <- {:keys, Keys.load()},
         {:credentials, {:ok, _}} <- {:credentials, Credentials.load()},
         {:ok, _url} <- Client.url(key, opts) do
      :ok
    else
      {:credentials, {:error, :not_configured}} -> {:error, :not_configured, "Amazon's key service cannot be used: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are not set."}
      {_, {:error, cause}} -> {:error, cause, describe(cause)}
      {:error, cause} -> {:error, cause, describe(cause)}
    end
  end

  @impl true
  def describe(cause), do: "Amazon's key service cannot be used: " <> said(cause) <> "."

  defp said(:not_configured), do: "#{Keys.variable()} or the credentials (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY) are not set"
  defp said(:aws_keys_malformed), do: "#{Keys.variable()} is not a list such as aws1:arn:aws:kms:REGION:ACCOUNT:key/ID; each entry names a key, not an alias"
  defp said(:aws_key_duplicate), do: "two entries of #{Keys.variable()} have the same name or the same key"
  defp said(:aws_endpoint_insecure), do: "the configured endpoint does not use https"
  defp said(:aws_credentials_unavailable), do: "the function named by `config :samen_kms_aws, :credentials` gave no credentials"
  defp said(:aws_credentials_refused), do: "Amazon does not accept the credentials or the signature. Check the access key, whether temporary credentials have expired, and the clock of this machine"
  defp said(:aws_access_denied), do: "these credentials may not use the key. They need kms:Encrypt and kms:Decrypt on it"
  defp said(:aws_key_not_found), do: "the key does not exist in that account and region"
  defp said(:aws_key_not_usable), do: "the key is disabled, waits for its deletion, or is not a symmetric key for encryption"
  defp said(:aws_throttled), do: "Amazon turned the request away because this account sends too many"
  defp said(:aws_unavailable), do: "it does not answer"
  defp said(cause), do: "it answered in a way this version does not know (#{cause})"
end
