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
  @variable "SAMEN_KMS_KEY_DIR"
  @tmp_suffix ".tmp"
  @stale_tmp_seconds 600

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
  keeps using exactly the directory that was checked.
  """
  @spec prod_readiness(keyword()) :: :ok | {:error, atom(), String.t()}
  def prod_readiness(opts \\ []) do
    case KeyDir.check(configured_key_dir(), opts) do
      {:ok, verified} ->
        :persistent_term.put(@verified_key, verified)
        sweep_dirs([verified, Path.join(verified, "subjects")], System.os_time(:second))
        :ok

      error ->
        error
    end
  end

  @doc false
  @spec clear_verified_dir() :: :ok
  def clear_verified_dir do
    :persistent_term.erase(@verified_key)
    :ok
  end

  @doc """
  Initialize the key store (idempotent). Outside production it creates the directory (mode 0700), `subjects/` (mode
  0700) and the development master key when absent; the master key appears whole, owner-only, or not at all. The first
  initialisation of a directory in this runtime also removes the temporary files older than ten minutes that a
  stopped writer left (`sweep_stale_temps/1`). In production it creates nothing.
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
        sweep_dirs([dir, subjects], opts[:now] || System.os_time(:second))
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
    dir = key_dir()
    sweep_dirs([dir, Path.join(dir, "subjects")], opts[:now] || System.os_time(:second))
  end

  defp sweep_dirs(dirs, now) do
    cutoff = now - @stale_tmp_seconds

    for dir <- dirs, {:ok, names} <- [File.ls(dir)], name <- names, String.ends_with?(name, @tmp_suffix) do
      path = Path.join(dir, name)

      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, mtime: mtime}} when mtime < cutoff -> File.rm(path)
        _ -> :ok
      end
    end

    :ok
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
  directory. Test seams: `:before_create` (called with the final path before any file is written), `:after_create` (the temporary file exists, still open to everyone its umask allows),
  `:after_open` (owner-only and empty), `:after_write` (written and synced, before the link), each called with the
  temporary file's path; `:open` and `:link` replace the file open and the hard link.
  """
  @spec generate_subject_key(String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate_subject_key(subject_id, opts) do
    with :ok <- Samen.Kms.check_subject(subject_id) do
      init!()

      with {:ok, master} <- master() do
        create_or_read(subject_id, master, opts)
      end
    end
  end

  defp create_or_read(subject_id, master, opts) do
    cond do
      File.exists?(tomb_path(subject_id)) ->
        {:error, :shredded}

      File.exists?(dek_path(subject_id)) ->
        case File.read(dek_path(subject_id)) do
          {:ok, wrapped} -> {:ok, wrapped}
          {:error, _} -> {:error, :unavailable}
        end

      true ->
        wrapped = Crypto.wrap(master, Crypto.generate_dek())

        case put_new(dek_path(subject_id), wrapped, opts) do
          :ok -> confirm_not_erased(subject_id, wrapped)
          # Another writer created the key first: its key is the one.
          {:error, :eexist} -> create_or_read(subject_id, master, opts)
          # A shred that finished meanwhile removed this creator's temporary file: the subject is erased.
          {:error, {:write_failed, :enoent}} -> erased_or_failed(subject_id, dek_path(subject_id), :enoent)
          {:error, {:write_failed, reason}} -> write_failed(dek_path(subject_id), reason)
        end
    end
  end

  defp erased_or_failed(subject_id, path, reason) do
    if File.exists?(tomb_path(subject_id)), do: {:error, :shredded}, else: write_failed(path, reason)
  end

  # A creator links its key, then looks for a tombstone; a shred links its tombstone, then removes the key: one of
  # the two always sees the other, so an erased subject is left with no key.
  defp confirm_not_erased(subject_id, wrapped) do
    if File.exists?(tomb_path(subject_id)) do
      with :ok <- destroy_key(subject_id), do: {:error, :shredded}
    else
      {:ok, wrapped}
    end
  end

  # The one way a key, a tombstone or the development master key reaches its name: written whole to a temporary file
  # in the same directory (exclusive, owner-only before the first byte, synced), then hard-linked to `path`, which
  # fails with `:eexist` while `path` exists. The temporary file is removed on every exit. Returns `:ok`,
  # `{:error, :eexist}` or `{:error, {:write_failed, posix}}`.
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
          sync_dir(Path.dirname(path))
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

  # Make the new directory entry durable. Best effort: a file system that cannot sync a directory still holds the
  # file whole.
  defp sync_dir(dir) do
    case :file.open(String.to_charlist(dir), [:read, :directory]) do
      {:ok, io} ->
        _ = :file.sync(io)
        :file.close(io)

      _ ->
        :ok
    end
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
  def unwrap(subject_id) do
    cond do
      Samen.Kms.check_subject(subject_id) != :ok ->
        {:error, :invalid_subject}

      outage?() ->
        {:error, :unavailable}

      File.exists?(tomb_path(subject_id)) ->
        {:error, :shredded}

      true ->
        with {:ok, master} <- master(),
             {:ok, wrapped} <- read_dek(subject_id) do
          Crypto.unwrap(master, wrapped)
        end
    end
  end

  defp read_dek(subject_id) do
    case File.read(eff_dek_path(subject_id)) do
      {:ok, wrapped} -> {:ok, wrapped}
      {:error, :enoent} -> if outage?(), do: {:error, :unavailable}, else: {:error, :absent}
      {:error, _} -> {:error, :unavailable}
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
      init!()
      now = DateTime.utc_now()

      # Already shredded: finish the removal if a stopped shred left the key behind, then return the attestation
      # already recorded.
      if File.exists?(tomb_path(subject_id)) do
        finish_shred(subject_id, now)
      else
        if hook = opts[:after_tombstone_check], do: hook.()

        cond do
          File.exists?(dek_path(subject_id)) -> shred_live(subject_id, now, opts)
          # Another shred recorded its tombstone and removed the key while this one looked: its attestation is the one.
          File.exists?(tomb_path(subject_id)) -> finish_shred(subject_id, now)
          true -> {:error, :absent}
        end
      end
    end
  end

  defp finish_shred(subject_id, now) do
    with :ok <- destroy_key(subject_id) do
      {:ok, Map.put(read_tombstone!(subject_id), :checked_at, now)}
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
        with :ok <- destroy_key(subject_id) do
          {:ok, to_attestation(attestation, now)}
        end

      # Another shred recorded the tombstone first: its attestation is the one.
      {:error, :eexist} ->
        finish_shred(subject_id, now)

      # Another shred finished meanwhile and removed this one's temporary file: its attestation is the one.
      {:error, {:write_failed, :enoent}} ->
        if File.exists?(tomb), do: finish_shred(subject_id, now), else: write_failed(tomb, :enoent)

      {:error, {:write_failed, reason}} ->
        write_failed(tomb, reason)
    end
  end

  # Remove the wrapped key (and any temporary file of this subject), then confirm it is gone.
  defp destroy_key(subject_id) do
    dek = dek_path(subject_id)

    _ = File.rm(dek)
    remove_temps(subject_id)

    if File.exists?(dek), do: {:error, :key_material_not_destroyed}, else: :ok
  end

  @impl true
  def key_material_present?(subject_id) do
    # An id that names no file is reported as present: it is never read as destroyed.
    if Samen.Kms.valid_subject?(subject_id), do: File.exists?(dek_path(subject_id)), else: true
  end

  @impl true
  def attest(subject_id) do
    with :ok <- Samen.Kms.check_subject(subject_id), do: do_attest(subject_id)
  end

  defp do_attest(subject_id) do
    now = DateTime.utc_now()

    att =
      cond do
        File.exists?(tomb_path(subject_id)) ->
          read_tombstone!(subject_id)
          |> Map.take([:subject_id, :state, :destroyed_at, :attestation_id, :km_version])

        File.exists?(dek_path(subject_id)) ->
          %{
            subject_id: subject_id,
            state: :active,
            destroyed_at: nil,
            attestation_id: nil,
            km_version: "dev-file-v1"
          }

        true ->
          %{
            subject_id: subject_id,
            state: :absent,
            destroyed_at: nil,
            attestation_id: nil,
            km_version: nil
          }
      end

    {:ok, Map.put(att, :checked_at, now)}
  end

  @impl true
  def backups_disabled? do
    # The key store is a plain directory outside Postgres. There is no
    # continuous-backup / PITR facility over it by construction. Production
    # (AwsKmsDynamo) implements this via DescribeContinuousBackups == DISABLED.
    true
  end

  @impl true
  def pseudonym(subject_id, target_subject_id) do
    case unwrap(subject_id) do
      {:ok, dek} -> {:ok, Crypto.pseudonym(dek, target_subject_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def list_active_subjects do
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

  defp read_tombstone!(subject_id) do
    map =
      tomb_path(subject_id)
      |> File.read!()
      |> Jason.decode!(keys: :atoms)

    # JSON serializes :shredded as "shredded" and the DateTime as an ISO8601
    # string; normalize back to the behaviour's attestation shape.
    %{
      map
      | state: normalize_state(map.state),
        destroyed_at: normalize_dt(map.destroyed_at)
    }
  end

  defp normalize_state("shredded"), do: :shredded
  defp normalize_state("active"), do: :active
  defp normalize_state("absent"), do: :absent
  defp normalize_state(s) when is_atom(s), do: s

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
