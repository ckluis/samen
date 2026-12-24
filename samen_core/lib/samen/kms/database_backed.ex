defmodule Samen.Kms.DatabaseBacked do
  @moduledoc """
  The managed key store (ADR-057): a `Samen.Kms` adapter that keeps each subject's key, wrapped, in the app's own database, and
  no master key anywhere in it. The master keys are the wrapper's (`Samen.Kms.Wrapper`, by default the environment's keyring).

  **A production build refuses this adapter** (`prod_readiness/1`). The master key is changed by `Samen.Kms.Rotation`.

  ## What erasing means here

  `shred/1` clears the wrapped key and records the tombstone in one `UPDATE`. From its commit the app cannot open the key. A
  database backup made before it still holds the wrapped key, so `backups_disabled?/0` is `false` in every environment, and
  after a backup is restored the erasures made since are applied again (`Samen.Kms.AfterRestore`). ADR-057 §2.

  ## The database

  The repo is the one the binding reads, `config :samen_core, :vault_repo`, and no other key stands in for it: a store in a
  database the binding does not ask about would be a store nothing is compared with. The tables are
  `Samen.Kms.StoreSchema`'s.

  Every statement runs in the caller's transaction when there is one. A key is inserted or, when another writer was first, read:
  two first writers for one subject end with one key, and a rolled-back creation leaves none. An erasure is final when its
  transaction commits; `Samen.Erasure` runs it outside any.

  ## The first key

  The store's own key, `sys:store`, is made with the first key of the database. `store_id/1` is an HMAC under it, so the
  identity stays the same when the master key changes and cannot be computed without one. An empty store beside a database that
  is bound to a key store, or whose vault holds live rows, makes no key: the keys of that data are somewhere else.

  The first key under a master key version records a check value for the version. Every later creation opens it first, so a
  different master key under a known name makes no key.

  ## What an answer rests on

  Whether a subject has a key, and whether it was destroyed, is what its row says: `attest/1`, `shred/1`,
  `key_material_present?/1` and the lists need no master key. `unwrap/1`, `generate_subject_key/1`, `store_id/1` and
  `pseudonym/2` do, and answer `{:error, :unavailable}` without it. A database that cannot answer, a missing table and an aborted
  transaction are `{:error, :unavailable}` everywhere, and `key_material_present?/1` is then `true`.

  The keys of an app that ran on the file store come in with `Samen.Kms.Import` and go back with `Samen.Kms.Export`. A row in state
  `exported` names a key that went back. This store cannot say what became of it, so it
  answers `:unavailable` for it.

  ## Starting an app on it

  An app whose keys cannot be opened does not start (`start_check/1`, in every environment): a keyring that cannot be read, a
  master key that is missing, is another one than the recorded or is retired, a store without its tables, and an empty store
  beside data whose keys are elsewhere. `Samen.Kms.StoreHealth` says which it is and what puts it right.

  A database that is not the one the store last recorded was restored, moved or taken over by a replica, and may hold the keys of
  people erased since. A production start is refused until `kms.after_restore` has run; elsewhere the log says it.
  `Samen.Kms.Fingerprint` says what is compared and what cannot be seen.

  No statement that carries or returns a wrapped key is logged or sent to telemetry.
  """

  @behaviour Samen.Kms

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms
  alias Samen.Kms.{Binding, Crypto, Fingerprint, StoreHealth, SubjectKeyRow, Wrapper}
  alias Samen.Vault.VaultRow

  @store_subject "sys:store"
  @store_id_label "samen:kms:managed-store-id:v1"

  # What a version's check value holds, wrapped: a constant, so that opening it proves the master key and reveals nothing.
  @check_subject "sys:check"
  @check_constant :crypto.hash(:sha256, "samen: the check value of a master key version")

  @quiet [log: false, telemetry_event: nil]

  @doc "Production readiness, asked before the database starts: the wrapper's own, and then a production build refuses this adapter."
  @spec prod_readiness(keyword()) :: {:error, atom(), String.t()}
  def prod_readiness(opts \\ []) do
    with :ok <- Wrapper.configured().readiness(opts) do
      {:error, :not_released, "Samen.Kms.DatabaseBacked is not released for production: generated apps, their release and the restore drills do not cover it yet."}
    end
  end

  @impl true
  def store_words do
    %{
      noun: "managed key store",
      backed_up: "the database",
      check: "check `config :samen_core, :kms_adapter`",
      remedy: "configure the key store this database was bound to (`config :samen_core, :kms_adapter`); no command binds a database to another key store, except the import of its keys and the way back",
      no_other_source: "the key store was restored with the database: an erasure made after the backup is not in it and is not found",
      copy_without_key: "it holds no wrapped key of this person",
      shred_rolls_back?: true
    }
  end

  # ---- making and opening a key --------------------------------------------------------------------------------------------

  @impl true
  def generate_subject_key(subject_id) do
    with_repo(subject_id, &not_written/1, fn repo ->
      with {:error, :absent} <- wrapped(repo, subject_id),
           :ok <- started(repo) do
        insert(repo, subject_id)
      end
    end)
  end

  @impl true
  def unwrap(subject_id) do
    with_repo(subject_id, &unavailable/1, &open(&1, subject_id))
  end

  defp open(repo, subject_id) do
    case row(repo, subject_id) do
      %SubjectKeyRow{state: "active"} = row ->
        case Wrapper.configured().unwrap(subject_id, row.version, row.wrapped_key) do
          {:ok, dek} -> {:ok, dek}
          {:error, :decrypt_failed} -> {:error, :decrypt_failed}
          {:error, cause} -> unavailable(cause)
        end

      other ->
        no_key(other)
    end
  end

  # the stored key, still wrapped
  defp wrapped(repo, subject_id) do
    case row(repo, subject_id) do
      %SubjectKeyRow{state: "active", wrapped_key: wrapped} -> {:ok, wrapped}
      other -> no_key(other)
    end
  end

  defp no_key(nil), do: {:error, :absent}
  defp no_key(%SubjectKeyRow{state: "shredded"}), do: {:error, :shredded}
  defp no_key(%SubjectKeyRow{state: "exported"}), do: unavailable(:key_exported)

  # Insert, and answer with the row that is there: this writer's, or the one of a writer that committed first.
  defp insert(repo, subject_id) do
    with {:ok, version, wrapped} <- Wrapper.configured().wrap(subject_id, Crypto.generate_dek()),
         :ok <- known_version(repo, version) do
      key = %{subject_id: subject_id, state: "active", wrapped_key: wrapped, version: version, first_version: version}
      repo.insert_all(SubjectKeyRow, [key], [on_conflict: :nothing] ++ @quiet)
      wrapped(repo, subject_id)
    else
      {:error, cause} -> not_written(cause)
    end
  end

  @doc false
  # `:ok` when the wrapper's key named `version` is the one the store recorded (or records now, at the first key under it)
  def known_version(repo, version) do
    with {:ok, check} <- check_value(repo, version) || record_version(repo, version),
         {:ok, @check_constant} <- Wrapper.configured().unwrap(@check_subject, version, check) do
      :ok
    else
      {:error, :decrypt_failed} -> {:error, :master_key_mismatch}
      {:error, cause} -> {:error, cause}
      # the current version changed between two calls
      _other_version -> {:error, :master_key_changed}
    end
  end

  defp check_value(repo, version) do
    case repo.query!("SELECT kms_check_value, kms_retired_at IS NOT NULL FROM kms_key_version WHERE kms_version = $1", [version], @quiet).rows do
      [[check, false]] -> {:ok, check}
      # no key is made under it, and the database refuses one as well
      [[_check, true]] -> {:error, :master_key_retired}
      [] -> nil
    end
  end

  @doc false
  # `:ok` when `copy`, the copy of `version` that a person keeps, opens the check value recorded for it
  def copy_opens(repo, version, copy) do
    with {:ok, check} <- check_value(repo, version) || {:error, :unknown_version},
         {:ok, @check_constant} <- Wrapper.configured().unwrap_with_copy(copy, @check_subject, version, check),
         do: :ok
  end

  defp record_version(repo, version) do
    with {:ok, ^version, check} <- Wrapper.configured().wrap(@check_subject, @check_constant) do
      repo.query!("INSERT INTO kms_key_version (kms_version, kms_check_value) VALUES ($1, $2) ON CONFLICT DO NOTHING", [version, check], @quiet)
      check_value(repo, version)
    end
  end

  # The store starts with its own key, and only in a database that has no use for the keys of another store.
  defp started(repo) do
    cond do
      row(repo, @store_subject) != nil -> :ok
      other_keys_needed?(repo) -> not_written(:keys_missing)
      true -> with {:ok, _wrapped} <- insert(repo, @store_subject), do: :ok
    end
  end

  @doc false
  # whether this database holds data whose keys only another store can have, seen from an empty store
  def other_keys_needed?(repo), do: bound?(repo) or repo.exists?(from(v in VaultRow, where: v.state == "active"))

  # `to_regclass` answers instead of failing: a failed statement would abort the caller's transaction
  defp bound?(repo) do
    match?(%{rows: [[true]]}, repo.query!("SELECT to_regclass($1) IS NOT NULL", [Binding.table()])) and
      repo.query!("SELECT 1 FROM kms_store_binding").num_rows > 0
  end

  # ---- destroying a key, and what is on record -----------------------------------------------------------------------------

  @impl true
  def shred(subject_id) do
    with_repo(subject_id, &not_written/1, fn repo ->
      repo.update_all(
        from(k in SubjectKeyRow, where: k.subject_id == ^subject_id and k.state == "active"),
        [set: [state: "shredded", wrapped_key: nil, destroyed_at: DateTime.utc_now(), attestation_id: attestation_id()]],
        @quiet
      )

      case row(repo, subject_id) do
        %SubjectKeyRow{state: "shredded", wrapped_key: nil} = row -> {:ok, attestation(subject_id, row)}
        %SubjectKeyRow{state: "active"} -> {:error, :key_material_not_destroyed}
        other -> no_key(other)
      end
    end)
  end

  defp attestation_id, do: "db-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @impl true
  def attest(subject_id) do
    with_repo(subject_id, &unavailable/1, fn repo ->
      case row(repo, subject_id) do
        %SubjectKeyRow{state: "exported"} -> unavailable(:key_exported)
        row -> {:ok, attestation(subject_id, row)}
      end
    end)
  end

  defp attestation(subject_id, row) do
    %{
      subject_id: subject_id,
      state: state(row),
      destroyed_at: row && row.destroyed_at,
      attestation_id: row && row.attestation_id,
      km_version: if(state(row) == :active, do: row.version),
      checked_at: DateTime.utc_now()
    }
  end

  defp state(nil), do: :absent
  defp state(%SubjectKeyRow{state: "active"}), do: :active
  defp state(%SubjectKeyRow{state: "shredded"}), do: :shredded

  @impl true
  def key_material_present?(subject_id) do
    # an id that is no subject, a key in another store, a database that cannot answer: not proven destroyed
    not match?({:ok, %{state: state}} when state != :active, attest(subject_id))
  end

  @impl true
  def list_active_subjects, do: list("active")

  @impl true
  def list_shredded_subjects, do: list("shredded")

  defp list(state) do
    answer(&unavailable/1, fn repo -> {:ok, repo.all(from(k in SubjectKeyRow, where: k.state == ^state, order_by: k.subject_id, select: k.subject_id))} end)
  end

  @impl true
  def backups_disabled?, do: false

  @impl true
  def pseudonym(subject_id, target_subject_id) do
    with {:ok, dek} <- unwrap(subject_id), do: {:ok, Crypto.pseudonym(dek, target_subject_id)}
  end

  @impl true
  def key_in_copy(repo, subject_id) do
    # a copy made before the app had the tables holds no key; `to_regclass` says so without a failed statement
    if repo.query!("SELECT to_regclass('kms_subject_key') IS NOT NULL").rows == [[true]],
      do: {:ok, repo.exists?(from(k in SubjectKeyRow, where: k.subject_id == ^subject_id and not is_nil(k.wrapped_key)), @quiet)},
      else: {:ok, false}
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] -> unavailable(e)
  end

  @impl true
  def copy_outside(%{destroyed_at: destroyed_at}), do: answer(&unavailable/1, &Samen.Kms.Move.copy_outside(&1, destroyed_at))

  # ---- the store itself ------------------------------------------------------------------------------------------------------

  @impl true
  def store_id, do: store_id([])

  @doc """
  The identity of the store (`c:Samen.Kms.store_id/0`): an HMAC under its own random key. A store that has made no key yet has
  none: `{:error, :store_missing}`, or, with `create?: true`, the store starts as its first key would start it.
  """
  @spec store_id(keyword()) :: {:ok, String.t()} | {:error, term()}
  def store_id(opts) do
    answer(&unavailable/1, fn repo ->
      with :ok <- if(opts[:create?], do: started(repo), else: :ok),
           {:ok, key} <- open(repo, @store_subject) do
        {:ok, :hmac |> :crypto.mac(:sha256, key, @store_id_label) |> Base.encode16(case: :lower)}
      else
        {:error, :absent} -> {:error, :store_missing}
        error -> error
      end
    end)
  end

  @doc """
  Whether the store can be vouched for (`c:Samen.Kms.store_status/0`), read only: `:ok`, or

    * `:vault_repo_missing`: there is no `:vault_repo`;
    * the wrapper's own cause, such as `:master_keys_missing`;
    * `:tables_missing`: the delegate migration of `Samen.Kms.StoreSchema` has not run;
    * `:master_key_version_missing`: subjects have keys under a version the wrapper does not hold;
    * `:master_key_mismatch`: a master key is not the one recorded under its name;
    * `:master_key_retired`: a retired master key is still held;
    * `:keys_exported`: the keys went back to the key directory;
    * `:store_key_unreadable`: the store's own key does not open;
    * `:keys_missing`: the store is empty and the database holds data whose keys are somewhere else;
    * `:database_unreadable`: the database does not answer.

  `Samen.Kms.StoreHealth` holds the checks.
  """
  @impl true
  def store_status, do: with({:error, {cause, _details}} <- health(), do: {:error, cause})

  @doc """
  What an app asks before it starts on this store (`c:Samen.Kms.start_check/1`): `:ok`, or the first finding of
  `Samen.Kms.StoreHealth` and the text for the operator. In production it is also `:restored` for a database that is not the one on
  record. The first start on a database records it.
  """
  @impl true
  def start_check(opts) do
    with :ok <- health(), {:ok, state} <- found(&{:ok, &1 |> Fingerprint.at_start() |> Fingerprint.hold()}) do
      if match?({:changed, _}, state) and Kms.prod?(Keyword.get(opts, :env_reader, &Mix.env/0)),
        do: {:error, :restored, restored_text(state)},
        else: :ok
    else
      {:error, {cause, _} = finding} -> {:error, cause, StoreHealth.message(finding, opts)}
    end
  end

  defp restored_text(state) do
    Fingerprint.describe(state) <>
      ", with the database that was in use before or an erasure list. When nothing was lost, say so to it with a reason " <>
      "(--no-other-source --reason TEXT). The app starts after that."
  end

  defp health, do: found(&StoreHealth.check/1)

  # `fun` over the repo, or the finding that there is none or that it does not answer
  defp found(fun) do
    case repo() do
      {:ok, repo} -> fun.(repo)
      {:error, cause} -> {:error, {cause, %{}}}
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] ->
      report(e)
      {:error, {:database_unreadable, %{}}}
  end

  @impl true
  def restore_state do
    with {:error, _finding} <- found(&Fingerprint.state/1), do: :failed
  end

  @impl true
  def restore_settled(run), do: answer(&not_written/1, &Fingerprint.record(&1, run))

  # ---- the database ----------------------------------------------------------------------------------------------------------

  defp row(repo, subject_id), do: repo.one(from(k in SubjectKeyRow, where: k.subject_id == ^subject_id), @quiet)

  defp with_repo(subject_id, failed, fun) do
    with :ok <- Kms.check_subject(subject_id), do: answer(failed, fun)
  end

  # `failed` reports what did not happen, a read (`unavailable/1`) or a write (`not_written/1`); the caller gets the same answer
  defp answer(failed, fun) do
    case repo() do
      {:ok, repo} -> fun.(repo)
      {:error, cause} -> failed.(cause)
    end
  rescue
    # a repo that is not running raises a RuntimeError
    e in [Postgrex.Error, DBConnection.ConnectionError, RuntimeError] -> failed.(e)
  end

  defp repo do
    case Application.get_env(:samen_core, :vault_repo) do
      nil -> {:error, :vault_repo_missing}
      repo -> {:ok, repo}
    end
  end

  defp unavailable(cause) do
    report(cause)
    {:error, :unavailable}
  end

  defp not_written(cause) do
    Samen.Observability.Failure.report_write(:kms_managed_store_write, nil, cause)
    {:error, :unavailable}
  end

  # the name of the cause, never a value (a driver error can quote a row)
  defp report(cause), do: Samen.Observability.Failure.report(:kms_managed_store, nil, cause)
end
