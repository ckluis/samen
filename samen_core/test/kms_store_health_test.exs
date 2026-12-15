defmodule Samen.KmsStoreHealthTest do
  @moduledoc """
  The key store says honestly whether it is healthy.

  When the key directory is replaced (a different directory at the pinned path) or incomplete (no `master.key`, a short
  one, no `subjects/`), `attest`, `shred`, `unwrap` and `list_active_subjects` answer `{:error, :unavailable}` and
  `key_material_present?` answers `true` (unknown is never "no material"). `/readyz` says so for the running node;
  `mix samen.doctor`, a separate process, reports the configured directory it can see (no `master.key` beside subject
  keys, a master key of the wrong size). An erasure never records itself complete while the person's key is missing and their stored data is live.
  The product says when an erasure is complete with respect to backups of the key directory, from a retention the
  operator declared (`config :samen_core, :kms_key_backup_retention_days`).

  Every test makes its own key directory under the build path; none reads the default one, and none depends on the
  order a directory lists its files or on where the checkout is.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Samen.Erasure
  alias Samen.Erasure.Report
  alias Samen.Kms.FileBacked
  alias Samen.Kms.KeyDir
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  @repo SamenCore.TestRepo
  @base Path.join(Mix.Project.build_path(), "kms_store_health_test")
  @root? match?({"0\n", _}, System.cmd("id", ["-u"]))

  defmodule ProdFileStore do
    @moduledoc false
    # The file-backed store as a production build classifies it (backups of its directory are not excluded by
    # construction), through the adapter behaviour the vault and the oracle read.
    @behaviour Samen.Kms
    alias Samen.Kms.FileBacked

    @impl true
    def generate_subject_key(s), do: FileBacked.generate_subject_key(s)
    @impl true
    def unwrap(s), do: FileBacked.unwrap(s)
    @impl true
    def shred(s), do: FileBacked.shred(s)
    @impl true
    def attest(s), do: FileBacked.attest(s)
    @impl true
    def key_material_present?(s), do: FileBacked.key_material_present?(s)
    @impl true
    def pseudonym(a, b), do: FileBacked.pseudonym(a, b)
    @impl true
    def list_active_subjects, do: FileBacked.list_active_subjects()
    @impl true
    def backups_disabled?, do: FileBacked.backups_disabled?(fn -> :prod end)
  end

  defmodule KeyVanishesKms do
    @moduledoc false
    # The file-backed store whose key for a subject disappears just before `shred/1` runs (after the erasure has
    # recorded its resume marker): the store then answers `:absent`.
    @behaviour Samen.Kms
    alias Samen.Kms.FileBacked

    @impl true
    def generate_subject_key(s), do: FileBacked.generate_subject_key(s)
    @impl true
    def unwrap(s), do: FileBacked.unwrap(s)
    @impl true
    def shred(s) do
      File.rm!(Path.join([Application.fetch_env!(:samen_core, :kms_key_dir), "subjects", s <> ".dek"]))
      FileBacked.shred(s)
    end

    @impl true
    def attest(s), do: FileBacked.attest(s)
    @impl true
    def key_material_present?(s), do: FileBacked.key_material_present?(s)
    @impl true
    def pseudonym(a, b), do: FileBacked.pseudonym(a, b)
    @impl true
    def list_active_subjects, do: FileBacked.list_active_subjects()
    @impl true
    def backups_disabled?, do: true
  end

  defmodule OtherKeyUnreachableKms do
    @moduledoc false
    # The file-backed store that lists one other live subject and cannot unwrap its key (or can, per the test).
    @behaviour Samen.Kms
    alias Samen.Kms.FileBacked

    @impl true
    def generate_subject_key(s), do: FileBacked.generate_subject_key(s)
    @impl true
    def unwrap("other-subject" = s) do
      case Application.get_env(:samen_core, :other_key_answer, :unavailable) do
        :ok -> FileBacked.unwrap(s)
        answer -> {:error, answer}
      end
    end

    def unwrap(s), do: FileBacked.unwrap(s)
    @impl true
    def shred(s), do: FileBacked.shred(s)
    @impl true
    def attest(s), do: FileBacked.attest(s)
    @impl true
    def key_material_present?(s), do: FileBacked.key_material_present?(s)
    @impl true
    def pseudonym(a, b), do: FileBacked.pseudonym(a, b)
    @impl true
    def list_active_subjects do
      with {:ok, ids} <- FileBacked.list_active_subjects(), do: {:ok, ["other-subject" | ids]}
    end

    @impl true
    def backups_disabled?, do: true
  end

  defmodule FileBackedProd do
    @moduledoc false
    # A store whose `store_status/0` reads the key directory as a production build does.
    def store_status, do: Samen.Kms.FileBacked.store_status(env_reader: fn -> :prod end)
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(@repo)

    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)

    mountinfo = Path.join(parent, "mountinfo_ext4")
    File.write!(mountinfo, "36 35 98:0 / / rw,noatime - ext4 src rw\n")
    seams = [temp_roots: [], mountinfo: mountinfo, trusted_root: parent]

    dir = Path.join(parent, "keys")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    :ok = KeyDir.create_master_key(dir, seams)
    File.chmod!(Path.join(dir, "subjects"), 0o700)

    saved = for k <- [:kms_key_dir, :kms_adapter, :kms_key_backup_retention_days], do: {k, Application.get_env(:samen_core, k)}
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    Application.delete_env(:samen_core, :kms_key_backup_retention_days)
    FileBacked.simulate_outage(false)
    FileBacked.clear_verified_dir()

    on_exit(fn ->
      for {k, v} <- saved, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      FileBacked.clear_verified_dir()
      File.rm_rf!(parent)
    end)

    {:ok, parent: parent, dir: dir, seams: seams}
  end

  defp subj, do: "health-#{System.unique_integer([:positive])}"
  defp prod, do: [env_reader: fn -> :prod end]

  # The directory that was pinned is moved away and an empty directory takes its place at the same path.
  defp replace_directory!(parent, dir) do
    moved = Path.join(parent, "keys_moved_away")
    File.rename!(dir, moved)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    moved
  end

  defp kms_status(rows), do: Enum.find(rows, &(&1.plane == "kms")).status

  describe "the pinned key directory is replaced" do
    test "control: the pinned directory is healthy and every answer is the real one", %{dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)

      assert :ok = FileBacked.store_status(prod())
      assert {:ok, %{state: :active}} = FileBacked.attest(s, prod())
      assert {:ok, <<_::binary-size(32)>>} = FileBacked.unwrap(s, prod())
      assert {:ok, [^s]} = FileBacked.list_active_subjects(prod())
      assert FileBacked.key_material_present?(s, prod()) == true
      assert kms_status(Mix.Tasks.Samen.Doctor.report()) == "ready"
      assert File.dir?(dir)
    end

    # The pinned directory is renamed away and another directory is at the same path; `s` had a key in the pinned one.
    #   :empty             an empty directory
    #   :copy              a populated copy: master.key, subjects/ and the key of `s` (other inodes)
    #   :copy_without_key  a populated copy that holds no key for `s`
    defp replaced_store(%{parent: parent, dir: dir, seams: seams}, kind) do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      moved = replace_directory!(parent, dir)

      if kind in [:copy, :copy_without_key] do
        File.rm_rf!(dir)
        File.cp_r!(moved, dir)
        File.chmod!(dir, 0o700)
        if kind == :copy_without_key, do: File.rm!(Path.join([dir, "subjects", s <> ".dek"]))
      end

      s
    end

    defp opts_for(:prod), do: prod()
    defp opts_for(:dev), do: []

    defp listing(dir), do: {File.ls!(dir), File.ls!(Path.join(dir, "subjects"))}

    defp check_attest_unavailable(ctx, env) do
      s = replaced_store(ctx, :copy_without_key)
      opts = opts_for(env)

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.attest(s, opts)
        assert {:error, :unavailable} = FileBacked.attest(subj(), opts)
      end)
    end

    defp check_shred_unavailable(%{dir: dir} = ctx, env) do
      s = replaced_store(ctx, :copy_without_key)
      before = listing(dir)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.shred(s, opts_for(env)) end)
      assert listing(dir) == before
    end

    defp check_unwrap_unavailable(ctx, env) do
      s = replaced_store(ctx, :copy)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, opts_for(env)) end)
    end

    defp check_list_unavailable(ctx, env) do
      replaced_store(ctx, :copy)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.list_active_subjects(opts_for(env)) end)
    end

    defp check_material_true(ctx, env) do
      s = replaced_store(ctx, :copy_without_key)
      assert FileBacked.key_material_present?(s, opts_for(env)) == true
      assert FileBacked.key_material_present?(subj(), opts_for(env)) == true
    end

    test "attest answers :unavailable in a production build, for a known and for an absent subject", ctx, do: check_attest_unavailable(ctx, :prod)
    test "shred answers :unavailable and writes nothing in a production build", ctx, do: check_shred_unavailable(ctx, :prod)
    test "unwrap answers :unavailable in a production build", ctx, do: check_unwrap_unavailable(ctx, :prod)
    test "list_active_subjects answers :unavailable in a production build", ctx, do: check_list_unavailable(ctx, :prod)
    test "key_material_present? is true in a production build: unknown is never no material", ctx, do: check_material_true(ctx, :prod)

    test "attest answers :unavailable in a development build, for a known and for an absent subject", ctx, do: check_attest_unavailable(ctx, :dev)
    test "shred answers :unavailable and writes nothing in a development build", ctx, do: check_shred_unavailable(ctx, :dev)
    test "unwrap answers :unavailable in a development build", ctx, do: check_unwrap_unavailable(ctx, :dev)
    test "list_active_subjects answers :unavailable in a development build", ctx, do: check_list_unavailable(ctx, :dev)
    test "key_material_present? is true in a development build: unknown is never no material", ctx, do: check_material_true(ctx, :dev)

    test "an empty replacement directory: every answer is unavailable and nothing is written into it", %{dir: dir} = ctx do
      s = replaced_store(ctx, :empty)

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.attest(s, prod())
        assert {:error, :unavailable} = FileBacked.unwrap(s, prod())
        assert {:error, :unavailable} = FileBacked.generate_subject_key(subj())
      end)

      assert FileBacked.key_material_present?(s, prod()) == true
      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
      assert File.ls!(dir) == []
    end

    test "a new subject's key is not written into the replacement directory", %{dir: dir} = ctx do
      replaced_store(ctx, :copy)
      before = listing(dir)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.generate_subject_key(subj()) end)
      assert listing(dir) == before
    end

    test "a key written while the directory is replaced is not answered as written, and the copy of it is removed", %{parent: parent, dir: dir, seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)
      s = subj()

      replace_with_copy = fn ->
        moved = replace_directory!(parent, dir)
        File.rm_rf!(dir)
        File.cp_r!(moved, dir)
      end

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.generate_subject_key(s, before_recheck: replace_with_copy) end)
      refute File.exists?(Path.join([dir, "subjects", s <> ".dek"]))
    end

    test "a transient failure to read the identity at the second check leaves the written key and answers :unavailable", %{dir: dir, seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)
      s = subj()

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.generate_subject_key(s, stat: fn _path -> {:error, :eacces} end)
      end)

      assert File.exists?(Path.join([dir, "subjects", s <> ".dek"]))
    end

    test "a second check that fails after the pin is gone leaves the written key", %{dir: dir, seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)
      s = subj()

      capture_log(fn ->
        stat = fn _path ->
          FileBacked.clear_verified_dir()
          {:error, :eacces}
        end

        assert {:error, :unavailable} = FileBacked.generate_subject_key(s, stat: stat)
      end)

      assert File.exists?(Path.join([dir, "subjects", s <> ".dek"]))
    end

    test "a shred answered :absent while the directory is replaced is answered :unavailable", %{parent: parent, dir: dir, seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)

      replaced = fn ->
        replace_directory!(parent, dir)
        File.mkdir_p!(Path.join(dir, "subjects"))
      end

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.shred(subj(), after_tombstone_check: replaced) end)
    end

    test "control: a shred of a subject with no key and no tombstone is :absent with the directory in place", %{seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)
      assert {:error, :absent} = FileBacked.shred(subj(), after_tombstone_check: fn -> :ok end)
    end

    test "control: the same write with the directory in place is answered as written", %{seams: seams} do
      assert :ok = FileBacked.prod_readiness(seams)
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s, before_recheck: fn -> :ok end)
      assert {:ok, %{state: :active}} = FileBacked.attest(s, prod())
    end

    test "a shred that finishes while the directory is replaced is not answered as done", %{parent: parent, dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)

      capture_log(fn ->
        replaced = fn ->
          replace_directory!(parent, dir)
          File.mkdir_p!(Path.join(dir, "subjects"))
        end

        assert {:error, :unavailable} = FileBacked.shred(s, after_tombstone: replaced)
      end)
    end

    test "control: a shred with the directory in place is answered as done", %{seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      assert {:ok, %{state: :shredded}} = FileBacked.shred(s, after_tombstone: fn -> :ok end)
    end

    test "readiness reads the replaced directory as unhealthy through the adapter callback", ctx do
      replaced_store(ctx, :copy)
      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
      assert {:error, :directory_replaced} = FileBacked.store_status()
      assert {:error, :directory_replaced} = Samen.Kms.store_status()
    end

    test "the directory moved back is the pinned one again: healthy", %{parent: parent, dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      moved = replace_directory!(parent, dir)

      assert {:error, :directory_replaced} = FileBacked.store_status(prod())

      File.rmdir!(dir)
      File.rename!(moved, dir)
      assert :ok = FileBacked.store_status(prod())
      assert {:ok, %{state: :active}} = FileBacked.attest(s, prod())
    end

    test "a populated copy at the pinned path is a different directory: unavailable", %{parent: parent, dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      moved = replace_directory!(parent, dir)
      File.rm_rf!(dir)
      File.cp_r!(moved, dir)

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s, prod()) end)
      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
    end

    test "another directory holding a hard link to the same master.key is not the verified directory", %{parent: parent, dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      moved = replace_directory!(parent, dir)
      File.ln!(Path.join(moved, "master.key"), Path.join(dir, "master.key"))
      File.mkdir_p!(Path.join(dir, "subjects"))
      File.chmod!(Path.join(dir, "subjects"), 0o700)

      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s, prod()) end)
    end

    test "the same directory with another master.key file (another inode) is not the verified store", %{dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      assert :ok = FileBacked.store_status(prod())

      master = Path.join(dir, "master.key")
      # The new file exists beside the old one before it takes the name, so its inode number is another one.
      replacement = master <> ".replacement"
      File.write!(replacement, File.read!(master))
      File.chmod!(replacement, 0o600)
      File.rename!(replacement, master)

      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, prod()) end)
    end

    test "a verification that cannot read the directory's identity pins nothing and answers :unreadable", %{seams: seams} do
      no_stat = fn _path -> {:error, :eacces} end
      assert {:error, :unreadable, message} = FileBacked.prod_readiness(Keyword.put(seams, :stat, no_stat))
      assert is_binary(message)
      refute :persistent_term.get({Samen.Kms.FileBacked, :verified_dir}, nil)
    end

    test "the pinned directory gone altogether: unavailable, cause named", %{dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      File.rm_rf!(dir)

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, prod()) end)
      assert FileBacked.key_material_present?(s, prod()) == true
      assert {:error, :directory_missing} = FileBacked.store_status(prod())
    end
  end

  describe "the key directory is incomplete" do
    test "no master.key, a short master.key and no subjects/ are each unhealthy with their own cause", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.store_status(prod())

      master = Path.join(dir, "master.key")
      saved = File.read!(master)

      File.write!(master, "short")
      assert {:error, :master_wrong_size} = FileBacked.store_status(prod())
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s, prod()) end)
      assert FileBacked.key_material_present?(s, prod()) == true

      File.rm!(master)
      assert {:error, :master_missing} = FileBacked.store_status(prod())
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(subj(), prod()) end)

      File.write!(master, saved)
      assert :ok = FileBacked.store_status(prod())

      File.rm_rf!(Path.join(dir, "subjects"))
      assert {:error, :subjects_missing} = FileBacked.store_status(prod())
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.list_active_subjects(prod()) end)
      assert FileBacked.key_material_present?(s, prod()) == true
    end

    test "an adapter that does not export store_status, is not loadable or is not a module is read as healthy", %{dir: dir} do
      assert :ok = Samen.Kms.store_status(Enum)
      assert :ok = Samen.Kms.store_status(:no_such_kms_adapter_module)
      assert :ok = Samen.Kms.store_status("not a module")
      assert :ok = Samen.Kms.store_status(nil)
      assert :ok = Samen.Kms.store_status(FileBackedProd)
      File.rm!(Path.join(dir, "master.key"))
      assert {:error, :master_missing} = Samen.Kms.store_status(FileBackedProd)
    end

    test "a development store with no key yet is created by a write and left alone by a read-only status", %{dir: dir} do
      File.rm!(Path.join(dir, "master.key"))
      assert {:error, :master_missing} = FileBacked.store_status(prod())
      assert :ok = FileBacked.store_status(env_reader: fn -> :dev end, read_only: true)
      refute File.exists?(Path.join(dir, "master.key"))
      assert :ok = FileBacked.store_status()
      assert :ok = Samen.Kms.store_status()
      refute File.exists?(Path.join(dir, "master.key"))

      assert :ok = FileBacked.store_status(env_reader: fn -> :dev end)
      assert File.exists?(Path.join(dir, "master.key"))
    end

    test "the read paths leave a development directory with no subject key exactly as it was", %{parent: parent} do
      fresh = Path.join(parent, "dev_fresh")
      File.mkdir_p!(fresh)
      File.write!(Path.join(fresh, "notes.txt"), "operator's note")
      Application.put_env(:samen_core, :kms_key_dir, fresh)
      dev = [env_reader: fn -> :dev end]
      s = subj()
      before = File.ls!(fresh)

      assert {:ok, %{state: :absent}} = FileBacked.attest(s, dev)
      assert FileBacked.key_material_present?(s, dev) == false
      assert {:ok, []} = FileBacked.list_active_subjects(dev)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, dev) end)
      assert File.ls!(fresh) == before
      assert File.read!(Path.join(fresh, "notes.txt")) == "operator's note"
    end

    test "a development store with a wrong-size master.key and no subject key is not ready (read-only)", %{parent: parent} do
      odd = Path.join(parent, "dev_odd")
      File.mkdir_p!(odd)
      File.write!(Path.join(odd, "master.key"), "short")
      Application.put_env(:samen_core, :kms_key_dir, odd)

      assert {:error, :master_wrong_size} = FileBacked.store_status()
      assert File.read!(Path.join(odd, "master.key")) == "short"
    end

    test "a status that may write finishes a development store around a wrong-size master.key and reports the master", %{parent: parent} do
      odd = Path.join(parent, "dev_odd_write")
      File.mkdir_p!(odd)
      File.write!(Path.join(odd, "master.key"), "short")
      Application.put_env(:samen_core, :kms_key_dir, odd)

      assert {:error, :master_wrong_size} = FileBacked.store_status(env_reader: fn -> :dev end)
      assert File.dir?(Path.join(odd, "subjects"))
      assert File.read!(Path.join(odd, "master.key")) == "short"
    end

    @tag skip: if(@root?, do: "runs as root: mode 000 does not stop root")
    test "a development key directory whose master.key cannot be looked at is unreadable, not created on first use", %{parent: parent} do
      closed = Path.join(parent, "dev_closed")
      File.mkdir_p!(closed)
      File.chmod!(closed, 0o000)
      on_exit(fn -> File.chmod(closed, 0o700) end)
      Application.put_env(:samen_core, :kms_key_dir, closed)

      assert {:error, :unreadable} = FileBacked.store_status()
    end

    test "development never mints a master key over existing subject keys; the doctor and readiness status write nothing", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      master = Path.join(dir, "master.key")
      File.rm!(master)

      assert {:error, :master_missing} = FileBacked.store_status(env_reader: fn -> :dev end)
      assert {:error, :master_missing} = FileBacked.store_status()
      assert {:error, :master_missing} = Samen.Kms.store_status()
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, env_reader: fn -> :dev end) end)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s, env_reader: fn -> :dev end) end)

      status = kms_status(Mix.Tasks.Samen.Doctor.report())
      assert status =~ "NOT READY"
      assert status =~ "master.key"
      refute File.exists?(master)
    end

    test "a raise from finishing an interrupted erasure is not relabelled as a missing configuration", %{parent: parent} do
      dir = Path.join(parent, "stopped_erasure")
      subjects = Path.join(dir, "subjects")
      File.mkdir_p!(subjects)
      File.chmod!(dir, 0o700)
      File.write!(Path.join(subjects, "gone.tombstone"), ~s({"state":"shredded","destroyed_at":"2026-01-01T00:00:00Z"}))
      File.mkdir_p!(Path.join(subjects, "gone.dek.0123456789abcdef.tmp"))
      Application.put_env(:samen_core, :kms_key_dir, dir)

      assert_raise RuntimeError, fn -> FileBacked.store_status(env_reader: fn -> :dev end) end
    end

    test "a store_status that raises prints NOT READY with the exception module and does not crash the doctor" do
      defmodule RaisingStatusKms do
        def store_status, do: raise("boom")
      end

      Application.put_env(:samen_core, :kms_adapter, RaisingStatusKms)
      status = kms_status(Mix.Tasks.Samen.Doctor.report())
      assert status =~ "NOT READY"
      assert status =~ "RuntimeError"
    end

    test "an adapter whose store_status answers another term is read as unavailable, and the text is still readable" do
      defmodule WeirdStatus do
        def store_status, do: :weird
      end

      assert {:error, :unavailable} = Samen.Kms.store_status(WeirdStatus)
      assert is_binary(Samen.Kms.describe_store_status(:unavailable))
      assert is_binary(Samen.Kms.describe_store_status("not an atom"))
      assert is_binary(Samen.Kms.describe_store_status({:a, :tuple}))
    end
  end

  defp seed_vault(subject_id) do
    {:ok, _} = Vault.store_field(subject_id, :pii_email, :emails, "a@example.com", @repo)
    {:ok, _} = Vault.store_field(subject_id, :pii_name, :full_name, "Alice Anders", @repo)
  end

  describe "erasure with a missing key" do
    defp reports(subject_id), do: @repo.aggregate(from(r in Report, where: r.subject_id == ^subject_id), :count)

    test "master present, this subject's key missing, data live: fails closed before anything is recorded or destroyed", %{dir: dir} do
      s = subj()
      seed_vault(s)
      seed_vault(subj())
      File.rm!(Path.join([dir, "subjects", s <> ".dek"]))

      assert {:error, {:kms_key_missing, 2}} = Erasure.shred(s)

      assert reports(s) == 0
      assert Vault.vault_state(s, @repo) == :live
      assert @repo.aggregate(from(v in VaultRow, where: v.subject_id == ^s and v.state == "active"), :count) == 2
      refute File.exists?(Path.join([dir, "subjects", s <> ".tombstone"]))
      refute Erasure.erased?(s, repo: @repo)
      assert Erasure.pending(repo: @repo) |> Enum.all?(&(&1.subject_id != s))
    end

    test "a key that goes missing after the resume marker is never sealed as absent over live rows", %{dir: dir} do
      s = subj()
      seed_vault(s)
      Application.put_env(:samen_core, :kms_adapter, KeyVanishesKms)

      assert {:error, {:kms_key_missing, 2}} = Erasure.shred(s)

      assert Vault.vault_state(s, @repo) == :live
      assert [%{subject_id: ^s}] = Enum.filter(Erasure.pending(repo: @repo), &(&1.subject_id == s))
      assert %Report{outcome: "pending"} = @repo.one(from(r in Report, where: r.subject_id == ^s))
      refute Erasure.erased?(s, repo: @repo)
      refute File.exists?(Path.join([dir, "subjects", s <> ".tombstone"]))
    end

    test "a key that goes missing after the resume marker is a missing key even when the subject has no vault rows", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      Application.put_env(:samen_core, :kms_adapter, KeyVanishesKms)

      assert {:error, {:kms_key_missing, 0}} = Erasure.shred(s)

      assert Vault.vault_state(s, @repo) == :none
      assert [%{subject_id: ^s}] = Enum.filter(Erasure.pending(repo: @repo), &(&1.subject_id == s))
      assert %Report{outcome: "pending"} = @repo.one(from(r in Report, where: r.subject_id == ^s))
      refute File.exists?(Path.join([dir, "subjects", s <> ".tombstone"]))
    end

    test "control: a plaintext-only subject (no vaulted data, no key) completes", %{dir: dir} do
      s = subj()
      assert {:ok, %{report: report}} = Erasure.shred(s)
      assert report.outcome == "absent"
      assert reports(s) == 1
      assert %{outcome: "absent"} = Erasure.latest_report(s, repo: @repo)
      refute File.exists?(Path.join([dir, "subjects", s <> ".tombstone"]))
    end

    test "control: a subject whose key is present is erased as before" do
      s = subj()
      seed_vault(s)
      assert {:ok, %{attestation: %{state: :shredded}, report: %{outcome: "shredded"}}} = Erasure.shred(s)
      assert Vault.vault_state(s, @repo) == :erased
    end
  end

  describe "the wrong-key scan" do
    setup do
      Application.put_env(:samen_core, :kms_adapter, OtherKeyUnreachableKms)
      on_exit(fn -> Application.delete_env(:samen_core, :other_key_answer) end)
      :ok
    end

    test "a live key that cannot be read is not 'no cross decrypt'" do
      s = subj()
      seed_vault(s)
      assert {:ok, _} = FileBacked.generate_subject_key("other-subject")

      assert {:error, :unavailable} = Vault.scan_no_wrong_key(s, @repo)
    end

    test "control: with every live key readable the scan finds no cross decrypt" do
      s = subj()
      seed_vault(s)
      assert {:ok, _} = FileBacked.generate_subject_key("other-subject")
      Application.put_env(:samen_core, :other_key_answer, :ok)

      assert {:ok, :no_cross_decrypt} = Vault.scan_no_wrong_key(s, @repo)
    end

    test "the scan continues past a shredded or an absent other key and halts on any other answer" do
      s = subj()
      seed_vault(s)
      assert {:ok, _} = FileBacked.generate_subject_key("other-subject")

      for answer <- [:shredded, :absent] do
        Application.put_env(:samen_core, :other_key_answer, answer)
        assert {:ok, :no_cross_decrypt} = Vault.scan_no_wrong_key(s, @repo)
      end

      for answer <- [:decrypt_failed, :unavailable, :weird] do
        Application.put_env(:samen_core, :other_key_answer, answer)
        assert {:error, ^answer} = Vault.scan_no_wrong_key(s, @repo)
      end
    end
  end

  describe "backups of the key directory" do
    @destroyed ~U[2026-01-01 00:00:00.000000Z]
    @expiry ~U[2026-01-31 00:00:00.000000Z]

    defp attestation(destroyed_at), do: %{state: :shredded, destroyed_at: destroyed_at, attestation_id: "a", km_version: nil}

    test "outside production the file-backed store has no backups; a production build does not exclude them" do
      assert FileBacked.backups_disabled?(fn -> :dev end) == true
      assert FileBacked.backups_disabled?(fn -> :test end) == true
      assert FileBacked.backups_disabled?(fn -> :prod end) == false
      assert FileBacked.backups_disabled?() == true
      assert ProdFileStore.backups_disabled?() == false
    end

    test "with no backups the erasure is complete at once" do
      assert :complete = Vault.backup_exposure(attestation(@destroyed), now: @destroyed)
    end

    test "production, no retention declared: not complete, and it says so" do
      Application.put_env(:samen_core, :kms_adapter, ProdFileStore)
      assert :retention_not_declared = Vault.backup_exposure(attestation(@destroyed), now: ~U[2030-01-01 00:00:00Z])
      assert Vault.backup_exposure_message(:retention_not_declared) =~ "retention not declared"
    end

    test "production: the verdict flips across the retention date, including the boundary" do
      Application.put_env(:samen_core, :kms_adapter, ProdFileStore)
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
      att = attestation(@destroyed)

      assert {:pending, @expiry} = Vault.backup_exposure(att, now: ~U[2026-01-15 00:00:00Z])
      assert {:pending, @expiry} = Vault.backup_exposure(att, now: DateTime.add(@expiry, -1, :microsecond))
      assert :complete = Vault.backup_exposure(att, now: @expiry)
      assert :complete = Vault.backup_exposure(att, now: ~U[2026-03-01 00:00:00Z])

      assert Vault.backup_exposure_message({:pending, @expiry}) =~ "not complete until 2026-01-31T00:00:00Z"
    end

    test "a retention of zero days is complete when destroyed; an invalid declaration is not a declaration" do
      Application.put_env(:samen_core, :kms_adapter, ProdFileStore)
      att = attestation(@destroyed)

      Application.put_env(:samen_core, :kms_key_backup_retention_days, 0)
      assert :complete = Vault.backup_exposure(att, now: @destroyed)

      for bad <- [-1, "30", 1.5, :thirty] do
        Application.put_env(:samen_core, :kms_key_backup_retention_days, bad)
        assert :retention_not_declared = Vault.backup_exposure(att, now: ~U[2030-01-01 00:00:00Z])
      end
    end

    test "an attestation that is not a destruction has no retention to count from" do
      Application.put_env(:samen_core, :kms_adapter, ProdFileStore)
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
      assert :not_destroyed = Vault.backup_exposure(%{state: :active, destroyed_at: nil}, now: ~U[2030-01-01 00:00:00Z])
    end
  end

  describe "the destruction oracle reads the key directory's backups" do
    alias Samen.NoPlaintextPii.{Context, Finding}
    alias Samen.NoPlaintextPii.Tiers.PostShred

    setup do
      Application.put_env(:samen_core, :kms_adapter, ProdFileStore)
      s = subj()
      seed_vault(s)
      assert {:ok, %{attestation: %{state: :shredded}}} = Erasure.shred(s)
      {:ok, ctx: Context.build(repo: @repo, subject_id: s, resources: [], replica: :none)}
    end

    defp store_backup_findings(findings), do: Enum.filter(findings, &String.ends_with?(&1.subject, "store_backups"))

    test "no retention declared: both tiers report a violation that says so", %{ctx: ctx} do
      for tier <- [PostShred.BackupPitr, PostShred.KmsAttestation] do
        [f] = store_backup_findings(tier.check(ctx))
        assert f.severity == :violation
        assert f.detail =~ "retention not declared"
      end
    end

    test "retention still running: both tiers report 'not complete until' the date", %{ctx: ctx} do
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 3650)

      for tier <- [PostShred.BackupPitr, PostShred.KmsAttestation] do
        [f] = store_backup_findings(tier.check(ctx))
        assert f.severity == :violation
        assert f.detail =~ "not complete until"
      end
    end

    test "retention passed: both tiers pass", %{ctx: ctx} do
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 0)

      for tier <- [PostShred.BackupPitr, PostShred.KmsAttestation] do
        [f] = store_backup_findings(tier.check(ctx))
        assert f.severity == :pass, Finding.format(f)
      end
    end
  end
end
