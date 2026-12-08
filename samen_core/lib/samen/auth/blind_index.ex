defmodule Samen.Auth.BlindIndex do
  @moduledoc """
  The blind-index email lookup (ADR-035 §4.1) — the vault-compatible identity
  query `ash_authentication` needed a plaintext column for. No plaintext email
  column exists anywhere (INV-1); sign-in/reset/invite lookups instead compare
  `email_bidx = Base.encode16(HMAC-SHA256(k_bidx, normalize(email)))`.

  ## `k_bidx` — the reserved synthetic KMS subject

  `Samen.Kms`'s behaviour is subject-keyed only (no purpose-key API). `k_bidx` is
  provisioned as the reserved SYNTHETIC subject `"sys:bidx"` through the ordinary
  `generate_subject_key/1` + `unwrap/1` callbacks — no new adapter, no new
  behaviour callback. `"sys:bidx"` is org-independent (sign-in happens BEFORE a
  subject/org context exists) and is never the app `secret_key_base`.
  `"sys:bidx"` is PERMANENTLY EXCLUDED from `shred/1` (`Samen.Kms.shred/1`
  refuses it structurally) — shredding the shared lookup key would break every
  login, not erase one subject.

  ## Properties (ADR-035 §4.1)

    * Non-reversible (keyed HMAC) — equality-only lookup, exactly what sign-in,
      password reset, invite-matching, and Credential uniqueness need.
    * `normalize/1` = trim + NFC + lowercase, so `" A@Ex.TEST "`, `"a@ex.test"`,
      and an NFC-equivalent Unicode form all compute the SAME index.
    * `compute/1` never returns the plaintext or the lowercased email as the
      index — see the red test in `samen_core/test/auth/blind_index_test.exs`.
  """

  alias Samen.Kms

  @bidx_subject "sys:bidx"

  @doc "The reserved synthetic KMS subject `k_bidx` is provisioned under."
  @spec bidx_subject() :: String.t()
  def bidx_subject, do: @bidx_subject

  @doc """
  Normalize an email for blind-index computation: trim, NFC-normalize, lowercase.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(email) when is_binary(email) do
    email
    |> String.trim()
    |> String.normalize(:nfc)
    |> String.downcase()
  end

  @doc """
  Compute the blind index for `email`: `Base.encode16(HMAC-SHA256(k_bidx,
  normalize(email)))`. Ensures `k_bidx` exists (provisioning it under the
  reserved subject on first use) and never raises — I/O errors from the KMS
  adapter surface as `{:error, term}`.
  """
  @spec compute(String.t()) :: {:ok, String.t()} | {:error, term}
  def compute(email) when is_binary(email) do
    with :ok <- ensure_bidx_key(),
         {:ok, k_bidx} <- Kms.adapter().unwrap(@bidx_subject) do
      digest = :crypto.mac(:hmac, :sha256, k_bidx, normalize(email))
      {:ok, Base.encode16(digest, case: :upper)}
    end
  end

  # A key that is not in the store is created only while no registered blind-index column holds a value: an index
  # computed under a new key would never match the stored ones. The check runs only when the key is absent; with the
  # key present `compute/1` does no query.
  @doc false
  # `env_reader` is the `Samen.Kms.prod?/1` seam.
  @spec ensure_bidx_key((-> atom())) :: :ok | {:error, term}
  def ensure_bidx_key(env_reader \\ &Mix.env/0) do
    case Kms.adapter().attest(@bidx_subject) do
      {:ok, %{state: :active}} -> :ok
      {:ok, %{state: :shredded}} -> {:error, :shredded}
      {:ok, %{state: :absent}} -> create_unless_indexed(env_reader)
      {:error, _} = error -> error
    end
  end

  defp create_unless_indexed(env_reader) do
    case indexed_values?(env_reader) do
      false ->
        case Kms.adapter().generate_subject_key(@bidx_subject) do
          {:ok, _wrapped} -> :ok
          error -> error
        end

      true ->
        Samen.Observability.Failure.report_write(:blind_index_key, nil, :key_missing)
        {:error, :key_missing}
    end
  end

  # Does any registered blind-index column hold a value? One `LIMIT 1` per column, stopping at the first value.
  # Without a configured repo a production build answers yes (it never creates the key); development and test
  # answer no.
  defp indexed_values?(env_reader) do
    case Application.get_env(:samen_core, :vault_repo) do
      nil ->
        Samen.Kms.prod?(env_reader)

      repo ->
        Samen.Erasure.Completeness.resources()
        |> Samen.DerivedLinkable.discover()
        |> Enum.filter(& &1.registered?)
        |> Enum.uniq_by(&{&1.table, &1.column})
        |> Enum.any?(&column_holds_value?(repo, &1))
    end
  end

  defp column_holds_value?(repo, %{table: table, column: column}) do
    sql = "SELECT 1 FROM #{safe_ident!(table)} WHERE #{safe_ident!(column)} IS NOT NULL LIMIT 1"
    %{num_rows: rows} = Ecto.Adapters.SQL.query!(repo, sql, [])
    rows > 0
  end

  defp safe_ident!(name) do
    str = to_string(name)

    if Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, str),
      do: str,
      else: raise(ArgumentError, "unsafe SQL identifier in a blind-index column registration: #{inspect(str)}")
  end
end
