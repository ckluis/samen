defmodule Samen.Kms.KeyDir do
  @moduledoc """
  The key directory of a production build: where the file-backed key store keeps `master.key` and `subjects/`.

  A production build keeps its master key in a directory you configure, and refuses to start without it. This module
  states what that directory satisfies and creates the master key once.

  `check/2` returns `{:ok, resolved_path}` or `{:error, rule, message}`; `resolved_path` is the path that was verified
  (symbolic links resolved). The rules, in the order they are judged:

    * `:not_configured` — a directory is named
    * `:relative` — the path is absolute
    * `:temporary` — the resolved path is not the system temporary directory, `$TMPDIR`, `$TEMP`, `$TMP`, `/tmp`,
      `/var/tmp` or `/dev/shm`, nor inside one (symbolic links are resolved first, see `realpath/1`)
    * `:code_root` — the resolved path is not inside the application's code root (`:code.root_dir()`, the release root of
      a release, and `RELEASE_ROOT`): a new release replaces that tree
    * `:world_writable_parent` — no resolved ancestor is writable by others
    * `:not_directory` — the path is a directory
    * `:wrong_owner` / `:owner_unknown` — the directory belongs to the user the app runs as
    * `:too_open` / `:not_accessible` — the directory is closed to group and others and the owner can list, write and
      search it (mode 0700)
    * `:ephemeral_mount` — the directory is not on tmpfs, ramfs, overlay or aufs storage (Linux, from the mount table)
    * `:subjects_missing` / `:subjects_too_open` / `:subjects_not_accessible` / `:subjects_unreadable` — `subjects/` is
      a directory (not a link), mode 0700, and can be listed
    * `:subjects_not_writable` / `:no_hard_links` — a probe file can be created in `subjects/` and hard-linked to a
      second name (the key store writes every key and tombstone by linking a complete temporary file, so the key
      directory must be on a file system that supports hard links). The probe files (`.probe.<hex>.tmp`) are removed
      on every exit, and no reader of `subjects/` takes them for keys
    * `:case_insensitive` — the probe file is not found again under its upper-cased name: the key directory is on a
      case-sensitive file system (not judged on macOS, a development host)
    * `:erasure_incomplete` — every erasure that stopped half way (a tombstone beside a key) is finished at start-up;
      this refuses only when a removal or the directory sync fails
    * `:master_missing` — `master.key` exists
    * `:master_not_regular`, `:master_wrong_owner`, `:master_too_open`, `:master_unreadable`, `:master_wrong_size` —
      `master.key` is a regular file of the app's user, mode 0600, readable, exactly 32 bytes
    * `:master_mismatch` — a bounded sample of the wrapped keys in `subjects/` opens under `master.key`. The sample is
      `sys:bidx.dek` when present plus the first 8 well-formed other files, taken in name order (plain byte
      order of the names, never the order the file system lists them), found by a scan of at most 400
      directory entries (the size is checked before a file is read; nothing beyond the sample is read). At least one
      well-formed sampled key must open. A file of the wrong size, or one that cannot be read, is counted as malformed
      and named in a warning with the number of entries examined (no key material); the check refuses only when there
      are well-formed sampled keys and none of them opens.

  `create_master_key/2` creates `subjects/` and `master.key` in a prepared directory. The key file is created with
  the exclusive flag, so an existing key is never replaced; a second call returns `:exists`.

  The user the app runs as is its effective uid, the identity the kernel checks for file access: the `Uid:` line of
  `/proc/self/status` on Linux, else the output of `/usr/bin/id -u`.

  Options (both functions; the last five are test seams): `:uid` (the user the app runs as), `:master_uid` (the owner
  `master.key` must have; default `:uid`), `:mountinfo` (path of the mount table; default `/proc/self/mountinfo`,
  skipped when unreadable), `:proc_status` (default `/proc/self/status`), `:id_command` (default `/usr/bin/id`),
  `:temp_roots` (the temporary roots judged; default `env_temp_roots/0 ++ fixed_temp_roots/0`), `:code_roots` (the code roots
  judged; default the VM's root directory and `RELEASE_ROOT`), `:trusted_root` (the
  ancestor walk stops above this directory), `:after_write` (a function called with the key path after the key is
  written and before it is read back), `:list_dir` (a function from a directory path to `{:ok, names} | {:error, reason}`
  that lists `subjects/` for the wrapped-key sample; default `&File.ls/1`; it exists to prove the verdict does not
  depend on listing order, and is never read from configuration, the environment or argv).
  """

  import Bitwise

  require Logger

  alias Samen.Kms.Crypto

  @type rule :: atom()
  @type result :: {:ok, String.t()} | {:error, rule(), String.t()}

  @max_hops 40
  @ephemeral_fs ~w(tmpfs ramfs overlay aufs)
  @fixed_temp_roots ["/tmp", "/var/tmp", "/dev/shm"]
  # iv(12) <> tag(16) <> a 32-byte DEK (`Samen.Kms.Crypto.wrap/2`)
  @wrapped_bytes 60
  @sample_others 8
  @scan_cap 400
  @named_malformed 5

  @doc "How many well-formed other keys the sample holds (besides `sys:bidx.dek`)."
  @spec sample_size() :: pos_integer()
  def sample_size, do: @sample_others

  @doc "The most directory entries the wrapped-key scan examines."
  @spec scan_cap() :: pos_integer()
  def scan_cap, do: @scan_cap

  @doc "The fixed temporary roots: `/tmp`, `/var/tmp`, `/dev/shm`."
  @spec fixed_temp_roots() :: [String.t()]
  def fixed_temp_roots, do: @fixed_temp_roots

  @doc "The temporary roots named by the environment: the system temp directory, `$TMPDIR`, `$TEMP`, `$TMP`."
  @spec env_temp_roots() :: [String.t()]
  def env_temp_roots do
    env = for var <- ["TMPDIR", "TEMP", "TMP"], v = System.get_env(var), v not in [nil, ""], do: v
    List.wrap(System.tmp_dir()) ++ env
  end

  @doc "Whether `dir` satisfies every rule of a production key directory; returns the verified, resolved path."
  @spec check(term(), keyword()) :: result()
  def check(dir, opts \\ []) do
    with {:ok, real} <- check_directory(dir, opts),
         :ok <- check_subjects(real),
         :ok <- check_hard_links(real, opts),
         :ok <- check_master(real, opts),
         {:ok, _finished} <- finish_erasures(real, opts) do
      sweep_stale_temps(real, System.os_time(:second))
      {:ok, real}
    end
  end

  @stale_tmp_seconds 600
  @probe_temp ~r/\A\.probe\.[0-9a-f]{16}\.tmp\z/
  @root_temp ~r/\Amaster\.key\.[0-9a-f]{16}\.tmp\z/
  @subject_temp ~r/\A(.+)\.(dek|tombstone)\.[0-9a-f]{16}\.tmp\z/

  @doc """
  Remove the store's own temporary files that are older than ten minutes: they belong to a writer or probe that
  stopped. In the key directory those are `master.key.<16 hex>.tmp` and `.probe.<16 hex>.tmp`, in `subjects/`
  `<id>.dek.<16 hex>.tmp`, `<id>.tombstone.<16 hex>.tmp` and the probe names; any other name, an operator's
  `notes.tmp` included, stays. A newer file may belong to a live writer and is kept. `now` is the clock in seconds. A
  passing `check/2` runs this over the key directory `real` and its `subjects/`.
  """
  @spec sweep_stale_temps(String.t(), integer()) :: :ok
  def sweep_stale_temps(real, now) do
    cutoff = now - @stale_tmp_seconds

    for {dir, patterns} <- [{real, [@root_temp, @probe_temp]}, {Path.join(real, "subjects"), [@subject_temp, @probe_temp]}],
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        Enum.any?(patterns, &Regex.match?(&1, name)) do
      path = Path.join(dir, name)

      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < cutoff -> File.rm(path)
        _ -> :ok
      end
    end

    :ok
  end

  @doc """
  Finish every erasure that stopped half way. A tombstone is the record of erasure: for each `<id>.tombstone` in
  `subjects/` this removes `<id>.dek` (a key linked beside the tombstone by a writer that was overtaken, or left by a
  shred that stopped between the tombstone and the removal) and that subject's temporary files, then syncs the
  directory. It logs one line with the number of erasures finished, never a subject id. A removal or sync that fails
  is reported (`Samen.Observability.Failure`) and is `:erasure_incomplete`, naming the directory. Test seams: `:rm`
  and `:sync`.
  """
  @spec finish_erasures(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, :erasure_incomplete, String.t()}
  def finish_erasures(real, opts \\ []) do
    dir = Path.join(real, "subjects")
    rm = opts[:rm] || (&File.rm/1)
    sync = opts[:sync] || (&sync_dir/1)

    case File.ls(dir) do
      {:ok, names} ->
        erased = for n <- names, String.ends_with?(n, ".tombstone"), into: MapSet.new(), do: String.replace_suffix(n, ".tombstone", "")
        victims = for n <- names, id = interrupted_id(n, erased), id != nil, do: {id, n}

        results = for {_id, name} <- victims, do: removal(rm.(Path.join(dir, name)))
        failures = for {:error, reason} <- results, do: reason
        finished = victims |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length()

        sync_result = if victims == [], do: :ok, else: sync.(dir)
        failures = if match?({:error, _}, sync_result), do: [elem(sync_result, 1) | failures], else: failures

        cond do
          failures != [] ->
            causes = failures |> Enum.map(&cause/1) |> Enum.uniq()
            for c <- causes, do: Samen.Observability.Failure.report_write(:kms_finish_erasure, nil, c)
            Logger.error("[Samen.Kms] could not finish interrupted erasures in #{dir} (#{Enum.join(causes, ", ")})")

            refuse(
              :erasure_incomplete,
              "An erasure that stopped half way could not be finished in #{dir} (#{Enum.join(causes, ", ")}): " <>
                "the key of an erased subject is still in subjects/. Fix the permissions or the storage and start again."
            )

          finished > 0 ->
            Logger.warning("[Samen.Kms] finished #{finished} interrupted erasure(s) in #{dir}")
            {:ok, finished}

          true ->
            {:ok, 0}
        end

      {:error, _} ->
        {:ok, 0}
    end
  end

  # The id of the erased subject a file of `subjects/` belongs to, when that file must not outlive the erasure.
  defp interrupted_id(name, erased) do
    cond do
      String.ends_with?(name, ".dek") ->
        id = String.replace_suffix(name, ".dek", "")
        if MapSet.member?(erased, id), do: id

      match = Regex.run(@subject_temp, name) ->
        id = Enum.at(match, 1)
        if MapSet.member?(erased, id), do: id

      true ->
        nil
    end
  end

  defp removal(:ok), do: :ok
  defp removal({:error, :enoent}), do: :ok
  defp removal({:error, reason}), do: {:error, reason}

  defp cause(reason) when is_atom(reason), do: reason
  defp cause(_), do: :unknown

  @doc false
  @spec sync_dir(String.t()) :: :ok | {:error, term()}
  def sync_dir(dir) do
    case :file.open(String.to_charlist(dir), [:read, :directory]) do
      {:ok, io} ->
        result = :file.sync(io)
        :file.close(io)
        result

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Create `subjects/` and a fresh 32-byte `master.key` in the prepared directory `dir`.

  Refuses, creating nothing, when the directory fails any of its own rules, when `subjects/` holds files
  (`:holds_wrapped_keys`) or when `master.key` exists (`:exists`).
  """
  @spec create_master_key(term(), keyword()) :: :ok | {:error, rule(), String.t()}
  def create_master_key(dir, opts \\ []) do
    with {:ok, real} <- check_directory(dir, opts),
         :ok <- ensure_subjects(real),
         :ok <- check_hard_links(real, opts) do
      write_master(real, opts)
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
  @spec realpath(String.t()) :: {:ok, String.t()} | {:error, :eloop | :file.posix()}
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
        case :file.read_link(String.to_charlist(candidate)) do
          {:ok, target} -> walk(Path.split(List.to_string(target)) ++ rest, resolved, hops + 1)
          {:error, reason} -> {:error, reason}
        end

      _ ->
        walk(rest, candidate, hops)
    end
  end

  # --- the directory -------------------------------------------------------------------------

  defp check_directory(dir, opts) do
    with :ok <- configured(dir),
         :ok <- absolute(dir),
         {:ok, real} <- resolve(dir),
         :ok <- not_temporary(real, opts),
         :ok <- not_in_code_root(real, opts),
         :ok <- parents_closed(real, opts),
         {:ok, stat} <- directory(real),
         :ok <- owned(stat, run_uid(opts), :wrong_owner, "directory", real),
         :ok <- closed(stat, :too_open, "directory", real, "0700"),
         :ok <- accessible(stat, :not_accessible, "directory", real),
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
      {:error, reason} -> refuse(:not_directory, "The key directory #{dir} could not be resolved: #{:file.format_error(reason)}.")
    end
  end

  defp not_temporary(real, opts) do
    if Enum.any?(temp_roots(opts), &under?(real, &1)),
      do:
        refuse(
          :temporary,
          "The key directory #{real} is temporary storage. Use a directory on durable storage " <>
            "(a mounted volume in a container)."
        ),
      else: :ok
  end

  # A new release replaces the tree it runs from, so a key directory inside it would not survive the next deploy.
  defp not_in_code_root(real, opts) do
    case Enum.find(code_roots(opts), &under?(real, &1)) do
      nil ->
        :ok

      root ->
        refuse(
          :code_root,
          "The key directory #{real} is inside the application's code root (#{root}): a new release replaces that tree. " <>
            "Use a directory on storage that outlives a redeploy (a mounted volume in a container)."
        )
    end
  end

  # The directory the VM runs its code from (the release root in a release) and `RELEASE_ROOT`, when set.
  defp code_roots(opts) do
    opts
    |> Keyword.get_lazy(:code_roots, fn -> [to_string(:code.root_dir()), System.get_env("RELEASE_ROOT")] end)
    |> Enum.filter(&(is_binary(&1) and Path.type(&1) == :absolute))
    |> Enum.flat_map(fn root ->
      case realpath(root) do
        {:ok, "/"} -> []
        {:ok, real} -> [real]
        {:error, _} -> []
      end
    end)
  end

  defp temp_roots(opts) do
    opts
    |> Keyword.get_lazy(:temp_roots, fn -> env_temp_roots() ++ @fixed_temp_roots end)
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

  defp parents_closed(real, opts) do
    open =
      real
      |> ancestors()
      |> within(opts[:trusted_root])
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

  defp within(ancestors, nil), do: ancestors

  defp within(ancestors, trusted) do
    # `trusted_root` is a test seam (never read from configuration, the environment or argv): a value that cannot be
    # resolved is a test bug.
    {:ok, root} = realpath(trusted)
    Enum.filter(ancestors, &under?(&1, root))
  end

  defp directory(real) do
    case File.stat(real) do
      {:ok, %File.Stat{type: :directory} = stat} -> {:ok, stat}
      _ -> refuse(:not_directory, "The key directory #{real} does not exist or is not a directory.")
    end
  end

  defp owned(_stat, :unknown, _rule, _what, _path),
    do:
      refuse(
        :owner_unknown,
        "The user the app runs as could not be determined: neither the Uid line of /proc/self/status nor " <>
          "`/usr/bin/id -u` answered. Make one of them available to the app's user."
      )

  defp owned(%File.Stat{uid: uid}, uid, _rule, _what, _path) when is_integer(uid), do: :ok

  defp owned(%File.Stat{uid: owner}, uid, rule, what, path),
    do:
      refuse(
        rule,
        "The key #{what} #{path} is owned by uid #{owner}, but the app runs as uid #{uid}. " <>
          "Set its owner to uid #{uid}."
      )

  defp run_uid(opts) do
    case opts[:uid] do
      nil ->
        case process_uid(opts) do
          {:ok, uid} -> uid
          :unknown -> :unknown
        end

      uid ->
        uid
    end
  end

  defp closed(%File.Stat{mode: mode}, rule, what, path, expected) do
    if (mode &&& 0o077) == 0,
      do: :ok,
      else:
        refuse(
          rule,
          "The key #{what} #{path} has mode #{format_mode(mode)}; it must be #{expected} (closed to group and others)."
        )
  end

  defp accessible(%File.Stat{mode: mode}, rule, what, path) do
    if (mode &&& 0o700) == 0o700,
      do: :ok,
      else:
        refuse(
          rule,
          "The key #{what} #{path} has mode #{format_mode(mode)}; its owner needs read, write and search access (0700)."
        )
  end

  defp format_mode(mode), do: "0" <> String.pad_leading(Integer.to_string(mode &&& 0o777, 8), 3, "0")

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

  @doc """
  The user the app runs as: the effective uid from the `Uid:` line of `/proc/self/status` (Linux), else the output of
  `/usr/bin/id -u`, else `:unknown`. The effective uid is the one the kernel uses for file creation and access checks.
  """
  @spec process_uid(keyword()) :: {:ok, non_neg_integer()} | :unknown
  def process_uid(opts \\ []) do
    with {:ok, text} <- File.read(Keyword.get(opts, :proc_status, "/proc/self/status")),
         [_, _real, effective] <- Regex.run(~r/^Uid:\s+(\d+)\s+(\d+)/m, text) do
      {:ok, String.to_integer(effective)}
    else
      _ -> id_uid(Keyword.get(opts, :id_command, "/usr/bin/id"))
    end
  end

  defp id_uid(command) do
    with true <- File.exists?(command),
         {out, 0} <- System.cmd(command, ["-u"]),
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
      {:ok, %File.Stat{type: :directory} = stat} ->
        with :ok <- closed(stat, :subjects_too_open, "subjects/ directory", path, "0700"),
             :ok <- accessible(stat, :subjects_not_accessible, "subjects/ directory", path),
             {:ok, _entries} <- list_subjects(path, stat) do
          :ok
        end

      _ ->
        refuse(:subjects_missing, "The key directory #{real} has no subjects/ directory; it has not been initialised.")
    end
  end

  defp list_subjects(path, %File.Stat{mode: mode}) do
    case File.ls(path) do
      # temporary files of a stopped writer or probe are not files of an existing deployment
      {:ok, entries} ->
        {:ok, Enum.reject(entries, &String.ends_with?(&1, ".tmp"))}

      {:error, reason} ->
        refuse(:subjects_unreadable, "#{path} (mode #{format_mode(mode)}) cannot be listed: #{:file.format_error(reason)}.")
    end
  end

  defp check_master(real, opts) do
    path = Path.join(real, "master.key")
    uid = opts[:master_uid] || run_uid(opts)

    with {:ok, stat} <- master_stat(real, path),
         :ok <- regular(stat, path),
         :ok <- owned(stat, uid, :master_wrong_owner, "file", path),
         :ok <- closed(stat, :master_too_open, "file", path, "0600"),
         :ok <- sized(stat, real, path),
         {:ok, master} <- read_master(path, stat) do
      unwraps(real, path, master, opts)
    end
  end

  defp read_master(path, %File.Stat{mode: mode}) do
    case File.read(path) do
      {:ok, master} ->
        {:ok, master}

      {:error, reason} ->
        refuse(
          :master_unreadable,
          "#{path} cannot be read (mode #{format_mode(mode)}, #{:file.format_error(reason)}); it must be mode 0600, readable by its owner."
        )
    end
  end

  defp master_stat(real, path) do
    case File.lstat(path) do
      {:ok, stat} ->
        {:ok, stat}

      {:error, _} ->
        case wrapped_keys(real) do
          {:ok, []} ->
            refuse(:master_missing, "The key directory #{real} has no master.key.")

          {:ok, keys} ->
            refuse(
              :master_missing,
              "The key directory #{real} has no master.key, while subjects/ holds #{length(keys)} wrapped keys: " <>
                "restore master.key from your backup."
            )

          {:error, reason} ->
            refuse(:subjects_unreadable, "subjects/ in #{real} cannot be listed: #{:file.format_error(reason)}.")
        end
    end
  end

  defp regular(%File.Stat{type: :regular}, _path), do: :ok
  defp regular(_, path), do: refuse(:master_not_regular, "#{path} must be a regular file.")

  defp sized(%File.Stat{size: 32}, _real, _path), do: :ok

  defp sized(%File.Stat{size: size}, real, path) do
    advice =
      case wrapped_keys(real) do
        {:ok, []} -> "subjects/ holds no wrapped keys, so the file may be removed and the key created again."
        {:ok, _keys} -> "subjects/ holds wrapped keys: restore master.key from your backup."
        {:error, _reason} -> "subjects/ could not be listed: restore master.key from your backup."
      end

    refuse(:master_wrong_size, "#{path} has #{size} bytes; it must be exactly 32. #{advice}")
  end

  # The names of the wrapped-key files, or the reason the listing failed.
  defp wrapped_keys(real, list_dir \\ &File.ls/1) do
    case list_dir.(Path.join(real, "subjects")) do
      {:ok, entries} -> {:ok, Enum.filter(entries, &String.ends_with?(&1, ".dek"))}
      {:error, reason} -> {:error, reason}
    end
  end

  # A bounded sample: sys:bidx.dek when present, plus the first @sample_others WELL-FORMED other files, in name order
  # (plain binary sort: the file system's listing order is arbitrary and must never decide the verdict), found by a scan
  # of at most @scan_cap names. The size is checked before a file is read and nothing beyond the sample is read.
  defp unwraps(real, path, master, opts) do
    with {:ok, keys} <- wrapped_keys_or_refusal(real, opts[:list_dir] || (&File.ls/1)) do
      {bidx, others} = keys |> Enum.sort() |> Enum.split_with(&(&1 == "sys:bidx.dek"))
      {scanned, malformed_names, examined} = scan(real, others)
      sample = bidx ++ scanned

      {well_formed, unreadable} =
        sample
        |> Enum.map(&read_wrapped(real, &1))
        |> Enum.split_with(&match?({:ok, _, _}, &1))

      malformed = malformed_names ++ Enum.map(unreadable, fn {:malformed, name} -> name end)
      report_malformed(malformed, length(bidx) + examined)

      cond do
        well_formed == [] -> :ok
        Enum.any?(well_formed, fn {:ok, _name, wrapped} -> match?({:ok, _}, Crypto.unwrap(master, wrapped)) end) -> :ok
        true -> refuse(:master_mismatch, "No sampled wrapped key in subjects/ opens under #{path}: restore the master.key that belongs to this subjects/ from your backup.")
      end
    end
  end

  defp wrapped_keys_or_refusal(real, list_dir) do
    case wrapped_keys(real, list_dir) do
      {:ok, keys} -> {:ok, keys}
      {:error, reason} -> refuse(:subjects_unreadable, "subjects/ in #{real} cannot be listed: #{:file.format_error(reason)}.")
    end
  end

  # Scans at most @scan_cap names and returns the first @sample_others well-formed ones (by size), the malformed names
  # met on the way and the number of entries examined.
  defp scan(real, names) do
    {wanted, malformed, examined} =
      names
      |> Enum.take(@scan_cap)
      |> Enum.reduce_while({[], [], 0}, fn name, {wanted, malformed, examined} ->
        file = Path.join([real, "subjects", name])

        case File.stat(file) do
          {:ok, %File.Stat{size: @wrapped_bytes}} ->
            wanted = [name | wanted]

            if length(wanted) == @sample_others,
              do: {:halt, {wanted, malformed, examined + 1}},
              else: {:cont, {wanted, malformed, examined + 1}}

          _ ->
            {:cont, {wanted, [name | malformed], examined + 1}}
        end
      end)

    {Enum.reverse(wanted), Enum.reverse(malformed), examined}
  end

  defp read_wrapped(real, name) do
    file = Path.join([real, "subjects", name])

    with {:ok, %File.Stat{size: @wrapped_bytes}} <- File.stat(file),
         {:ok, wrapped} <- File.read(file) do
      {:ok, name, wrapped}
    else
      _ -> {:malformed, name}
    end
  end

  defp report_malformed([], _examined), do: :ok

  defp report_malformed(names, examined) do
    shown = Enum.take(names, @named_malformed)
    more = length(names) - length(shown)

    Logger.warning(
      "[Samen.Kms] #{length(names)} wrapped key file(s) in subjects/ are not #{@wrapped_bytes} bytes or cannot be read: " <>
        Enum.join(shown, ", ") <> if(more > 0, do: " (and #{more} more)", else: "") <> " (examined #{examined} entries)"
    )
  end

  # --- hard links ---------------------------------------------------------------------------

  # The key store links a complete temporary file to its final name. A probe proves the file system allows it: it
  # creates `.probe.<hex>.tmp` exclusively (mode 0600), links it to a second `.probe.<hex>.tmp` and removes both on
  # every exit.
  defp check_hard_links(real, opts) do
    dir = Path.join(real, "subjects")
    name = fn -> Path.join(dir, ".probe.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tmp") end
    first = name.()
    second = name.()
    open = opts[:probe_open] || (&:file.open/2)
    link = opts[:link] || (&:file.make_link/2)

    try do
      case open.(String.to_charlist(first), [:write, :binary, :exclusive]) do
        {:ok, io} ->
          chmod = File.chmod(first, 0o600)
          _ = :file.close(io)

          with :ok <- chmod_ok(chmod, dir),
               :ok <- case_check(first, dir, opts),
               :ok <- link_ok(link.(String.to_charlist(first), String.to_charlist(second)), dir) do
            :ok
          end

        {:error, reason} ->
          not_writable(dir, reason)
      end
    after
      File.rm(first)
      File.rm(second)
    end
  end

  # Keys are named by subject id: a file system that folds case would give "A" and "a" one file. The probe file is
  # looked up again under its upper-cased name; a hit means the file system ignores case. A macOS host is a
  # development machine and is not judged.
  defp case_check(first, dir, opts) do
    if (opts[:os] || :os.type()) == {:unix, :darwin} do
      :ok
    else
      upper = Path.join(Path.dirname(first), String.upcase(Path.basename(first)))
      lookup = opts[:lookup] || (&File.lstat/1)

      case lookup.(upper) do
        {:ok, _} ->
          refuse(
            :case_insensitive,
            "#{dir} is on a case-insensitive file system: the key directory must be on a case-sensitive file system."
          )

        _ ->
          :ok
      end
    end
  end

  defp chmod_ok(:ok, _dir), do: :ok
  defp chmod_ok({:error, reason}, dir), do: not_writable(dir, reason)

  defp link_ok(:ok, _dir), do: :ok

  defp link_ok({:error, reason}, dir) do
    refuse(
      :no_hard_links,
      "#{dir} is on a file system that does not support hard links (#{reason}: #{:file.format_error(reason)}): " <>
        "the key directory must be on a file system that supports hard links."
    )
  end

  defp not_writable(dir, reason),
    do: refuse(:subjects_not_writable, "A file cannot be created in #{dir} (#{reason}: #{:file.format_error(reason)}).")

  # --- creation -----------------------------------------------------------------------------

  defp ensure_subjects(real) do
    path = Path.join(real, "subjects")

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} ->
        case list_subjects(path, stat) do
          {:ok, []} -> chmod_result(File.chmod(path, 0o700), path)
          {:ok, _entries} -> nonempty(real, stat)
          {:error, _rule, _message} = refusal -> refusal
        end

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
    with :ok <- closed(stat, :subjects_too_open, "subjects/ directory", Path.join(real, "subjects"), "0700") do
      case File.lstat(Path.join(real, "master.key")) do
        {:ok, _} ->
          refuse(:exists, "master.key already exists in #{real}; it is never replaced.")

        {:error, _} ->
          refuse(
            :holds_wrapped_keys,
            "subjects/ in #{real} already holds files from an existing deployment. Restore that deployment's " <>
              "master.key from your backup; a new deployment starts with an empty subjects/."
          )
      end
    end
  end

  defp write_master(real, opts) do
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

        closed = :file.close(io)
        if hook = opts[:after_write], do: hook.(path)

        with :ok <- result,
             :ok <- closed,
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
