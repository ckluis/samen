defmodule Samen.Kms.Import do
  @moduledoc """
  Move the keys of an app from its key directory (`Samen.Kms.FileBacked`) into the managed key store (`Samen.Kms.DatabaseBacked`), and
  close the import when the directory is destroyed (ADR-057 §8). A server command, `mix samen.kms.import`, run while the app is stopped.

  In one transaction every key is opened with the directory's `master.key`, wrapped under the current master key, read back from the
  table, opened and compared with the key in the directory; the erasures are copied with their dates and ids; the binding of the
  database changes from the one store to the other (`Samen.Kms.Binding.rebind/3`); and the audit event is written. Anything that is
  not as it should be writes nothing. The directory is only read, and the keys stay the same, so every value and every sign-in index
  stays as it is.

  The database must be bound to the directory, so a directory of another app or an unfinished copy of another store is refused, and
  every person with live data must have a key in it.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms.{Binding, Crypto, DatabaseBacked, KeyFolder, Move, SubjectKeyRow, Wrapper}
  alias Samen.Vault.VaultRow

  @page 500
  @quiet [log: false, telemetry_event: nil]

  @doc """
  What an import from `dir` would do, read only: `{:ok, %{keys: n, erased: n, changes: [..]}}`. Every key is opened. It needs no
  stopped app; what changes until the import is seen by the digest of `changes`.
  """
  @spec plan(Ecto.Repo.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(repo, dir, opts \\ []) do
    with {:ok, folder} <- ready(repo, dir, opts),
         [] <- Enum.filter(folder.keys, &(KeyFolder.key(folder, &1) == {:error, :damaged})) do
      {:ok, summary(folder)}
    else
      {:error, _} = error -> error
      damaged -> {:error, {:damaged, Enum.sort(damaged)}}
    end
  end

  defp summary(folder), do: %{keys: MapSet.size(folder.keys), erased: map_size(folder.erased), changes: changes(folder)}
  defp changes(folder), do: Enum.map(folder.keys, &("key " <> &1)) ++ Enum.map(folder.erased, fn {id, _} -> "erased " <> id end)

  @doc "Import from `dir`. `consent` is the `{count, digest}` a plan printed. `{:ok, %{keys: n, erased: n}}`, or an error with nothing changed."
  @spec run!(Ecto.Repo.t(), String.t(), {integer(), String.t()}, keyword()) :: {:ok, map()} | {:error, term()}
  def run!(repo, dir, consent, opts \\ []) do
    Move.alone(repo, fn ->
      with {:ok, folder} <- ready(repo, dir, opts),
           :ok <- Move.agreed(consent, changes(folder)),
           {:ok, version} <- current(repo),
           :ok <- write(repo, folder, version, opts),
           :ok <- compare(repo, folder),
           :ok <- Binding.depends_on(DatabaseBacked, opts),
           {:ok, store_id} <- DatabaseBacked.store_id(),
           :ok <- Binding.rebind(repo, folder.store_id, store_id),
           done = Map.delete(summary(folder), :changes),
           :ok <- Move.note(repo, %{"from" => folder.store_id, "dir" => dir, "at" => Move.now(), "keys" => done.keys, "erased" => done.erased}, new?: true),
           :ok <- Move.audit(repo, "keys_imported", "keys=#{done.keys} erased=#{done.erased}") do
        {:ok, done}
      end
    end)
  end

  # ---- the conditions --------------------------------------------------------------------------------------------------------

  defp ready(repo, dir, _opts) do
    with :ok <- Move.managed(),
         :ok <- empty(),
         {:ok, folder} <- KeyFolder.open(dir),
         :ok <- bound(repo, folder),
         :ok <- fits(Move.rows(repo), folder),
         :ok <- nobody_missing(repo, folder) do
      {:ok, folder}
    end
  end

  # an empty store beside data whose keys are elsewhere, or one whose keys went back to the directory
  defp empty do
    case DatabaseBacked.store_status() do
      {:error, cause} when cause in [:keys_missing, :keys_exported] -> :ok
      :ok -> {:error, :store_in_use}
      {:error, cause} -> {:error, {:store_not_healthy, cause}}
    end
  end

  defp bound(repo, folder) do
    case Binding.recorded(repo) do
      id when id == folder.store_id -> :ok
      :none -> {:error, :not_bound}
      id -> {:error, {:other_folder, id, folder.store_id}}
    end
  end

  # what an earlier import and way back left in the table
  defp fits(rows, folder) do
    back = for {id, "shredded"} <- rows, MapSet.member?(folder.keys, id), do: id
    gone = for {id, "exported"} <- rows, not MapSet.member?(folder.keys, id), not is_map_key(folder.erased, id), do: id

    cond do
      back != [] -> {:error, {:erased_here, Enum.sort(back)}}
      gone != [] -> {:error, {:not_in_folder, Enum.sort(gone)}}
      true -> :ok
    end
  end

  defp nobody_missing(repo, folder) do
    live = repo.all(from(v in VaultRow, where: v.state == "active", distinct: true, select: v.subject_id))

    case Enum.reject(live, &MapSet.member?(folder.keys, &1)) do
      [] -> :ok
      missing -> {:error, {:keys_lost, Enum.sort(missing)}}
    end
  end

  defp current(repo) do
    with {:ok, [version | _]} <- Wrapper.configured().versions(),
         :ok <- DatabaseBacked.known_version(repo, version) do
      {:ok, version}
    else
      {:error, cause} -> {:error, {:store_not_healthy, cause}}
    end
  end

  # ---- writing and comparing ---------------------------------------------------------------------------------------------------

  defp write(repo, folder, version, opts) do
    on_record = for {id, "shredded"} <- Move.rows(repo), into: MapSet.new(), do: id

    erased =
      for {id, tombstone} <- folder.erased, not MapSet.member?(on_record, id) do
        at = %{tombstone.destroyed_at | microsecond: {elem(tombstone.destroyed_at.microsecond, 0), 6}}
        %{subject_id: id, state: "shredded", wrapped_key: nil, version: version, first_version: version, destroyed_at: at, attestation_id: tombstone.attestation_id}
      end

    keys = Stream.map(folder.keys, &{&1, KeyFolder.key(folder, &1)})
    # the store gets a key of its own, as its first use gives it one
    own = [{Move.store_subject(), {:ok, Crypto.generate_dek()}}]

    with :ok <- insert_keys(repo, Stream.concat(own, keys), version) do
      erased |> Enum.chunk_every(@page) |> Enum.each(&insert(repo, &1))
      Keyword.get(opts, :after_write, fn -> :ok end).()
      :ok
    end
  end

  defp insert_keys(repo, keys, version) do
    keys
    |> Stream.chunk_every(@page)
    |> Enum.reduce_while(:ok, fn page, :ok ->
      wrapped = Enum.map(page, fn {id, key} -> {id, with({:ok, dek} <- key, do: Wrapper.configured().wrap(id, dek))} end)

      case Enum.reject(wrapped, &match?({_id, {:ok, ^version, _}}, &1)) do
        [] ->
          insert(repo, for({id, {:ok, _version, bytes}} <- wrapped, do: %{subject_id: id, state: "active", wrapped_key: bytes, version: version, first_version: version, destroyed_at: nil, attestation_id: nil}))
          {:cont, :ok}

        [{_id, {:error, :damaged}} | _] = failed ->
          {:halt, {:error, {:damaged, for({id, {:error, :damaged}} <- failed, do: id)}}}

        [{_id, {:error, cause}} | _] ->
          {:halt, {:error, {:store_not_healthy, cause}}}

        _another_version ->
          {:halt, {:error, {:store_not_healthy, :master_key_changed}}}
      end
    end)
  end

  # a row that an earlier way back left as `exported` takes the key again; its first version stays
  defp insert(repo, rows) do
    replace = {:replace, [:state, :wrapped_key, :version, :destroyed_at, :attestation_id]}
    repo.insert_all(SubjectKeyRow, rows, [on_conflict: replace, conflict_target: :subject_id] ++ @quiet)
  end

  # every key as the table has it now against the directory, and nothing more and nothing less
  defp compare(repo, folder) do
    rows = Move.rows(repo)
    different = Enum.filter(folder.keys, &(rows[&1] != "active" or DatabaseBacked.unwrap(&1) != KeyFolder.key(folder, &1)))
    active = Enum.count(rows, fn {_id, state} -> state == "active" end)
    not_erased = Enum.reject(Map.keys(folder.erased), &(rows[&1] == "shredded"))

    cond do
      different != [] or not_erased != [] -> {:error, {:damaged, Enum.sort(different ++ not_erased)}}
      active != MapSet.size(folder.keys) -> {:error, :store_in_use}
      true -> :ok
    end
  end

  # ---- closing the import ------------------------------------------------------------------------------------------------------

  @doc """
  Put on record that the key directory is destroyed; there is no way back from then on. Refused while the directory is still seen
  at the recorded path. Whether another copy of it exists cannot be checked.
  """
  @spec close!(Ecto.Repo.t()) :: :ok | {:error, term()}
  def close!(repo) do
    {:ok, answer} =
      repo.transaction(fn ->
        with :ok <- Move.managed(),
             record = Move.record(repo),
             :open <- Move.state(record),
             false <- File.exists?(Path.join(record["dir"], "master.key")) or File.exists?(Path.join(record["dir"], "subjects")),
             :ok <- Move.audit(repo, "key_import_closed", "keys=#{record["keys"]}") do
          Move.note(repo, %{"closed_at" => Move.now()})
        else
          true -> {:error, {:folder_there, Move.record(repo)["dir"]}}
          {:error, _} = error -> error
          state -> {:error, {:no_open_import, state}}
        end
      end)

    answer
  end
end
