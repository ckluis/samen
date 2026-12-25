defmodule Samen.Kms.KeyFolder do
  @moduledoc false
  # One key directory of the file store (`Samen.Kms.FileBacked`), named by its path, as the import into the managed key store reads
  # it (`Samen.Kms.Import`) and the way back writes it (`Samen.Kms.Export`). Neither goes through the configured adapter, which is the
  # managed store at that time.
  #
  # `open/1` reads the whole directory and answers only when every file of a subject is what it should be: a name that is no subject
  # id, a link, or a tombstone that does not decode is `{:error, {:damaged, names}}`. It writes nothing. A subject with a tombstone is
  # erased, also when its key file is still there.

  alias Samen.Kms
  alias Samen.Kms.{Crypto, FileBacked, KeyDir}

  @enforce_keys [:dir, :master, :store_id]
  @derive {Inspect, only: [:dir, :store_id]}
  defstruct [:dir, :master, :store_id, keys: MapSet.new(), erased: %{}]

  @type t :: %__MODULE__{
          dir: String.t(),
          master: binary(),
          store_id: String.t(),
          keys: MapSet.t(String.t()),
          erased: %{String.t() => %{destroyed_at: DateTime.t(), attestation_id: String.t()}}
        }

  @doc "Read the directory. The other errors are causes `Samen.Kms.describe_store_status/1` words."
  @spec open(String.t()) :: {:ok, t()} | {:error, atom() | {:damaged, [String.t()]}}
  def open(dir) do
    with {:ok, master} <- master(dir),
         {:ok, names} <- names(dir) do
      files = for name <- names, suffix <- [".dek", ".tombstone"], String.ends_with?(name, suffix), do: {String.replace_suffix(name, suffix, ""), suffix, name}
      erased = for {id, ".tombstone", _} <- files, into: %{}, do: {id, tombstone(path(dir, id, ".tombstone"))}
      damaged = for {id, suffix, name} <- files, not (Kms.valid_subject?(id) and regular?(path(dir, id, suffix))) or (suffix == ".tombstone" and erased[id] == :error), do: name

      if damaged == [] do
        keys = for {id, ".dek", _} <- files, not is_map_key(erased, id), into: MapSet.new(), do: id
        {:ok, %__MODULE__{dir: dir, master: master, store_id: FileBacked.id_of(master), keys: keys, erased: erased}}
      else
        {:error, {:damaged, Enum.sort(damaged)}}
      end
    end
  end

  defp master(dir) do
    case {File.dir?(dir), File.read(Path.join(dir, "master.key"))} do
      {false, _} -> {:error, :directory_missing}
      {true, {:ok, <<master::binary-size(32)>>}} -> {:ok, master}
      {true, {:ok, _other}} -> {:error, :master_wrong_size}
      {true, {:error, :enoent}} -> {:error, :master_missing}
      {true, {:error, _}} -> {:error, :unreadable}
    end
  end

  defp names(dir) do
    case File.ls(Path.join(dir, "subjects")) do
      {:ok, names} -> {:ok, names}
      {:error, :enoent} -> {:error, :subjects_missing}
      {:error, _} -> {:error, :unreadable}
    end
  end

  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  defp tombstone(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, %{"state" => "shredded", "destroyed_at" => at, "attestation_id" => id}} when is_binary(at) and is_binary(id) <- Jason.decode(bytes),
         {:ok, at, _offset} <- DateTime.from_iso8601(at) do
      %{destroyed_at: at, attestation_id: id}
    else
      _unreadable_or_not_a_tombstone -> :error
    end
  end

  defp path(dir, id, suffix), do: Path.join([dir, "subjects", id <> suffix])

  @doc "The subject's key, opened with the `master.key` of the directory."
  @spec key(t(), String.t()) :: {:ok, binary()} | {:error, :damaged}
  def key(folder, id) do
    with {:ok, wrapped} <- File.read(path(folder.dir, id, ".dek")),
         {:ok, dek} <- Crypto.unwrap(folder.master, wrapped) do
      {:ok, dek}
    else
      _ -> {:error, :damaged}
    end
  end

  @doc "Write the subject's key. A key that is there is left as it is; the caller reads every key again."
  @spec put_key(t(), String.t(), binary()) :: :ok | {:error, term()}
  def put_key(folder, id, dek), do: put(path(folder.dir, id, ".dek"), Crypto.wrap(folder.master, dek))

  @doc "Record the subject as erased, with the time and the id the erasure has, and remove the key: in that order, as an erasure does."
  @spec erase(t(), String.t(), DateTime.t(), String.t()) :: :ok | {:error, term()}
  def erase(folder, id, destroyed_at, attestation_id) do
    record = %{subject_id: id, state: :shredded, destroyed_at: DateTime.to_iso8601(destroyed_at), attestation_id: attestation_id, km_version: nil}
    key = path(folder.dir, id, ".dek")

    with :ok <- put(path(folder.dir, id, ".tombstone"), Jason.encode!(record)) do
      _ = File.rm(key)
      if KeyDir.sync_dir(Path.dirname(key)) == :ok and not File.exists?(key), do: :ok, else: {:error, :key_material_not_destroyed}
    end
  end

  defp put(path, bytes) do
    case FileBacked.put_file(path, bytes) do
      {:error, :eexist} -> :ok
      other -> other
    end
  end
end
