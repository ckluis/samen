defmodule Samen.Kms.StoreHealth do
  @moduledoc false
  # Whether the managed key store (`Samen.Kms.DatabaseBacked`, ADR-057) can be vouched for, read only: its tables are there, the
  # master keys it is given are the ones its keys are wrapped under, and an empty store is not standing where a full one belongs.
  #
  # `check/1` names the first thing that is wrong, as a cause with what a message needs to say about it, and `message/2` says it to
  # an operator: what is wrong, and what puts it right. No answer and no message carries a key, or a part of one.

  alias Samen.Kms.{DatabaseBacked, StoreSchema, Wrapper}

  # `Samen.Kms.reserved_subject?/1` as a pattern of the database: keys the app has for itself, not a person's
  @own_keys "^(sys:(bidx|store)$|flt:subject:)"

  @doc false
  def own_keys, do: @own_keys

  @type finding :: {atom(), map()}

  @doc "`:ok`, or `{:error, {cause, details}}` for the first thing that is wrong. Raises when the database does not answer."
  @spec check(Ecto.Repo.t()) :: :ok | {:error, finding()}
  def check(repo) do
    with {:ok, held} <- held(),
         :ok <- tables(repo),
         :ok <- no_version_missing(repo, held),
         :ok <- none_retired(repo, held),
         :ok <- versions_open(repo, held),
         do: store_key(repo)
  end

  defp held do
    with {:error, cause} <- Wrapper.configured().versions(), do: {:error, {cause, %{}}}
  end

  defp tables(repo), do: if(StoreSchema.installed(repo) >= StoreSchema.current_version(), do: :ok, else: {:error, {:tables_missing, %{}}})

  defp no_version_missing(repo, held) do
    missing =
      "SELECT kms_version, kms_check_value, count(*) FILTER (WHERE kms_subject_id !~ $2), count(*) FROM kms_subject_key JOIN kms_key_version USING (kms_version) " <>
        "WHERE kms_state = 'active' AND NOT kms_version = ANY($1) GROUP BY 1, 2 ORDER BY 1 LIMIT 1"

    case repo.query!(missing, [held, @own_keys], log: false, telemetry_event: nil).rows do
      [] -> :ok
      [[version, check, people, keys]] -> {:error, {:master_key_version_missing, %{version: version, kept_by: Wrapper.kept_by(version, check), people: people, own: keys - people}}}
    end
  end

  # Every master key that is held and recorded opens the check value recorded under its name.
  defp versions_open(repo, held) do
    recorded = repo.query!("SELECT kms_version FROM kms_key_version WHERE kms_version = ANY($1) ORDER BY kms_version", [held]).rows

    Enum.find_value(recorded, :ok, fn [version] ->
      case DatabaseBacked.known_version(repo, version) do
        :ok -> nil
        {:error, cause} -> {:error, {cause, %{version: version}}}
      end
    end)
  end

  defp none_retired(repo, held) do
    retired = "SELECT kms_version, kms_retired_at FROM kms_key_version WHERE kms_retired_at IS NOT NULL AND kms_version = ANY($1) ORDER BY kms_version LIMIT 1"

    case repo.query!(retired, [held]).rows do
      [] -> :ok
      [[version, at]] -> {:error, {:master_key_retired, %{version: version, at: at}}}
    end
  end

  # The store's own key opens; without one the store is empty, which is right only where no data needs the keys of another store.
  defp store_key(repo) do
    exported = repo.query!("SELECT 1 FROM kms_subject_key WHERE kms_subject_id = 'sys:store' AND kms_state = 'exported'").num_rows
    if exported == 1, do: {:error, {:keys_exported, %{}}}, else: store_key_opens(repo)
  end

  defp store_key_opens(repo) do
    case DatabaseBacked.store_id() do
      {:ok, _id} -> :ok
      {:error, :store_missing} -> if DatabaseBacked.other_keys_needed?(repo), do: {:error, {:keys_missing, %{}}}, else: :ok
      {:error, _cause} -> {:error, {:store_key_unreadable, %{}}}
    end
  end

  @doc "The finding as text for an operator. A cause of the wrapper's is said in the wrapper's own words (`c:Samen.Kms.Wrapper.readiness/1`)."
  @spec message(finding(), keyword()) :: String.t()
  def message(finding, opts \\ [])

  def message({:vault_repo_missing, _}, _opts),
    do: "The managed key store has no database: set `config :samen_core, :vault_repo` to the app's repo."

  def message({:database_unreadable, _}, _opts),
    do: "The managed key store cannot be read: the database does not answer. Its log line names the cause."

  def message({:tables_missing, _}, _opts) do
    "The managed key store cannot be used: the tables of the managed key store are not in this database. Run the migration that " <>
      "calls Samen.Kms.StoreSchema.up/2. If this app's keys are in a key directory, configure that key store again " <>
      "(`config :samen_core, :kms_adapter, Samen.Kms.FileBacked`): the managed one does not hold them."
  end

  def message({:keys_missing, _}, _opts) do
    "The keys of this database are not here: the managed key store is empty and this database holds data whose keys are in " <>
      "another key store. No key was made. Configure the key store that holds them (`config :samen_core, :kms_adapter`), import " <>
      "the keys of a key directory (mix samen.kms.import), or restore a backup of this database that holds its keys."
  end

  def message({:keys_exported, _}, _opts) do
    "The keys of this database went back to the key directory (mix samen.kms.export). Configure that key store " <>
      "(`config :samen_core, :kms_adapter, Samen.Kms.FileBacked`), or import them again (mix samen.kms.import)."
  end

  def message({:master_key_version_missing, %{version: version} = found}, _opts) do
    "Some protected data cannot be read: the master key #{version} is not among the master keys of this app, and " <>
      "#{wrapped_under(found)} wrapped under it. No other key opens them. " <> put_back(found)
  end

  def message({:master_key_mismatch, %{version: version}}, _opts) do
    "The protected data cannot be read: the master key #{version} is not the one this database recorded under that name. It is " <>
      "another key, or the database is another app's. Put the right key back under #{version}#{given_in(version)}; a new key gets a new name."
  end

  def message({:master_key_retired, %{version: version, at: at}}, _opts) do
    "The master key #{version} was retired on #{at |> DateTime.to_date() |> Date.to_iso8601()} and is still among the master keys of this app. Retiring it " <>
      "said that every copy of it was destroyed. Remove it#{given_in(version)}, and destroy the copy it was taken from."
  end

  def message({:store_key_unreadable, _}, _opts) do
    "The managed key store cannot say which store it is: the key store's own key does not open, although the master keys are the " <>
      "recorded ones. The row was changed outside the app. Restore a backup of this database."
  end

  # the wrapper's cause, or one that has passed since it was found
  def message({cause, details}, opts) do
    case Wrapper.configured().readiness(opts) do
      {:error, _cause, message} -> message
      :ok -> if(details[:version], do: "The master key #{details.version} cannot be used. ", else: "") <> Wrapper.describe(cause)
    end
  end

  defp put_back(%{version: version, kept_by: :service}),
    do: "Name #{version} again among the keys of the key service that holds it. A key that is waiting there for its deletion can still be kept."

  defp put_back(%{version: version}), do: "Put #{version} back from the copy you keep outside the database (#{Samen.Kms.Keyring.variable()})."

  defp wrapped_under(%{people: 0, own: own}), do: "#{own} #{if own == 1, do: "key of the app itself is", else: "keys of the app itself are"}"
  defp wrapped_under(%{people: 1}), do: "the keys of 1 person are"
  defp wrapped_under(%{people: people}), do: "the keys of #{people} people are"

  # where the operator puts a master key: only the environment's keyring has a place this module can name
  defp given_in(version), do: if(Wrapper.Local in Wrapper.in_use() and Wrapper.kept_by(version) == :people, do: " (#{Samen.Kms.Keyring.variable()})", else: "")
end
