defmodule Samen.Kms.Export do
  @moduledoc """
  The way back from the managed key store to the key directory the keys were imported from (ADR-057 §8). A server command,
  `mix samen.kms.export`, run while the app is stopped, until the import is closed.

  The keys made since the import are written to the directory, and everybody erased since is erased in it, with the date and the id
  of the erasure. Then the whole directory is read again and compared with the table, key by key. Only then the rows of the table
  become `exported`, without their wrapped keys, and the database is bound to the directory again.

  Files do not roll back. A run that stops after writing some leaves the managed store in use as it was, with the import still
  open; the next run writes what is missing.

  **What it does not reach:** the backups of the database made while the managed store was in use hold the wrapped keys until they
  expire.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Kms.{Binding, DatabaseBacked, Fingerprint, KeyFolder, Move, SubjectKeyRow}

  @quiet [log: false, telemetry_event: nil]

  @doc "What the way back to `dir` would write, read only: `{:ok, %{keys: n, erased: n, changes: [..]}}`. Every key is opened."
  @spec plan(Ecto.Repo.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def plan(repo, dir) do
    with {:ok, folder, rows} <- ready(repo, dir), :ok <- same_keys(folder, rows, MapSet.new(new_keys(folder, rows))) do
      {:ok, summary(folder, rows)}
    end
  end

  defp summary(folder, rows) do
    {keys, erased} = {new_keys(folder, rows), newly_erased(folder, rows)}
    %{keys: length(keys), erased: length(erased), changes: Enum.map(keys, &("key " <> &1)) ++ Enum.map(erased, &("erased " <> &1))}
  end

  defp new_keys(folder, rows), do: for({id, "active"} <- rows, not MapSet.member?(folder.keys, id), do: id)
  # a person who is erased here and has a key file there, or no record
  defp newly_erased(folder, rows), do: for({id, "shredded"} <- rows, not is_map_key(folder.erased, id), do: id)

  @doc "Move the keys back to `dir` (`nil`: the directory of the import). `consent` is the `{count, digest}` a plan printed."
  @spec run!(Ecto.Repo.t(), String.t() | nil, {integer(), String.t()}, keyword()) :: {:ok, map()} | {:error, term()}
  def run!(repo, dir, consent, opts \\ []) do
    Move.alone(repo, fn ->
      with {:ok, folder, rows} <- ready(repo, dir),
           todo = summary(folder, rows),
           :ok <- Move.agreed(consent, todo.changes),
           # nothing is written beside a key that does not open
           :ok <- same_keys(folder, rows, MapSet.new(new_keys(folder, rows))),
           :ok <- write(repo, folder, rows),
           _ = Keyword.get(opts, :after_files, fn -> :ok end).(),
           {:ok, written} <- KeyFolder.open(folder.dir),
           :ok <- same_keys(written, rows, MapSet.new()),
           [] <- newly_erased(written, rows),
           {:ok, store_id} <- DatabaseBacked.store_id(),
           {_n, nil} = repo.update_all(from(k in SubjectKeyRow, where: k.state == "active"), [set: [state: "exported", wrapped_key: nil]], @quiet),
           :ok <- Binding.rebind(repo, store_id, folder.store_id),
           :ok <- Move.note(repo, %{"returned_at" => Move.now()}),
           :ok <- Move.audit(repo, "keys_exported", "keys=#{todo.keys} erased=#{todo.erased}") do
        {:ok, Map.delete(todo, :changes)}
      else
        {:error, _} = error -> error
        not_erased -> {:error, {:damaged, Enum.sort(not_erased)}}
      end
    end)
  end

  # ---- the conditions --------------------------------------------------------------------------------------------------------

  defp ready(repo, dir) do
    with :ok <- Move.managed(),
         :ok <- with({:error, cause} <- DatabaseBacked.store_status(), do: {:error, {:store_not_healthy, cause}}),
         :ok <- if(match?({:changed, _}, Fingerprint.state(repo)), do: {:error, :restored}, else: :ok),
         record = Move.record(repo),
         :open <- Move.state(record),
         {:ok, folder} <- KeyFolder.open(dir || record["dir"]),
         :ok <- if(folder.store_id == record["from"], do: :ok, else: {:error, {:other_folder, record["from"], folder.store_id}}),
         rows = Move.rows(repo),
         :ok <- untouched(folder, rows) do
      {:ok, folder, rows}
    else
      state when is_atom(state) -> {:error, {:no_open_import, state}}
      error -> error
    end
  end

  # nobody used the directory since the import: it knows no person the table does not know, and none it erased is live here
  defp untouched(folder, rows) do
    strangers = for id <- Enum.concat(folder.keys, Map.keys(folder.erased)), not is_map_key(rows, id), do: id
    erased_there = for {id, _} <- folder.erased, rows[id] == "active", do: id
    if strangers ++ erased_there == [], do: :ok, else: {:error, {:folder_changed, Enum.sort(strangers ++ erased_there)}}
  end

  # every live key opens here and is, but for `new`, the same key in the directory
  defp same_keys(folder, rows, new) do
    different =
      for {id, "active"} <- rows,
          key = DatabaseBacked.unwrap(id),
          not match?({:ok, _}, key) or (not MapSet.member?(new, id) and KeyFolder.key(folder, id) != key),
          do: id

    if different == [], do: :ok, else: {:error, {:damaged, Enum.sort(different)}}
  end

  # ---- the files ---------------------------------------------------------------------------------------------------------------

  defp write(repo, folder, rows) do
    keys = fn id -> with {:ok, dek} <- DatabaseBacked.unwrap(id), do: KeyFolder.put_key(folder, id, dek) end

    erase = fn id ->
      {at, attestation} = repo.one!(from(k in SubjectKeyRow, where: k.subject_id == ^id, select: {k.destroyed_at, k.attestation_id}), @quiet)
      KeyFolder.erase(folder, id, at, attestation)
    end

    with :ok <- each(new_keys(folder, rows), keys), do: each(newly_erased(folder, rows), erase)
  end

  defp each(ids, fun) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case fun.(id) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:not_written, reason}}}
      end
    end)
  end
end
