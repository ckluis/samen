defmodule Samen.Kms.Fingerprint do
  @moduledoc false
  # Whether this database is the one the managed key store last recorded, or a restored one (ADR-057).
  #
  # A restored database holds the keys of the people erased since its backup was taken, and nothing in it says so. The store
  # therefore records which database it is in, in the one row of `kms_store_state`:
  #
  #   * `system`: the identifier Postgres gives a cluster when it is made (`pg_control_system()`);
  #   * `timeline`: the number a cluster counts up when it is restored to a point in time, or when a replica takes over (the first
  #     part of the name of the write-ahead log file in use);
  #   * `database`: the id of the database in its cluster, another one for a dump that was loaded into a new database.
  #
  # `state/1` compares the record with the database it is read from. The app compares when it starts and once a minute
  # (`refresh/1`, run by `Samen.Kms.Binding.Refresher`; `read/0` is the cached answer `/readyz` shows).
  #
  # ## What it cannot see
  #
  # A disk snapshot put back in place and a dump loaded into the same database change none of the three. Nor can a value be
  # compared that the role of the app may not read; `state/1` then answers `:not_available`, never that all is well. So
  # `kms.after_restore` belongs after EVERY restore, detected or not.
  #
  # The record is written by the first start on a database (`record_first/1`) and by a completed `kms.after_restore` (`record/2`).

  require Logger

  alias Samen.Kms

  @names ["system", "timeline", "database"]
  @queries %{
    "system" => "SELECT system_identifier::text FROM pg_control_system()",
    "timeline" => "SELECT left(pg_walfile_name(pg_current_wal_lsn()), 8)",
    "database" => "SELECT oid::text FROM pg_database WHERE datname = current_database()"
  }

  @cache {__MODULE__, :state}
  @deadline_ms 2_000

  @typedoc "The values by name; one that cannot be read here is not in it."
  @type t :: %{String.t() => String.t()}

  @typedoc "`{:changed, names}`: these values differ. `{:not_available, names}`: none differs, and these could not be compared."
  @type state :: :same | :not_recorded | {:changed, [String.t()]} | {:not_available, [String.t()]}

  # ---- reading and comparing ----------------------------------------------------------------------------------------------

  @doc "The values of the database `repo` is connected to. Raises when it does not answer."
  @spec current(Ecto.Repo.t()) :: t()
  def current(repo) do
    for name <- @names, {:ok, value} <- [value(repo, name)], into: %{}, do: {name, value}
  end

  defp value(repo, name) do
    case repo.query(@queries[name]) do
      {:ok, %{rows: [[value]]}} -> {:ok, value}
      # the role may not call the function, or this server does not have it
      {:error, %Postgrex.Error{}} -> {:error, :unavailable}
      {:error, error} -> raise error
    end
  end

  @doc "The database `repo` is connected to against the one on record. Raises when it does not answer."
  @spec state(Ecto.Repo.t()) :: state()
  def state(repo) do
    case recorded(repo) do
      nil -> :not_recorded
      recorded -> compare(recorded, current(repo))
    end
  end

  @doc false
  @spec compare(t(), t()) :: state()
  def compare(recorded, current) do
    pairs = for name <- @names, do: {name, recorded[name], current[name]}
    changed = for {name, was, is} <- pairs, was != nil and is != nil and was != is, do: name
    unknown = for {name, was, is} <- pairs, was == nil or is == nil, do: name

    case {changed, unknown} do
      {[], []} -> :same
      {[], _} -> {:not_available, unknown}
      _ -> {:changed, changed}
    end
  end

  defp recorded(repo) do
    rows = repo.query!("SELECT kms_fingerprint FROM kms_store_state WHERE kms_fingerprint IS NOT NULL").rows
    rows |> List.flatten() |> List.first()
  end

  # ---- the record -----------------------------------------------------------------------------------------------------------

  @doc """
  The state of the database an app starts on: a database without a record is recorded first, and so is a value that could not be
  read before. A database that is not the one on record is left as it is.
  """
  @spec at_start(Ecto.Repo.t()) :: state()
  def at_start(repo) do
    case state(repo) do
      nothing_differs when nothing_differs == :not_recorded or elem(nothing_differs, 0) == :not_available ->
        record_first(repo)
        state(repo)

      state ->
        state
    end
  end

  @doc """
  Record the database when nothing is on record, and add a value that could not be read when it was recorded. A value on record is
  never replaced here.
  """
  @spec record_first(Ecto.Repo.t()) :: :ok
  def record_first(repo) do
    known = current(repo)

    repo.query!(
      "INSERT INTO kms_store_state (kms_id, kms_fingerprint, kms_fingerprint_at) VALUES (1, $1, now()) ON CONFLICT (kms_id) DO UPDATE " <>
        "SET kms_fingerprint = EXCLUDED.kms_fingerprint || coalesce(kms_store_state.kms_fingerprint, '{}'::jsonb), kms_fingerprint_at = now(), kms_updated_at = now() " <>
        "WHERE NOT coalesce(kms_store_state.kms_fingerprint, '{}'::jsonb) ?& $2",
      [known, Map.keys(known)]
    )

    :ok
  end

  @doc "Record the database as the one in use, with what was done about the restore (`run`: no subject id and no free text)."
  @spec record(Ecto.Repo.t(), map()) :: :ok
  def record(repo, run) do
    repo.query!(
      "INSERT INTO kms_store_state (kms_id, kms_fingerprint, kms_fingerprint_at, kms_restore) VALUES (1, $1, now(), $2) ON CONFLICT (kms_id) DO UPDATE " <>
        "SET kms_fingerprint = EXCLUDED.kms_fingerprint, kms_fingerprint_at = now(), kms_restore = EXCLUDED.kms_restore, kms_updated_at = now()",
      [current(repo), run]
    )

    :ok
  end

  # ---- in words --------------------------------------------------------------------------------------------------------------

  @doc "The state as one line."
  @spec describe(state() | :failed) :: String.t()
  def describe(:same), do: "this database is the one on record"
  def describe(:not_recorded), do: "no database is on record yet: the next start of the app records this one"

  def describe({:changed, names}) do
    "this database is not the one on record (#{Enum.map_join(names, ", ", &word/1)}): it was restored from a backup, moved, or a replica " <>
      "took over. People erased since then can be readable again until their erasures are applied: run the command kms.after_restore"
  end

  def describe({:not_available, names}) do
    "restore detection is not available: #{Enum.map_join(names, ", ", &word/1)} cannot be read or was not on record. Run the command " <>
      "kms.after_restore after every restore"
  end

  def describe(:failed), do: "whether this database was restored could not be read"

  defp word("system"), do: "the identifier of the cluster"
  defp word("timeline"), do: "its timeline"
  defp word("database"), do: "the id of the database"

  # ---- the state a node holds ------------------------------------------------------------------------------------------------

  @doc "The state this node read last, or `nil` for a key store that has none (`c:Samen.Kms.restore_state/0`) or before the first read. Never queries."
  @spec read() :: state() | :failed | nil
  def read, do: :persistent_term.get(@cache, nil)

  @doc """
  Read the state of the configured key store again, in a task with a deadline, and hold it. A state that says something new is
  logged once. For a store without the callback nothing is read and nothing is held.
  """
  @spec refresh(keyword()) :: state() | :failed | nil
  def refresh(opts \\ []) do
    adapter = Kms.adapter()

    if Kms.answers?(adapter, :restore_state, 0) do
      task = Task.async(fn -> adapter.restore_state() end)
      # a read that is late is a failed one; the task is ended with it
      hold(answer(Task.yield(task, Keyword.get(opts, :deadline_ms, @deadline_ms)) || Task.shutdown(task, :brutal_kill)))
    else
      hold(nil)
    end
  end

  defp answer({:ok, state}), do: state
  defp answer(_late), do: :failed

  @doc "Hold `state` as what this node knows, and log it when it is new and says that something is wrong or unknown."
  @spec hold(state() | :failed | nil) :: state() | :failed | nil
  def hold(state) do
    # a `:persistent_term.put` costs every process a garbage collection, so it runs only for another state
    if read() != state do
      :persistent_term.put(@cache, state)

      case state do
        {:changed, _} -> Logger.error("[Samen.Kms] " <> describe(state))
        {:not_available, _} -> Logger.warning("[Samen.Kms] " <> describe(state))
        _ -> :ok
      end
    end

    state
  end
end
