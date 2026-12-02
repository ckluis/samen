defmodule Samen.Kms.KeyDir do
  @moduledoc """
  The key directory of a production build: where the file-backed key store keeps `master.key` and `subjects/`.

  A production build keeps its master key in a directory you configure, and refuses to start without it. This module
  states what that directory satisfies and creates the master key once.

  `check/2` returns `:ok` or `{:error, rule, message}`. The rules, in the order they are judged:

    * `:not_configured` — a directory is named
    * `:relative` — the path is absolute
    * `:temporary` — the resolved path is not the system temporary directory, `$TMPDIR`, `$TEMP`, `$TMP`, `/tmp`,
      `/var/tmp` or `/dev/shm`, nor inside one (symbolic links are resolved first, see `realpath/1`)
    * `:world_writable_parent` — no resolved ancestor is writable by others
    * `:not_directory` — the path is a directory
    * `:wrong_owner` / `:owner_unknown` — the directory belongs to the user the app runs as
    * `:too_open` — the directory is closed to group and others (mode 0700)
    * `:ephemeral_mount` — the directory is not on tmpfs, ramfs, overlay or aufs storage (Linux, from the mount table)
    * `:subjects_missing` / `:subjects_too_open` — `subjects/` is a directory, mode 0700
    * `:master_missing` — `master.key` exists
    * `:master_not_regular`, `:master_wrong_owner`, `:master_too_open`, `:master_wrong_size` — `master.key` is a
      regular file of the app's user, mode 0600, exactly 32 bytes
    * `:master_mismatch` — a wrapped key in `subjects/` (`sys:bidx` first) opens under `master.key`

  `create_master_key/2` creates `subjects/` and `master.key` in a prepared directory. The key file is created with
  the exclusive flag, so an existing key is never replaced; a second call returns `:exists`.

  Options (both functions): `:uid` (the user the app runs as; default the process user), `:master_uid` (the owner
  `master.key` must have; default `:uid`), `:mountinfo` (path of the mount table; default `/proc/self/mountinfo`,
  skipped when unreadable), `:proc_self` (where the process user is read from; default `/proc/self`).
  """

  import Bitwise

  alias Samen.Kms.Crypto

  @type rule :: atom()
  @type result :: :ok | {:error, rule(), String.t()}

  @max_hops 40
  @ephemeral_fs ~w(tmpfs ramfs overlay aufs)
  @fixed_temp_roots ["/tmp", "/var/tmp", "/dev/shm"]

  @doc "Whether `dir` satisfies every rule of a production key directory."
  @spec check(term(), keyword()) :: result()
  def check(dir, opts \\ []) do
    with {:ok, real} <- check_directory(dir, opts),
         :ok <- check_subjects(real) do
      check_master(real, opts)
    end
  end

  @doc """
  Create `subjects/` and a fresh 32-byte `master.key` in the prepared directory `dir`.

  Refuses, creating nothing, when the directory fails any of its own rules, when `subjects/` holds files
  (`:holds_wrapped_keys`) or when `master.key` exists (`:exists`).
  """
  @spec create_master_key(term(), keyword()) :: result()
  def create_master_key(dir, opts \\ []) do
    with {:ok, real} <- check_directory(dir, opts),
         :ok <- ensure_subjects(real) do
      write_master(real)
    end
  end

  @doc "`create_master_key/2`, raising the refusal message."
  @spec create_master_key!(term(), keyword()) :: :ok
  def create_master_key!(dir, opts \\ []) do
    case create_master_key(dir, opts) do
      :ok -> :ok
      {:error, _rule, message} -> raise message
    end
  end

  @doc """
  The path with every symbolic link resolved (at most #{@max_hops} hops). Components that do not exist yet are kept
  as written, so a path that is not created yet resolves like one that is.
  """
  @spec realpath(String.t()) :: {:ok, String.t()} | {:error, :eloop}
  def realpath(path), do: walk(Path.split(path), "/", 0)

  defp walk([], resolved, _hops), do: {:ok, resolved}
  defp walk(["/" | rest], _resolved, hops), do: walk(rest, "/", hops)
  defp walk(["." | rest], resolved, hops), do: walk(rest, resolved, hops)
  defp walk([".." | rest], resolved, hops), do: walk(rest, Path.dirname(resolved), hops)

  defp walk([name | rest], resolved, hops) do
    candidate = Path.join(resolved, name)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} when hops >= @max_hops ->
        {:error, :eloop}

      {:ok, %File.Stat{type: :symlink}} ->
        {:ok, target} = :file.read_link(String.to_charlist(candidate))
        walk(Path.split(List.to_string(target)) ++ rest, resolved, hops + 1)

      _ ->
        walk(rest, candidate, hops)
    end
  end

  # --- the directory -------------------------------------------------------------------------

  defp check_directory(dir, opts) do
    with :ok <- configured(dir),
         :ok <- absolute(dir),
         {:ok, real} <- resolve(dir),
         :ok <- not_temporary(real),
         :ok <- parents_closed(real),
         {:ok, stat} <- directory(real),
         :ok <- owned(stat, run_uid(opts), :wrong_owner, "directory"),
         :ok <- closed(stat, :too_open, "directory"),
         :ok <- durable(real, opts[:mountinfo] || "/proc/self/mountinfo") do
      {:ok, real}
    end
  end

  defp configured(dir) when is_binary(dir) and dir != "", do: :ok

  defp configured(_),
    do: refuse(:not_configured, "No key directory is configured. Set SAMEN_KMS_KEY_DIR to an absolute path.")

  defp absolute(dir) do
    if Path.type(dir) == :absolute,
      do: :ok,
      else: refuse(:relative, "The key directory #{dir} is a relative path; name an absolute path.")
  end

  defp resolve(dir) do
    case realpath(dir) do
      {:ok, real} -> {:ok, real}
      {:error, :eloop} -> refuse(:not_directory, "The key directory #{dir} could not be resolved: too many links.")
    end
  end

  defp not_temporary(real) do
    if Enum.any?(temp_roots(), &under?(real, &1)),
      do:
        refuse(
          :temporary,
          "The key directory #{real} is temporary storage. Use a directory on durable storage " <>
            "(a mounted volume in a container)."
        ),
      else: :ok
  end

  defp temp_roots do
    env = for var <- ["TMPDIR", "TEMP", "TMP"], v = System.get_env(var), v not in [nil, ""], do: v
    from_system = List.wrap(System.tmp_dir())

    (from_system ++ env ++ @fixed_temp_roots)
    |> Enum.filter(&(Path.type(&1) == :absolute))
    |> Enum.flat_map(fn root ->
      case realpath(root) do
        {:ok, "/"} -> []
        {:ok, real} -> [real]
        {:error, _} -> []
      end
    end)
  end

  defp under?(_path, "/"), do: true
  defp under?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp parents_closed(real) do
    open =
      real
      |> ancestors()
      |> Enum.find(fn ancestor ->
        match?({:ok, %File.Stat{mode: mode}} when (mode &&& 0o002) != 0, File.stat(ancestor))
      end)

    if open,
      do:
        refuse(
          :world_writable_parent,
          "The directory #{open} above the key directory is writable by every user; " <>
            "place the key directory under directories only its owner can write."
        ),
      else: :ok
  end

  defp ancestors("/"), do: []
  defp ancestors(path), do: [Path.dirname(path) | ancestors(Path.dirname(path))]

  defp directory(real) do
    case File.stat(real) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, stat}
      _ -> refuse(:not_directory, "The key directory #{real} does not exist or is not a directory.")
    end
  end

  defp owned(_stat, :unknown, _rule, _what),
    do: refuse(:owner_unknown, "The user the app runs as could not be determined.")

  defp owned(%File.Stat{uid: uid}, uid, _rule, _what) when is_integer(uid), do: :ok

  defp owned(_stat, _uid, rule, what),
    do: refuse(rule, "The key #{what} must be owned by the user the app runs as.")

  defp run_uid(opts) do
    case opts[:uid] do
      nil ->
        case process_uid(opts[:proc_self] || "/proc/self") do
          {:ok, uid} -> uid
          :unknown -> :unknown
        end

      uid ->
        uid
    end
  end

  defp closed(%File.Stat{mode: mode}, rule, what) do
    if (mode &&& 0o077) == 0,
      do: :ok,
      else: refuse(rule, "The key #{what} must be closed to group and others (mode 0700 for a directory, 0600 for a file).")
  end

  defp durable(real, mountinfo) do
    case mount_fstype(real, mountinfo) do
      fs when fs in @ephemeral_fs ->
        refuse(
          :ephemeral_mount,
          "The key directory #{real} is on #{fs} storage, which does not outlive the host or container. " <>
            "Use a mounted volume."
        )

      _ ->
        :ok
    end
  end

  @doc false
  @spec process_uid(String.t()) :: {:ok, non_neg_integer()} | :unknown
  def process_uid(proc_self \\ "/proc/self") do
    case File.stat(proc_self) do
      {:ok, %File.Stat{uid: uid}} -> {:ok, uid}
      {:error, _} -> id_uid()
    end
  end

  defp id_uid do
    with exe when is_binary(exe) <- System.find_executable("id"),
         {out, 0} <- System.cmd(exe, ["-u"]),
         {uid, _} <- Integer.parse(String.trim(out)) do
      {:ok, uid}
    else
      _ -> :unknown
    end
  end

  # The file-system type of the longest mount point holding `real` (the last listing of one mount point wins).
  defp mount_fstype(real, mountinfo) do
    case File.read(mountinfo) do
      {:ok, text} ->
        text
        |> String.split("\n")
        |> Enum.flat_map(&mount_entry/1)
        |> Enum.filter(fn {mount_point, _fs} -> under?(real, mount_point) end)
        |> Enum.reverse()
        |> Enum.max_by(fn {mount_point, _fs} -> byte_size(mount_point) end, fn -> {nil, nil} end)
        |> elem(1)

      {:error, _} ->
        nil
    end
  end

  defp mount_entry(line) do
    case Enum.split_while(String.split(line, " "), &(&1 != "-")) do
      {[_, _, _, _, mount_point | _], ["-", fs | _]} -> [{unescape(mount_point), fs}]
      _ -> []
    end
  end

  defp unescape(field) do
    Regex.replace(~r/\\([0-7]{3})/, field, fn _, octal -> <<String.to_integer(octal, 8)>> end)
  end

  # --- subjects/ and master.key --------------------------------------------------------------

  defp check_subjects(real) do
    path = Path.join(real, "subjects")

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} -> closed(stat, :subjects_too_open, "subjects/ directory")
      _ -> refuse(:subjects_missing, "The key directory #{real} has no subjects/ directory; it has not been initialised.")
    end
  end

  defp check_master(real, opts) do
    path = Path.join(real, "master.key")
    uid = opts[:master_uid] || run_uid(opts)

    with {:ok, stat} <- master_stat(real, path),
         :ok <- regular(stat),
         :ok <- owned(stat, uid, :master_wrong_owner, "file master.key"),
         :ok <- closed(stat, :master_too_open, "file master.key"),
         :ok <- sized(stat) do
      unwraps(real, File.read!(path))
    end
  end

  defp master_stat(real, path) do
    case File.lstat(path) do
      {:ok, stat} ->
        {:ok, stat}

      {:error, _} ->
        case wrapped_keys(real) do
          [] ->
            refuse(:master_missing, "The key directory #{real} has no master.key.")

          keys ->
            refuse(
              :master_missing,
              "The key directory #{real} has no master.key, while subjects/ holds #{length(keys)} wrapped keys: " <>
                "restore master.key from your backup."
            )
        end
    end
  end

  defp regular(%File.Stat{type: :regular}), do: :ok
  defp regular(_), do: refuse(:master_not_regular, "master.key must be a regular file.")

  defp sized(%File.Stat{size: 32}), do: :ok
  defp sized(_), do: refuse(:master_wrong_size, "master.key must be exactly 32 bytes.")

  defp wrapped_keys(real) do
    case File.ls(Path.join(real, "subjects")) do
      {:ok, entries} -> entries |> Enum.filter(&String.ends_with?(&1, ".dek")) |> Enum.sort()
      {:error, _} -> []
    end
  end

  defp unwraps(real, master) do
    case wrapped_keys(real) do
      [] ->
        :ok

      keys ->
        sample = if "sys:bidx.dek" in keys, do: "sys:bidx.dek", else: hd(keys)

        with {:ok, wrapped} <- File.read(Path.join([real, "subjects", sample])),
             {:ok, _dek} <- Crypto.unwrap(master, wrapped) do
          :ok
        else
          _ -> refuse(:master_mismatch, "The wrapped key #{sample} in subjects/ does not open under master.key.")
        end
    end
  end

  # --- creation -----------------------------------------------------------------------------

  defp ensure_subjects(real) do
    path = Path.join(real, "subjects")

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        if File.ls!(path) == [],
          do: chmod_result(File.chmod(path, 0o700), path),
          else: nonempty(real, stat)

      {:ok, _} ->
        refuse(:subjects_missing, "#{path} is not a directory.")

      {:error, _} ->
        case File.mkdir(path) do
          ok when ok in [:ok, {:error, :eexist}] -> File.chmod(path, 0o700) |> chmod_result(path)
          {:error, reason} -> refuse(:subjects_missing, "subjects/ could not be created: #{:file.format_error(reason)}.")
        end
    end
  end

  defp chmod_result(:ok, _path), do: :ok
  defp chmod_result({:error, reason}, path), do: refuse(:subjects_too_open, "#{path}: #{:file.format_error(reason)}.")

  defp nonempty(real, stat) do
    with :ok <- closed(stat, :subjects_too_open, "subjects/ directory") do
      case File.lstat(Path.join(real, "master.key")) do
        {:ok, _} ->
          refuse(:exists, "master.key already exists in #{real}; it is never replaced.")

        {:error, _} ->
          refuse(
            :holds_wrapped_keys,
            "subjects/ in #{real} holds keys wrapped under an earlier master key; restore that master.key from " <>
              "your backup instead of creating a new one."
          )
      end
    end
  end

  defp write_master(real) do
    path = Path.join(real, "master.key")
    key = :crypto.strong_rand_bytes(32)

    case :file.open(String.to_charlist(path), [:write, :binary, :exclusive]) do
      {:ok, io} ->
        result =
          with :ok <- File.chmod(path, 0o600),
               :ok <- :file.write(io, key),
               :ok <- :file.sync(io) do
            :ok
          end

        :ok = :file.close(io)

        with :ok <- result,
             {:ok, ^key} <- File.read(path) do
          :ok
        else
          _ ->
            File.rm(path)
            refuse(:write_failed, "master.key could not be written and verified in #{real}.")
        end

      {:error, :eexist} ->
        refuse(:exists, "master.key already exists in #{real}; it is never replaced.")

      {:error, reason} ->
        refuse(:write_failed, "master.key could not be created in #{real}: #{:file.format_error(reason)}.")
    end
  end

  defp refuse(rule, message), do: {:error, rule, message}
end
