defmodule Samen.Kms.FileBacked do
  @moduledoc """
  File-backed `Samen.Kms` adapter (ADR-001 §8.1): wrapped DEKs live in a **key directory outside the Postgres data
  dir and outside any repo/backup path**, so a restore of the database dump alone provably lacks the keys and decrypt
  of the restored ciphertext is impossible (the PITR red-path adapter the T1.4 tests run against).

  ## Layout of the key store

      <key_dir>/master.key                 32-byte master key (the KMS CMK stand-in)
      <key_dir>/subjects/<subject_id>.dek  wrapped DEK (KMS.Encrypt output)
      <key_dir>/subjects/<subject_id>.tombstone  positive tombstone (JSON) after shred

  `shred/1` writes a `.tombstone` JSON (`state`, `destroyed_at`, `attestation_id`), then deletes the `.dek` file, then
  confirms the key is gone. Deletion is final: the directory is never in the Postgres dump. A subject whose tombstone
  is present while its `.dek` survives (a shred that stopped between the two steps) is finished by the next `shred/1`,
  which returns the attestation already recorded.

  ## Writes

  The key store creates a subject's key once and never replaces it; a key and a tombstone are written whole, with
  owner-only access; an erased subject never gets a new key. Each file is written to a temporary file in `subjects/`
  (`<name>.<random>.tmp`, a name `list_active_subjects/0` and the key-directory check do not read), opened
  exclusively, set to mode 0600 before any byte is written, synced, and then hard-linked to its final name, which
  succeeds only while that name is free. A temporary file left by a writer that stopped is never read as a key; one
  older than ten minutes is removed when the store is initialised (`init!/2`, the production readiness check), and
  `shred/1` removes any belonging to the erased subject. The development master key is written the same way. A
  subject id is a plain file name (`Samen.Kms.valid_subject?/1`); any other id is `{:error, :invalid_subject}`.

  ## The key directory

  A production build keeps its master key in a directory you configure, and refuses to start without it. In
  production the directory is `config :samen_core, :kms_key_dir`, else the `SAMEN_KMS_KEY_DIR` environment variable;
  `Samen.Kms.assert_prod_adapter_ready!/1` checks it at boot (`Samen.Kms.KeyDir.check/2`) and pins the verified
  path. `init!/1` creates nothing in production: the master key is created once with
  `Samen.Kms.KeyDir.create_master_key!/1` (or `mix samen.kms.create_master_key`), and the store is a directory on
  durable storage that you back up together with the database. Outside production the directory is
  `:kms_key_dir`, else a per-machine directory under the system temp root, and `init!/1` creates the development
  master key on first use.

  ## Telling "no key" from "cannot tell"

  One rule for every reader of a key or tombstone name (`attest/1`, `unwrap/1`, `key_material_present?/1`, `shred/2` and
  the first look of `generate_subject_key/2`): the name is looked at with `lstat`. `:enoent` is "not there"; a regular
  file is "there"; anything else (another error such as a permission error, a directory, a link, a tombstone that cannot
  be read or decoded) is "cannot tell": `{:error, :unavailable}`, reported like every other read failure of the store,
  and `key_material_present?/1` answers `true` (not proven destroyed). In a production build a key directory whose
  `subjects/` directory is missing is also "cannot tell": the directory is created only outside production. A name that
  is `:enoent` in an existing `subjects/` directory is "not there" whatever the underlying volume is: the store cannot
  see below its directory.

  Options `:lstat` (a one-argument function replacing `File.lstat/1`) and `:env_reader` (the `Samen.Kms.prod?/1` seam)
  are the test seams of `attest/2`, `unwrap/2`, `key_material_present?/2` and `shred/2`.

  ## Health of the store

  `store_status/1` (the optional `Samen.Kms` callback `store_status/0`) says whether the store can be vouched for: the
  directory and its `master.key` are the ones `prod_readiness/1` verified at start, compared by device and inode
  number (for the life of the running node), `master.key` is a regular file of exactly 32 bytes, and `subjects/` is a
  directory. A development store that is not there yet is created by its first use with `init!/2`, unless it holds
  subject keys (a development store does not get a new master key beside existing keys); a store that is complete is left
  as it is, because `init!/2` also sets the directory modes. The callback `store_status/0` is read-only: it creates
  nothing, which is what the readiness check and `mix samen.doctor` call. An unhealthy store answers
  `{:error, cause}` with one of `:directory_replaced` (another directory, or another `master.key` file, is at the
  verified path), `:directory_missing`, `:master_missing`, `:master_wrong_size`, `:subjects_missing`, `:unreadable` or
  `:not_configured`; and then `attest/2`, `shred/2`, `unwrap/2`, `generate_subject_key/2` and `list_active_subjects/1`
  answer `{:error, :unavailable}` and `key_material_present?/2` answers `true`: a store that cannot be vouched for
  does not say a key is absent. The directory identity is verified by a node that ran the start check
  (`prod_readiness/1`); a one-off process that did not run it has no verified directory and makes no identity claim.
  The identity is checked before and after each write: `generate_subject_key/2` and
  `shred/2` check it again before they answer `{:ok, _}` (option `:before_recheck` of `generate_subject_key/2` is a
  test seam between the write and that check; `shred/2` has `:after_tombstone`). The pin lives as long as the running
  node: a directory that is legitimately mounted again at the same path after a restart is pinned afresh by the next
  `prod_readiness/1`.

  ## Fail-closed on store outage (RQ4)

  If the key directory is made unreachable (path swapped to a nonexistent location via `simulate_outage/1`),
  `unwrap/1` returns `{:error, :unavailable}` — it never falls back to any cached or local plaintext key.

  ## T1.4 note: no TTL cache (ADR-001 §6 seam)

  This adapter makes no attempt to cache unwrapped DEKs. Every `unwrap/1` is a live file read. The ADR-001 §6 seam
  for an optional TTL cache is documented in `Samen.Kms`; if added, it must evict on shred and deny on outage.
  """

  @behaviour Samen.Kms

  require Logger

  alias Samen.Kms.Crypto
  alias Samen.Kms.KeyDir

  @outage_key {__MODULE__, :outage}

  @verified_key {__MODULE__, :verified_dir}
  @identity_key {__MODULE__, :verified_identity}
  @variable "SAMEN_KMS_KEY_DIR"
  @tmp_suffix ".tmp"
  
  @doc """
  The absolute key directory.

  Outside production: `:samen_core, :kms_key_dir`, else a directory under the system temp root. In production: the
  directory pinned by the boot guard, else `:kms_key_dir`, else `#{@variable}`; with none of them set it raises
  naming the variable. `env_reader` is the `Samen.Kms.prod?/1` seam.
  """
  @spec key_dir((-> atom())) :: String.t()
  def key_dir(env_reader \\ &Mix.env/0) do
    if Samen.Kms.prod?(env_reader) do
      prod_dir() ||
        raise "A production build keeps its master key in a directory you configure: set #{@variable} " <>
                "to an absolute path on durable storage."
    else
      Application.get_env(:samen_core, :kms_key_dir) ||
        Path.join(System.tmp_dir!(), "samen_core_keystore")
    end
  end

  defp prod_dir, do: :persistent_term.get(@verified_key, nil) || configured_key_dir()

  @doc """
  The key directory as configured, ignoring any pinned path: `:kms_key_dir`, else `#{@variable}`; `nil` when neither
  is set (a blank value counts as unset). The boot guard, `mix samen.kms.create_master_key` and `key_dir/1` all
  resolve the configuration here.
  """
  @spec configured_key_dir() :: String.t() | nil
  def configured_key_dir do
    [Application.get_env(:samen_core, :kms_key_dir), System.get_env(@variable)]
    |> Enum.find(&(is_binary(&1) and &1 != ""))
  end

  @doc """
  Production readiness: the configured key directory satisfies `Samen.Kms.KeyDir.check/2`. The configuration is read
  afresh on every call (never the pinned path); on success the path that was verified is pinned, so the running app
  keeps using exactly the directory that was checked, and so are the identities (device and inode number) of that
  directory and of its `master.key`. A directory or master key whose identity cannot be read pins nothing and is
  `{:error, :unreadable, message}`. Option `:stat` (a one-argument function replacing `File.stat/1`) is the test seam
  of the identity read.
  """
  @spec prod_readiness(keyword()) :: :ok | {:error, atom(), String.t()}
  def prod_readiness(opts \\ []) do
    case KeyDir.check(configured_key_dir(), opts) do
      {:ok, verified} ->
        :persistent_term.put(@verified_key, verified)
        pin_identity(verified, opts)

      error ->
        error
    end
  end

  @doc false
  @spec clear_verified_dir() :: :ok
  def clear_verified_dir do
    :persistent_term.erase(@verified_key)
    :persistent_term.erase(@identity_key)
    :ok
  end

  # The directory that was verified and its master key are also remembered by identity (device and inode number):
  # another directory at the same path, or another master key file in it, is not what was checked.
  defp pin_identity(verified, opts) do
    stat = opts[:stat] || (&File.stat/1)

    with {:ok, %File.Stat{major_device: dev, inode: ino}} <- stat.(verified),
         {:ok, %File.Stat{major_device: mdev, inode: mino}} <- stat.(Path.join(verified, "master.key")) do
      :persistent_term.put(@identity_key, {verified, dev, ino, mdev, mino})
      :ok
    else
      {:error, reason} ->
        :persistent_term.erase(@verified_key)
        :persistent_term.erase(@identity_key)
        {:error, :unreadable, "The identity of the key directory #{verified} and of its master.key cannot be read (#{inspect(reason)})."}
    end
  end

  @doc """
  Whether the key store can be vouched for (the `Samen.Kms` callback `store_status/0`; see "Health of the store" in the
  module doc): `:ok`, or `{:error, cause}`. Options: `:env_reader` (the `Samen.Kms.prod?/1` seam) and `:read_only`
  (write nothing: a development store that does not exist yet reads as healthy, to be created by its first use; the
  callback `store_status/0` is the read-only form).
  """
  @spec store_status(keyword()) :: :ok | {:error, atom()}
  def store_status(opts) do
    env_reader = env_reader(opts)

    case configured_dir(env_reader) do
      {:ok, dir} -> status_of(dir, env_reader, opts)
      :error -> {:error, :not_configured}
    end
  end

  @impl true
  def store_status, do: store_status(read_only: true)

  @store_id_label "samen:kms:store-id:v1"

  @doc """
  The identity of this key store (the `Samen.Kms` callback `store_id/0`): the HMAC-SHA256 of a fixed label under
  `master.key`, in lower-case hex. It cannot be computed without `master.key` and does not reveal it; two directories made by
  `Samen.Kms.KeyDir.create_master_key!/1` have two identities, and a copy of a directory has the identity of the original.
  A store that cannot be vouched for (`store_status/1`) answers `{:error, :unavailable}`. The callback form creates nothing.
  Options: `:create?` (outside production, create the store the way its first use does, so the first key of a development
  database can be bound to it), `:env_reader` (the `Samen.Kms.prod?/1` seam).
  """
  @spec store_id(keyword()) :: {:ok, String.t()} | {:error, :unavailable}
  def store_id(opts) do
    guard = if opts[:create?], do: &guarded/2, else: &guarded_read/2

    guard.(Keyword.take(opts, [:env_reader]), fn ->
      with {:ok, master} <- master(), do: {:ok, id_of(master)}
    end)
  end

  @doc false
  # the identity of the store whose `master.key` this is
  def id_of(master), do: :hmac |> :crypto.mac(:sha256, master, @store_id_label) |> Base.encode16(case: :lower)

  @impl true
  def store_id, do: store_id([])

  @doc """
  Whether the configured key directory exists with a regular `master.key` and a `subjects/` directory. Read-only. Outside
  production a store that is not there yet reads as healthy in `store_status/0` (its first use creates it) and answers
  `:absent` for every subject; `Samen.Kms.Reconcile` asks this as well, so a store that is not there is never read as
  "every key is lost".
  """
  @spec store_present?((-> atom())) :: boolean()
  def store_present?(env_reader \\ &Mix.env/0) do
    case configured_dir(env_reader) do
      {:ok, dir} -> File.regular?(Path.join(dir, "master.key")) and File.dir?(Path.join(dir, "subjects"))
      :error -> false
    end
  end

  # Only the lookup of the directory answers `:not_configured`: any other raise is not a configuration finding.
  defp configured_dir(env_reader) do
    {:ok, key_dir(env_reader)}
  rescue
    RuntimeError -> :error
  end

  defp status_of(dir, env_reader, opts) do
    with :ok <- check_identity(dir) do
      case prepare(dir, env_reader, opts) do
        :ready ->
          with :ok <- check_master_file(dir), do: check_subjects_dir(dir)

        :on_first_use ->
          :ok

        {:error, _cause} = error ->
          error
      end
    end
  end

  defp check_identity(dir, stat \\ &File.stat/1) do
    case :persistent_term.get(@identity_key, nil) do
      {^dir, dev, ino, mdev, mino} ->
        with :ok <- same_directory(dir, dev, ino, stat), do: same_master(dir, mdev, mino, stat)

      _not_pinned_here ->
        :ok
    end
  end

  defp same_directory(dir, dev, ino, stat) do
    case stat.(dir) do
      {:ok, %File.Stat{major_device: ^dev, inode: ^ino, type: :directory}} -> :ok
      {:ok, %File.Stat{}} -> {:error, :directory_replaced}
      {:error, :enoent} -> {:error, :directory_missing}
      {:error, _} -> {:error, :unreadable}
    end
  end

  # A master key that is gone is reported by `check_master_file/1`; one that is another file is not the verified one.
  defp same_master(dir, mdev, mino, stat) do
    case stat.(Path.join(dir, "master.key")) do
      {:ok, %File.Stat{major_device: ^mdev, inode: ^mino}} -> :ok
      {:ok, %File.Stat{}} -> {:error, :directory_replaced}
      {:error, _} -> :ok
    end
  end

  # Outside production a store that is not there yet is created by its first use (`init!/2`), unless it holds subject
  # keys: a development store does not get a new master key beside existing keys. A store whose `master.key` and
  # `subjects/` exist is left exactly as it is (`init!/2` also sets the directory modes). A read-only status creates
  # nothing.
  defp prepare(dir, env_reader, opts) do
    cond do
      Samen.Kms.prod?(env_reader) -> :ready
      File.regular?(Path.join(dir, "master.key")) and File.dir?(Path.join(dir, "subjects")) -> :ready
      holds_subject_keys?(dir) -> :ready
      Keyword.get(opts, :read_only, false) and master_unusable?(dir) -> :ready
      opts[:read_only] -> :on_first_use
      true -> create_store(env_reader, opts)
    end
  end

  # A `master.key` that is there and is not a regular 32-byte file is reported by a read-only status, which creates
  # nothing that could set it right.
  defp master_unusable?(dir) do
    case File.stat(Path.join(dir, "master.key")) do
      {:ok, %File.Stat{type: :regular, size: 32}} -> false
      {:ok, %File.Stat{}} -> true
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  defp create_store(env_reader, opts) do
    init!(env_reader, Keyword.take(opts, [:now]))
    :ready
  rescue
    _ in File.Error -> {:error, :unreadable}
  end

  defp holds_subject_keys?(dir) do
    case File.ls(Path.join(dir, "subjects")) do
      {:ok, names} -> Enum.any?(names, &String.ends_with?(&1, ".dek"))
      {:error, _} -> false
    end
  end

  defp check_master_file(dir) do
    case File.stat(Path.join(dir, "master.key")) do
      {:ok, %File.Stat{type: :regular, size: 32}} -> :ok
      {:ok, %File.Stat{type: :regular}} -> {:error, :master_wrong_size}
      {:ok, %File.Stat{}} -> {:error, :master_missing}
      {:error, :enoent} -> {:error, :master_missing}
      {:error, _} -> {:error, :unreadable}
    end
  end

  defp check_subjects_dir(dir) do
    case File.stat(Path.join(dir, "subjects")) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{}} -> {:error, :subjects_missing}
      {:error, :enoent} -> {:error, :subjects_missing}
      {:error, _} -> {:error, :unreadable}
    end
  end

  # The `Samen.Kms.prod?/1` seam of an option list: the build's own environment unless the caller names one.
  defp env_reader(opts), do: opts[:env_reader] || (&Mix.env/0)

  # The readers (`attest`, `unwrap`, `key_material_present?`, `list_active_subjects`) never create the store: only
  # `generate_subject_key/2` and `shred/2` do.
  defp guarded_read(opts, fun), do: guarded(Keyword.put(opts, :read_only, true), fun)

  # An unhealthy store answers like every other read failure of the store: unavailable, with the cause in the log.
  defp guarded(opts, fun) do
    case store_status(opts) do
      :ok -> fun.()
      {:error, cause} -> unavailable(Path.join(key_dir(env_reader(opts)), "master.key"), cause)
    end
  end

  @doc """
  Initialize the key store (idempotent). Outside production it creates the directory (mode 0700), `subjects/` (mode
  0700) and the development master key when absent; the master key appears whole, owner-only, or not at all. The first
  initialisation of a directory in this runtime also removes the temporary files older than ten minutes that a
  stopped writer left (`sweep_stale_temps/1`) and finishes the erasures that stopped half way
  (`finish_interrupted_erasures/1`). In production it creates nothing.
  """
  @spec init!((-> atom()), keyword()) :: :ok
  def init!(env_reader \\ &Mix.env/0, opts \\ []) do
    dir = key_dir(env_reader)

    if Samen.Kms.prod?(env_reader) do
      :ok
    else
      subjects = Path.join(dir, "subjects")
      File.mkdir_p!(subjects)
      File.chmod!(dir, 0o700)
      File.chmod!(subjects, 0o700)

      master_path = Path.join(dir, "master.key")

      # Linked from a complete temporary file: an existing master key is never replaced, even by a concurrent first
      # use, and no reader sees a short one.
      if not File.exists?(master_path) do
        case put_new(master_path, Crypto.generate_dek(), opts) do
          r when r in [:ok, {:error, :eexist}] -> :ok
          {:error, {:write_failed, reason}} -> raise File.Error, reason: reason, action: "write", path: master_path
        end
      end

      swept = {__MODULE__, :swept, dir}

      if not :persistent_term.get(swept, false) do
        finish_interrupted_erasures(opts)
        sweep_dirs(dir, opts[:now] || System.os_time(:second))
        :persistent_term.put(swept, true)
      end

      :ok
    end
  end

  @doc """
  Remove the temporary files (`*.tmp`) in the key directory and in `subjects/` that are older than ten minutes: they
  belong to a writer that stopped. A newer one may belong to a live writer and is kept. Option `:now` is the clock in
  seconds.
  """
  @spec sweep_stale_temps(keyword()) :: :ok
  def sweep_stale_temps(opts \\ []) do
    sweep_dirs(key_dir(), opts[:now] || System.os_time(:second))
  end

  defp sweep_dirs(dir, now), do: KeyDir.sweep_stale_temps(dir, now)

  @doc """
  Finish every erasure that stopped half way: for each tombstone, remove the subject's key and temporary files
  (`Samen.Kms.KeyDir.finish_erasures/2`). A tombstone is the record of erasure; the store does this when it is
  initialised. Raises when a removal fails.
  """
  @spec finish_interrupted_erasures(keyword()) :: :ok
  def finish_interrupted_erasures(opts \\ []) do
    case KeyDir.finish_erasures(key_dir(), opts) do
      {:ok, _finished} -> :ok
      {:error, _rule, message} -> raise message
    end
  end

  @doc """
  Simulate a key-store/KMS outage (RQ4). When `true`, all store reads resolve
  against a nonexistent path so `unwrap/1` fails closed with `:unavailable`.

  Used by red-path tests only. Always reset to `false` in test teardown.
  """
  @spec simulate_outage(boolean()) :: :ok
  def simulate_outage(bool) when is_boolean(bool) do
    :persistent_term.put(@outage_key, bool)
    :ok
  end

  defp outage?, do: :persistent_term.get(@outage_key, false)

  defp effective_dir do
    if outage?() do
      # Point at a path that cannot exist — models the store being unreachable.
      Path.join(
        System.tmp_dir!(),
        "samen_core_keystore__UNREACHABLE__#{:erlang.unique_integer()}"
      )
    else
      key_dir()
    end
  end

  defp master do
    path = Path.join(effective_dir(), "master.key")

    case File.read(path) do
      {:ok, <<k::binary-size(32)>>} -> {:ok, k}
      {:ok, _bad} -> {:error, :unavailable}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp dek_path(subject_id), do: Path.join([key_dir(), "subjects", "#{subject_id}.dek"])
  defp tomb_path(subject_id), do: Path.join([key_dir(), "subjects", "#{subject_id}.tombstone"])

  defp eff_dek_path(subject_id),
    do: Path.join([effective_dir(), "subjects", "#{subject_id}.dek"])

  @impl true
  def generate_subject_key(subject_id), do: generate_subject_key(subject_id, [])

  @doc """
  `generate_subject_key/1` with options. A subject that already has a key gets the stored wrapped key back; a subject
  with a tombstone gets `{:error, :shredded}`; an id that is not a valid subject name gets `{:error,
  :invalid_subject}`; a store that cannot be written gets `{:error, :unavailable}` and a log line naming the
  directory. Test seams: `:before_read` (called before an existing key is read), `:before_create` (called with the final path before any file is written), `:after_create` (the temporary file exists, still open to everyone its umask allows),
  `:after_open` (owner-only and empty), `:after_write` (written and synced, before the link), each called with the
  temporary file's path; `:open` and `:link` replace the file open and the hard link; `:before_recheck` (called after the
  key is written and before the store's identity is checked again, which is what the answer waits for) and `:stat`
  (a one-argument function replacing `File.stat/1` in that second check).
  """
  @spec generate_subject_key(String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate_subject_key(subject_id, opts) do
    with :ok <- Samen.Kms.check_subject(subject_id) do
      guarded([], fn ->
        init!()

        with {:ok, master} <- master() do
          create_or_read(subject_id, master, opts)
        end
      end)
    end
  end

  defp create_or_read(subject_id, master, opts) do
    dek = dek_path(subject_id)

    case name_state(tomb_path(subject_id), opts) do
      :there ->
        {:error, :shredded}

      {:cannot_tell, reason} ->
        unavailable(tomb_path(subject_id), reason)

      :not_there ->
        # `lstat`: a link or any other non-regular file at the key's name is never followed or replaced.
        case File.lstat(dek) do
          {:ok, %File.Stat{type: :regular}} -> read_existing(subject_id, opts)
          {:ok, %File.Stat{}} -> unavailable(dek, :not_a_regular_file)
          {:error, :enoent} -> create(subject_id, master, opts)
          {:error, reason} -> unavailable(dek, reason)
        end
    end
  end

  defp create(subject_id, master, opts) do
    wrapped = Crypto.wrap(master, Crypto.generate_dek())

    case put_new(dek_path(subject_id), wrapped, opts) do
      :ok -> with({:ok, written} <- confirm_not_erased(subject_id, wrapped, opts), do: recheck_written(subject_id, written, opts))
      # Another writer created the key first: its key is the one.
      {:error, :eexist} -> read_existing(subject_id, opts)
      # A shred that finished meanwhile removed this creator's temporary file: the subject is erased.
      {:error, {:write_failed, :enoent}} -> erased_or_failed(subject_id, dek_path(subject_id), :enoent)
      {:error, {:write_failed, reason}} -> write_failed(dek_path(subject_id), reason)
    end
  end

  # The identity of the store is checked once more after a key is written and before it is answered as written. A key
  # that is not the verified store's is not answered. The file just written is removed only when the directory at the
  # path is provably not the verified one and the file there is the one just written; any other failure leaves it.
  defp recheck_written(subject_id, wrapped, opts) do
    if hook = opts[:before_recheck], do: hook.()

    case recheck_identity(opts) do
      :ok ->
        {:ok, wrapped}

      {:error, cause} ->
        path = dek_path(subject_id)
        if replaced_directory?(opts) and File.read(path) == {:ok, wrapped}, do: File.rm(path)
        unavailable(path, cause)
    end
  end

  defp recheck_identity(opts) do
    case configured_dir(env_reader(opts)) do
      {:ok, dir} -> check_identity(dir, opts[:stat] || (&File.stat/1))
      :error -> {:error, :not_configured}
    end
  end

  # The directory at the verified path was read and is another directory than the pinned one.
  defp replaced_directory?(opts) do
    case :persistent_term.get(@identity_key, nil) do
      {dir, dev, ino, _mdev, _mino} ->
        same_directory(dir, dev, ino, opts[:stat] || (&File.stat/1)) == {:error, :directory_replaced}

      _no_pin ->
        false
    end
  end

  # The stored key, read once. A key that is gone when it is read was removed by a shred (the tombstone says so) or is
  # missing without a record, which is an unavailable store.
  defp read_existing(subject_id, opts) do
    dek = dek_path(subject_id)
    if hook = opts[:before_read], do: hook.()

    with {:ok, %File.Stat{type: :regular}} <- File.lstat(dek),
         {:ok, wrapped} <- File.read(dek) do
      {:ok, wrapped}
    else
      {:error, :enoent} ->
        if File.exists?(tomb_path(subject_id)), do: {:error, :shredded}, else: unavailable(dek, :enoent)

      {:error, reason} ->
        unavailable(dek, reason)

      {:ok, %File.Stat{}} ->
        unavailable(dek, :not_a_regular_file)
    end
  end

  defp unavailable(path, cause) when is_atom(cause) do
    Logger.error("[Samen.Kms] key store unavailable dir=#{Path.dirname(path)} cause=#{cause}")
    Samen.Observability.Failure.report(:kms_key_read, nil, cause)
    {:error, :unavailable}
  end

  defp erased_or_failed(subject_id, path, reason) do
    if File.exists?(tomb_path(subject_id)), do: {:error, :shredded}, else: write_failed(path, reason)
  end

  # A creator links its key, then looks for a tombstone; a shred links its tombstone, then removes the key: one of
  # the two always sees the other, so an erased subject is left with no key.
  defp confirm_not_erased(subject_id, wrapped, opts) do
    if File.exists?(tomb_path(subject_id)) do
      with :ok <- destroy_key(subject_id, opts), do: {:error, :shredded}
    else
      {:ok, wrapped}
    end
  end

  # The one way a key, a tombstone or the development master key reaches its name: written whole to a temporary file
  # in the same directory (exclusive, owner-only before the first byte, synced), then hard-linked to `path`, which
  # fails with `:eexist` while `path` exists. The temporary file is removed on every exit. Returns `:ok`,
  # `{:error, :eexist}` or `{:error, {:write_failed, posix}}`.
  @doc false
  def put_file(path, bytes), do: put_new(path, bytes, [])

  defp put_new(path, bytes, opts) do
    tmp = "#{path}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}#{@tmp_suffix}"
    open = opts[:open] || (&:file.open/2)
    if hook = opts[:before_create], do: hook.(path)

    case open.(String.to_charlist(tmp), [:write, :binary, :exclusive]) do
      {:ok, io} ->
        try do
          write_whole(io, tmp, path, bytes, opts)
        after
          _ = :file.close(io)
          File.rm(tmp)
        end

      {:error, reason} ->
        {:error, {:write_failed, reason}}
    end
  end

  defp write_whole(io, tmp, path, bytes, opts) do
    link = opts[:link] || (&:file.make_link/2)
    if hook = opts[:after_create], do: hook.(tmp)

    with :ok <- File.chmod(tmp, 0o600),
         _ = if(hook = opts[:after_open], do: hook.(tmp)),
         :ok <- :file.write(io, bytes),
         :ok <- :file.sync(io),
         :ok <- :file.close(io),
         _ = if(hook = opts[:after_write], do: hook.(tmp)) do
      case link.(String.to_charlist(tmp), String.to_charlist(path)) do
        :ok ->
          _ = KeyDir.sync_dir(Path.dirname(path))
          :ok

        {:error, :eexist} ->
          {:error, :eexist}

        {:error, reason} ->
          {:error, {:write_failed, reason}}
      end
    else
      {:error, reason} -> {:error, {:write_failed, reason}}
    end
  end

  # A write that did not happen: the store is unavailable. The report names the directory and the cause, never the
  # subject.
  defp write_failed(path, reason) do
    cause = if is_atom(reason), do: reason, else: :unknown

    Logger.error("[Samen.Kms] key store write failed dir=#{Path.dirname(path)} cause=#{cause}")
    Samen.Observability.Failure.report_write(:kms_key_write, nil, cause)
    {:error, :unavailable}
  end

  # Remove the temporary files of this subject's key and tombstone (`<id>.dek.<16 hex>.tmp`,
  # `<id>.tombstone.<16 hex>.tmp`): one listing, an exact name pattern.
  defp remove_temps(subject_id) do
    dir = Path.join(key_dir(), "subjects")
    pattern = Regex.compile!("\\A#{Regex.escape(subject_id)}\\.(dek|tombstone)\\.[0-9a-f]{16}\\.tmp\\z")

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names, Regex.match?(pattern, name), do: File.rm(Path.join(dir, name))
        :ok

      _ ->
        :ok
    end
  end

  @impl true
  def unwrap(subject_id), do: unwrap(subject_id, [])

  @doc "`unwrap/1` with the options of the module doc (\"Telling no key from cannot tell\")."
  @spec unwrap(String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def unwrap(subject_id, opts) do
    cond do
      Samen.Kms.check_subject(subject_id) != :ok ->
        {:error, :invalid_subject}

      outage?() ->
        {:error, :unavailable}

      true ->
        guarded_read(opts, fn -> unwrap_checked(subject_id, opts) end)
    end
  end

  defp unwrap_checked(subject_id, opts) do
    case name_state(tomb_path(subject_id), opts) do
      :there ->
        {:error, :shredded}

      {:cannot_tell, reason} ->
        unavailable(tomb_path(subject_id), reason)

      :not_there ->
        with {:ok, master} <- master(),
             {:ok, wrapped} <- read_dek(subject_id, opts) do
          Crypto.unwrap(master, wrapped)
        end
    end
  end

  defp read_dek(subject_id, opts) do
    case name_state(eff_dek_path(subject_id), opts) do
      :not_there ->
        if outage?(), do: {:error, :unavailable}, else: {:error, :absent}

      {:cannot_tell, reason} ->
        unavailable(eff_dek_path(subject_id), reason)

      :there ->
        case File.read(eff_dek_path(subject_id)) do
          {:ok, wrapped} -> {:ok, wrapped}
          {:error, :enoent} -> {:error, :absent}
          {:error, reason} -> unavailable(eff_dek_path(subject_id), reason)
        end
    end
  end

  # The one rule for a key or tombstone name: `:there` (a regular file), `:not_there` (`:enoent`), or
  # `{:cannot_tell, reason}` (any other answer). In a production build a missing `subjects/` directory is `cannot_tell`.
  defp name_state(path, opts) do
    lstat = opts[:lstat] || (&File.lstat/1)

    case lstat.(path) do
      {:ok, %File.Stat{type: :regular}} -> :there
      {:ok, %File.Stat{}} -> {:cannot_tell, :not_a_regular_file}
      {:error, :enoent} -> not_there_or_no_store(path, lstat, opts)
      {:error, reason} when is_atom(reason) -> {:cannot_tell, reason}
    end
  end

  defp not_there_or_no_store(path, lstat, opts) do
    if Samen.Kms.prod?(opts[:env_reader] || (&Mix.env/0)) do
      case lstat.(Path.dirname(path)) do
        {:ok, %File.Stat{type: :directory}} -> :not_there
        {:ok, %File.Stat{}} -> {:cannot_tell, :subjects_not_a_directory}
        {:error, reason} when is_atom(reason) -> {:cannot_tell, reason}
      end
    else
      :not_there
    end
  end

  @impl true
  def shred(subject_id), do: shred(subject_id, [])

  @doc """
  `shred/1` with options. Test seams: `:after_tombstone_check` is called once no tombstone has been found, before the
  key is looked for; `:after_write` (and `:after_create`, `:after_open`, `:open`, `:link`, as for
  `generate_subject_key/2`) concern the temporary tombstone file; `:after_tombstone` is called once the tombstone is
  in place and before the key is removed.
  """
  @spec shred(String.t(), keyword()) :: {:ok, Samen.Kms.attestation()} | {:error, term()}
  def shred(subject_id, opts) do
    with :ok <- Samen.Kms.check_subject(subject_id) do
      guarded(opts, fn -> subject_id |> shred_checked(opts) |> recheck_answer(subject_id, opts) end)
    end
  end

  # The identity of the store is checked once more after the key is destroyed and before it is answered as destroyed.
  # A shred that answers `{:error, :absent}` is also an answer about the store, so it is checked the same way.
  defp recheck_answer({:ok, _attestation} = answer, subject_id, opts), do: rechecked(answer, subject_id, opts)
  defp recheck_answer({:error, :absent} = answer, subject_id, opts), do: rechecked(answer, subject_id, opts)
  defp recheck_answer(other, _subject_id, _opts), do: other

  defp rechecked(answer, subject_id, opts) do
    case recheck_identity(opts) do
      :ok -> answer
      {:error, cause} -> unavailable(tomb_path(subject_id), cause)
    end
  end

  defp shred_checked(subject_id, opts) do
    init!(env_reader(opts))
    now = DateTime.utc_now()

    # Already shredded: finish the removal if a stopped shred left the key behind, then return the attestation
    # already recorded.
    case name_state(tomb_path(subject_id), opts) do
      :there ->
        finish_shred(subject_id, now, opts)

      {:cannot_tell, reason} ->
        unavailable(tomb_path(subject_id), reason)

      :not_there ->
        if hook = opts[:after_tombstone_check], do: hook.()
        shred_unmarked(subject_id, now, opts)
    end
  end

  defp shred_unmarked(subject_id, now, opts) do
    case name_state(dek_path(subject_id), opts) do
      :there ->
        shred_live(subject_id, now, opts)

      {:cannot_tell, reason} ->
        unavailable(dek_path(subject_id), reason)

      :not_there ->
        # Another shred recorded its tombstone and removed the key while this one looked: its attestation is the one.
        case name_state(tomb_path(subject_id), opts) do
          :there -> finish_shred(subject_id, now, opts)
          {:cannot_tell, reason} -> unavailable(tomb_path(subject_id), reason)
          :not_there -> {:error, :absent}
        end
    end
  end

  defp finish_shred(subject_id, now, opts) do
    with :ok <- destroy_key(subject_id, opts),
         {:ok, tomb} <- read_tombstone(subject_id) do
      {:ok, Map.put(tomb, :checked_at, now)}
    else
      {:error, reason} when is_atom(reason) and reason != :key_material_not_destroyed ->
        unavailable(tomb_path(subject_id), reason)

      error ->
        error
    end
  end

  defp shred_live(subject_id, now, opts) do
    attestation_id = "file-" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
    tomb = tomb_path(subject_id)

    # 1. The positive tombstone first: from here on the subject is erased, whatever happens next.
    attestation = %{
      subject_id: subject_id,
      state: :shredded,
      destroyed_at: DateTime.to_iso8601(now),
      attestation_id: attestation_id,
      km_version: nil
    }

    case put_new(tomb, Jason.encode!(attestation), opts) do
      :ok ->
        if hook = opts[:after_tombstone], do: hook.()

        # 2. Destroy the ONLY wrapped copy of the DEK. Final: no PITR here.
        with :ok <- destroy_key(subject_id, opts) do
          {:ok, to_attestation(attestation, now)}
        end

      # Another shred recorded the tombstone first: its attestation is the one.
      {:error, :eexist} ->
        finish_shred(subject_id, now, opts)

      # Another shred finished meanwhile and removed this one's temporary file: its attestation is the one.
      {:error, {:write_failed, :enoent}} ->
        if File.exists?(tomb), do: finish_shred(subject_id, now, opts), else: write_failed(tomb, :enoent)

      {:error, {:write_failed, reason}} ->
        write_failed(tomb, reason)
    end
  end

  # Remove the wrapped key (and any temporary file of this subject), make the removal durable by syncing the
  # directory, then confirm it is gone.
  defp destroy_key(subject_id, opts) do
    dek = dek_path(subject_id)
    sync = opts[:sync] || (&KeyDir.sync_dir/1)

    _ = File.rm(dek)
    remove_temps(subject_id)
    synced = sync.(Path.dirname(dek))

    if File.exists?(dek) or synced != :ok, do: {:error, :key_material_not_destroyed}, else: :ok
  end

  @impl true
  def key_material_present?(subject_id), do: key_material_present?(subject_id, [])

  @doc "`key_material_present?/1` with the options of the module doc (\"Telling no key from cannot tell\")."
  @spec key_material_present?(String.t(), keyword()) :: boolean()
  def key_material_present?(subject_id, opts) do
    # An id that names no file is reported as present: it is never read as destroyed. So is a name that cannot be
    # looked at: only `:enoent` in a store that can be seen reads as destroyed.
    # A store that cannot be vouched for (`store_status/1`) cannot say a key is gone either.
    if Samen.Kms.valid_subject?(subject_id) and store_status(Keyword.put(opts, :read_only, true)) == :ok,
      do: name_state(dek_path(subject_id), opts) != :not_there,
      else: true
  end

  @impl true
  def attest(subject_id), do: attest(subject_id, [])

  @doc "`attest/1` with the options of the module doc (\"Telling no key from cannot tell\")."
  @spec attest(String.t(), keyword()) :: {:ok, Samen.Kms.attestation()} | {:error, term()}
  def attest(subject_id, opts) do
    with :ok <- Samen.Kms.check_subject(subject_id), do: guarded_read(opts, fn -> do_attest(subject_id, opts) end)
  end

  defp do_attest(subject_id, opts) do
    now = DateTime.utc_now()

    with {:ok, att} <- attestation(subject_id, opts) do
      {:ok, Map.put(att, :checked_at, now)}
    end
  end

  defp attestation(subject_id, opts) do
    case name_state(tomb_path(subject_id), opts) do
      :there ->
        case read_tombstone(subject_id) do
          {:ok, tomb} -> {:ok, Map.take(tomb, [:subject_id, :state, :destroyed_at, :attestation_id, :km_version])}
          {:error, reason} -> unavailable(tomb_path(subject_id), reason)
        end

      :not_there ->
        dek_attestation(subject_id, opts)

      {:cannot_tell, reason} ->
        unavailable(tomb_path(subject_id), reason)
    end
  end

  defp dek_attestation(subject_id, opts) do
    case name_state(dek_path(subject_id), opts) do
      :there ->
        {:ok, %{subject_id: subject_id, state: :active, destroyed_at: nil, attestation_id: nil, km_version: "dev-file-v1"}}

      :not_there ->
        {:ok, %{subject_id: subject_id, state: :absent, destroyed_at: nil, attestation_id: nil, km_version: nil}}

      {:cannot_tell, reason} ->
        unavailable(dek_path(subject_id), reason)
    end
  end

  @impl true
  def backups_disabled?, do: backups_disabled?(&Mix.env/0)

  @doc """
  Whether the key directory is excluded from backups. Outside production it is a development directory that nothing
  backs up. A production build keeps it on durable storage that the operator backs up with the database, so it is
  never claimed excluded: `Samen.Vault.backup_exposure/2` states when an erasure is complete with respect to those
  backups. `env_reader` is the `Samen.Kms.prod?/1` seam.
  """
  @spec backups_disabled?((-> atom())) :: boolean()
  def backups_disabled?(env_reader), do: not Samen.Kms.prod?(env_reader)

  @impl true
  def pseudonym(subject_id, target_subject_id) do
    case unwrap(subject_id) do
      {:ok, dek} -> {:ok, Crypto.pseudonym(dek, target_subject_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_active_subjects, do: list_active_subjects([])

  @doc "`c:Samen.Kms.list_active_subjects/0` with the options of the module doc (`:env_reader`)."
  @spec list_active_subjects(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def list_active_subjects(opts), do: guarded_read(opts, fn -> list_active() end)

  @impl true
  def list_shredded_subjects, do: list_shredded_subjects([])

  @doc "`c:Samen.Kms.list_shredded_subjects/0` with the options of the module doc (`:env_reader`)."
  @spec list_shredded_subjects(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def list_shredded_subjects(opts), do: guarded_read(opts, fn -> list_shredded() end)

  defp list_shredded do
    case File.ls(Path.join(key_dir(), "subjects")) do
      {:ok, names} -> {:ok, for(name <- names, String.ends_with?(name, ".tombstone"), do: String.replace_suffix(name, ".tombstone", ""))}
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp list_active do
    subjects_dir = Path.join(key_dir(), "subjects")

    case File.ls(subjects_dir) do
      {:ok, entries} ->
        active =
          entries
          |> Enum.filter(&String.ends_with?(&1, ".dek"))
          |> Enum.map(&String.replace_suffix(&1, ".dek", ""))
          # A subject with a tombstone is shredded even if a .dek somehow lingers;
          # key on the ADAPTER's own live/shredded state, not just file presence.
          |> Enum.reject(fn id -> File.exists?(tomb_path(id)) end)

        {:ok, active}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The recorded tombstone, or a reason it cannot be had (an atom): unreadable, not JSON, or not a tombstone.
  defp read_tombstone(subject_id) do
    with {:ok, bytes} <- File.read(tomb_path(subject_id)),
         {:ok, %{state: state, destroyed_at: destroyed_at} = map} when state in ["shredded", "active", "absent"] <-
           Jason.decode(bytes, keys: :atoms) do
      {:ok, %{map | state: normalize_state(state), destroyed_at: normalize_dt(destroyed_at)}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :tombstone_undecodable}
    end
  end

  defp normalize_state("shredded"), do: :shredded
  defp normalize_state("active"), do: :active
  defp normalize_state("absent"), do: :absent

  defp normalize_dt(nil), do: nil

  defp normalize_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> iso
    end
  end

  defp normalize_dt(%DateTime{} = dt), do: dt

  defp to_attestation(map, now) do
    %{
      subject_id: map.subject_id,
      state: :shredded,
      destroyed_at: now,
      attestation_id: map.attestation_id,
      km_version: nil,
      checked_at: now
    }
  end
end
