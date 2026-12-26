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
  Compute the blind index for `email`: `Base.encode16(HMAC-SHA256(k_bidx, normalize(email)))`.

  Ensures `k_bidx` exists: with the key in the store nothing else is read; with the key absent a key is created only
  while no registered blind-index column holds a value. Answers, besides `{:ok, index}`:

    * `{:error, :key_missing}` — the key is absent while a registered column holds a value (reported, no key created);
    * `{:error, :blind_index_columns_unknown}` — the key is absent and a production build cannot tell whether a
      value exists: the app's list of domains registers no blind-index column, or a registered column's resource has
      no repo (reported, no key created; fix the configuration, see upgrade step D20);
    * `{:error, :unavailable}` — a registered column could not be read: a database error, a connection error, a
      checkout the test sandbox refused or a repo that is not started (reported, no key created);
    * `{:error, :shredded}` or the key store's own error — handed through.

  Those are the exceptions this function handles; any other exception raised while reading the columns is not caught.
  """
  @spec compute(String.t()) :: {:ok, String.t()} | {:error, term}
  def compute(email) when is_binary(email) do
    with :ok <- ensure_bidx_key(),
         {:ok, k_bidx} <- Kms.adapter().unwrap(@bidx_subject) do
      digest = :crypto.mac(:hmac, :sha256, k_bidx, normalize(email))
      {:ok, Base.encode16(digest, case: :upper)}
    end
  end

  @doc false
  # A key of its own for another purpose, derived from the system key, so that no value made for one purpose is ever one of another.
  @spec derived_key(String.t()) :: {:ok, binary()} | {:error, term}
  def derived_key(label) when is_binary(label) do
    with :ok <- ensure_bidx_key(),
         {:ok, system} <- Kms.adapter().unwrap(@bidx_subject),
         do: {:ok, :crypto.mac(:hmac, :sha256, system, label)}
  end

  # A key that is not in the store is created only while no registered blind-index column holds a value: an index
  # computed under a new key would never match the stored ones. The check runs only when the key is absent; with the
  # key present `compute/1` makes no query.
  #
  # One rule for what the check cannot ask: a host that registers no blind-index column and a registered column whose
  # resource has no repo are "unknown". Production refuses on unknown with `:blind_index_columns_unknown` (a lost key
  # is `:key_missing`, which needs a stored value); development and test read it as "no values". A read that fails is
  # `{:error, :unavailable}` (reported); it never creates a key.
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
      :none -> create_key()
      :values -> recheck_key()
      :unknown -> refuse({:error, :blind_index_columns_unknown}, :blind_index_columns_unknown)
      {:error, :unavailable} = error -> refuse(error, :unavailable)
    end
  end

  # The key is made only in the store the database is bound to (`Samen.Kms.Binding.guard_key_creation/2`): a mismatch is
  # `{:error, :key_store_mismatch}` and no key is made; a binding that cannot be read is `{:error, :unavailable}`.
  defp create_key do
    with :ok <- guard_binding() do
      case Kms.adapter().generate_subject_key(@bidx_subject) do
        {:ok, _wrapped} -> :ok
        {:error, :shredded} = error -> error
        {:error, reason} = error -> refuse(error, reason)
      end
    end
  end

  defp guard_binding do
    case Samen.Kms.Binding.guard_configured() do
      :ok -> :ok
      {:error, reason} = error -> refuse(error, reason)
    end
  end

  @doc """
  Whether a registered blind-index column holds a value: `:values`, `:none`, `:unknown` (a host that registers none, or a
  column whose resource has no repo, in production) or `{:error, :unavailable}`. `Samen.Kms.Reconcile.bind!/4` asks it of a
  database with no live subject: the key store it binds must then hold `sys:bidx`. Options as `ensure_bidx_key/2`, and
  `:env_reader`.
  """
  @spec indexed_values(keyword()) :: :values | :none | :unknown | {:error, :unavailable}
  def indexed_values(opts \\ []), do: indexed_values(Keyword.get(opts, :env_reader, &Mix.env/0), opts)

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

  # `:values` at the first registered column that holds one (one `LIMIT 1` per column, on its own resource's write
  # repo), else `:unknown` (production only, see above) or `:none`.
  defp indexed_values(env_reader, opts) do
    columns =
      opts
      |> Keyword.take([:resources, :domains, :otp_app])
      |> Samen.Erasure.Completeness.resources()
      |> Samen.DerivedLinkable.discover()
      |> Enum.filter(& &1.registered?)
      |> Enum.uniq_by(&{&1.resource, &1.table, &1.column})

    unknown? = columns == [] or Enum.any?(columns, &(repo_of(&1) == nil))

    case with(:none <- first_value(columns), do: framework_value()) do
      :values -> :values
      :none -> if unknown? and Samen.Kms.prod?(env_reader), do: :unknown, else: :none
      {:error, :unavailable} = error -> error
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] -> {:error, :unavailable}
  end

  defp first_value(columns) do
    Enum.reduce_while(columns, :none, fn column, acc ->
      case column_holds_value?(column) do
        true -> {:halt, :values}
        false -> {:cont, acc}
        {:error, :unavailable} = error -> {:halt, error}
      end
    end)
  end

  # The framework's own tables under this key (`Samen.DerivedLinkable.framework_tables/0`), in the app's repo. A database without the
  # table holds no value.
  defp framework_value do
    case Samen.Repo.configured([:marketing_repo, :non_pii_repo, :reveal_grant_repo, :verify_repo]) do
      nil -> :none
      repo -> if started?(repo), do: Enum.find_value(Samen.DerivedLinkable.framework_tables(), :none, &framework_value(repo, &1)), else: {:error, :unavailable}
    end
  end

  defp framework_value(repo, %{table_name: table, bidx_column: column}) do
    with {:ok, %{rows: [[true]]}} <- repo.query("SELECT to_regclass($1) IS NOT NULL", [table]),
         {:ok, %{num_rows: rows}} <- repo.query("SELECT 1 FROM #{table} WHERE #{column} IS NOT NULL LIMIT 1", []) do
      if rows > 0, do: :values
    else
      {:ok, %{rows: [[false]]}} -> nil
      {:error, _} -> {:error, :unavailable}
    end
  end

  # The repo that takes this resource's writes.
  defp repo_of(%{resource: resource}), do: AshPostgres.DataLayer.Info.repo(resource, :mutate)

  defp column_holds_value?(%{resource: resource, table: table, column: column} = descriptor) do
    with repo when not is_nil(repo) <- repo_of(descriptor),
         true <- started?(repo),
         {:ok, source} <- source(resource, table),
         {:ok, column} <- identifier(column),
         {:ok, %{num_rows: rows}} <- repo.query("SELECT 1 FROM #{source} WHERE #{column} IS NOT NULL LIMIT 1", []) do
      rows > 0
    else
      nil -> false
      false -> {:error, :unavailable}
      {:error, _} -> {:error, :unavailable}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] -> {:error, :unavailable}
  end

  # A repo that is not running cannot answer: `{:error, :unavailable}`, not a raise from inside the query.
  defp started?(repo) do
    case repo.get_dynamic_repo() do
      pid when is_pid(pid) -> Process.alive?(pid)
      name when is_atom(name) -> Process.whereis(name) != nil
    end
  end

  # The table, qualified by the resource's schema when it has one. Each part is a plain snake_case token or the
  # column is not read (and the answer is "unavailable").
  defp source(resource, table) do
    with {:ok, table} <- identifier(table) do
      case AshPostgres.DataLayer.Info.schema(resource) do
        nil -> {:ok, table}
        schema -> with {:ok, schema} <- identifier(schema), do: {:ok, "#{schema}.#{table}"}
      end
    end
  end

  defp identifier(name) do
    str = to_string(name)
    if Regex.match?(~r/\A[a-z_][a-z0-9_]*\z/, str), do: {:ok, str}, else: {:error, :unavailable}
  end
end
