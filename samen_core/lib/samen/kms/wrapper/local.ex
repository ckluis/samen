defmodule Samen.Kms.Wrapper.Local do
  @moduledoc """
  The `Samen.Kms.Wrapper` whose master keys come from the environment variable `SAMEN_KMS_MASTER_KEYS`
  (`Samen.Kms.Keyring`). It wraps in the app's own process, with wrap format 2 (`Samen.Kms.Crypto.wrap_bound/4`).
  """
  @behaviour Samen.Kms.Wrapper

  alias Samen.Kms.{Crypto, Keyring}

  @impl true
  def wrap(subject_id, dek) do
    with {:ok, keyring} <- keyring() do
      version = hd(Keyring.versions(keyring))
      {:ok, key} = Keyring.key(keyring, version)
      {:ok, version, Crypto.wrap_bound(key, dek, subject_id, version)}
    end
  end

  @impl true
  def unwrap(subject_id, version, wrapped) do
    with {:ok, keyring} <- keyring() do
      case Keyring.key(keyring, version) do
        {:ok, key} -> Crypto.unwrap_bound(key, wrapped, subject_id, version)
        :error -> {:error, :unknown_version}
      end
    end
  end

  @impl true
  def unwrap_with_copy(copy, subject_id, version, wrapped) do
    with {:ok, keyring} <- Keyring.parse(copy),
         [^version] <- Keyring.versions(keyring),
         {:ok, key} <- Keyring.key(keyring, version) do
      Crypto.unwrap_bound(key, wrapped, subject_id, version)
    else
      _another_name_or_no_entry -> {:error, :not_a_copy}
    end
  end

  @impl true
  def versions, do: with({:ok, keyring} <- keyring(), do: {:ok, Keyring.versions(keyring)})

  @impl true
  def readiness(opts) do
    with {:ok, _keyring} <- Keyring.load(opts), do: :ok
  end

  defp keyring do
    with {:error, cause, _message} <- Keyring.load(), do: {:error, cause}
  end
end
