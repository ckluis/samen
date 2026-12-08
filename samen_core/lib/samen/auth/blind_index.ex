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
  # key present `compute/1` makes no query.
  #
  # One rule for what the check cannot ask: a column it could not query (no repo for its resource) and a host that
  # registers no blind-index column at all are "unknown". Production refuses on unknown; development and test read it
  # as "no values". A query that fails is `{:error, :unavailable}` (reported); it never creates a key.
  @doc false
  # `env_reader` is the `Samen.Kms.prod?/1` seam; `opts` (`:resources`, `:domains`, `:otp_app`) name where the registered
  # columns are discovered, as in `Samen.Erasure.Completeness.resources/1`.
  @spec ensure_bidx_key((-> atom()), keyword()) :: :ok | {:error, term}
  def ensure_bidx_key(env_reader \\ &Mix.env/0, opts \\ []) do
    case Kms.adapter().attest(@bidx_subject) do
      {:ok, %{state: :active}} -> :ok
      {:ok, %{state: :shredded}} -> {:error, :shredded}
      {:ok, %{state: :absent}} -> create_unless_indexed(env_reader, opts)
      {:error, reason} = error -> refuse(error, reason)
    end
  end

  defp create_unless_indexed(env_reader, opts) do
    case indexed_values(env_reader, opts) do
      {:ok, false} -> create_key()
      {:ok, true} -> recheck_key()
      {:error, :unavailable} = error -> refuse(error, :unavailable)
    end
  end

  defp create_key do
    case Kms.adapter().generate_subject_key(@bidx_subject) do
      {:ok, _wrapped} -> :ok
      {:error, :shredded} = error -> error
      {:error, reason} = error -> refuse(error, reason)
    end
  end

  # A concurrent first use may have created the key between the store check and the column check: the store is asked
  # once more before the refusal.
  defp recheck_key do
    case Kms.adapter().attest(@bidx_subject) do
      {:ok, %{state: :active}} -> :ok
      {:ok, %{state: :shredded}} -> {:error, :shredded}
      {:ok, %{state: :absent}} -> refuse({:error, :key_missing}, :key_missing)
      {:error, reason} = error -> refuse(error, reason)
    end
  end

  defp refuse(error, reason) do
    Samen.Observability.Failure.report(:write, :blind_index_key, nil, reason, [])
    error
  end

  # Does any registered blind-index column hold a value? `{:ok, true}` at the first one (one `LIMIT 1` per column, on
  # its own resource's repo). `{:ok, true}` also in production when the answer is unknown (see above).
  defp indexed_values(env_reader, opts) do
    columns =
      opts
      |> Keyword.take([:resources, :domains, :otp_app])
      |> Samen.Erasure.Completeness.resources()
      |> Samen.DerivedLinkable.discover()
      |> Enum.filter(& &1.registered?)
      |> Enum.uniq_by(&{&1.table, &1.column})

    unknown? = columns == [] or Enum.any?(columns, &(repo_of(&1) == nil))

    case first_value(columns) do
      {:ok, true} -> {:ok, true}
      {:ok, false} -> {:ok, unknown? and Samen.Kms.prod?(env_reader)}
      {:error, _} = error -> error
    end
  end

  defp first_value(columns) do
    Enum.reduce_while(columns, {:ok, false}, fn column, acc ->
      case column_holds_value?(column) do
        {:ok, true} -> {:halt, {:ok, true}}
        {:ok, false} -> {:cont, acc}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp repo_of(%{resource: resource}), do: AshPostgres.DataLayer.Info.repo(resource, :read)

  defp column_holds_value?(%{table: table, column: column} = descriptor) do
    with repo when not is_nil(repo) <- repo_of(descriptor),
         {:ok, table} <- identifier(table),
         {:ok, column} <- identifier(column) do
      sql = "SELECT 1 FROM #{table} WHERE #{column} IS NOT NULL LIMIT 1"
      %{num_rows: rows} = Ecto.Adapters.SQL.query!(repo, sql, [])
      {:ok, rows > 0}
    else
      nil -> {:ok, false}
      {:error, :unavailable} = error -> error
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  # A table or column name is a plain snake_case token or the column is not read (and the answer is "unavailable").
  defp identifier(name) do
    str = to_string(name)
    if Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, str), do: {:ok, str}, else: {:error, :unavailable}
  end
end
