defmodule Samen.KmsStoreHealthTest do
  @moduledoc """
  The key store says honestly whether it is healthy.

  When the key directory is replaced (a different directory at the pinned path) or incomplete (no `master.key`, a short
  one, no `subjects/`), `attest`, `shred`, `unwrap` and `list_active_subjects` answer `{:error, :unavailable}`,
  `key_material_present?` answers `true` (unknown is never "no material"), and `mix samen.doctor` says NOT READY with
  the cause. An erasure never records itself complete while the person's key is missing and their stored data is live.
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

    # The pinned directory is renamed away and an empty one is at the same path; `s` had a key in the pinned one.
    defp replaced_store(%{parent: parent, dir: dir, seams: seams}) do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      replace_directory!(parent, dir)
      s
    end

    defp opts_for(:prod), do: prod()
    defp opts_for(:dev), do: []

    for {label, env} <- [{"a production build", :prod}, {"a development build", :dev}] do

      test "attest answers :unavailable in #{label}, for a known and for an absent subject", ctx do
        s = replaced_store(ctx)
        opts = opts_for(unquote(env))

        capture_log(fn ->
          assert {:error, :unavailable} = FileBacked.attest(s, opts)
          assert {:error, :unavailable} = FileBacked.attest(subj(), opts)
        end)
      end

      test "shred answers :unavailable and writes nothing in #{label}", %{dir: dir} = ctx do
        s = replaced_store(ctx)
        capture_log(fn -> assert {:error, :unavailable} = FileBacked.shred(s, opts_for(unquote(env))) end)
        assert File.ls!(dir) == []
      end

      test "unwrap answers :unavailable in #{label}", ctx do
        s = replaced_store(ctx)
        capture_log(fn -> assert {:error, :unavailable} = FileBacked.unwrap(s, opts_for(unquote(env))) end)
      end

      test "list_active_subjects answers :unavailable in #{label}", ctx do
        replaced_store(ctx)
        capture_log(fn -> assert {:error, :unavailable} = FileBacked.list_active_subjects(opts_for(unquote(env))) end)
      end

      test "key_material_present? is true in #{label}: unknown is never no material", ctx do
        s = replaced_store(ctx)
        assert FileBacked.key_material_present?(s, opts_for(unquote(env))) == true
        assert FileBacked.key_material_present?(subj(), opts_for(unquote(env))) == true
      end
    end

    test "a new subject's key is not written into the replacement directory", %{dir: dir} = ctx do
      replaced_store(ctx)
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.generate_subject_key(subj()) end)
      assert File.ls!(dir) == []
    end

    test "the doctor says NOT READY and names the cause", ctx do
      replaced_store(ctx)
      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
      assert {:error, :directory_replaced} = FileBacked.store_status()

      status = kms_status(Mix.Tasks.Samen.Doctor.report())
      assert status =~ "NOT READY"
      assert status =~ "replaced"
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

    test "a copy of the directory with the same files at the pinned path is a different directory: unavailable", %{parent: parent, dir: dir, seams: seams} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert :ok = FileBacked.prod_readiness(seams)
      moved = replace_directory!(parent, dir)
      File.rm_rf!(dir)
      File.cp_r!(moved, dir)

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s, prod()) end)
      assert {:error, :directory_replaced} = FileBacked.store_status(prod())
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

    test "a store with no master.key is created in development and reported in production", %{dir: dir} do
      File.rm!(Path.join(dir, "master.key"))
      assert {:error, :master_missing} = FileBacked.store_status(prod())
      refute File.exists?(Path.join(dir, "master.key"))

      assert :ok = FileBacked.store_status(env_reader: fn -> :dev end)
      assert File.exists?(Path.join(dir, "master.key"))
    end

    test "the in-memory adapter reports its store honestly" do
      assert :ok = Samen.Kms.InMemory.store_status()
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
      File.rm!(Path.join([dir, "subjects", s <> ".dek"]))

      assert {:error, {:kms_key_missing, 2}} = Erasure.shred(s)

      assert reports(s) == 0
      assert Vault.vault_state(s, @repo) == :live
      assert @repo.aggregate(from(v in VaultRow, where: v.subject_id == ^s and v.state == "active"), :count) == 2
      refute File.exists?(Path.join([dir, "subjects", s <> ".tombstone"]))
      refute Erasure.erased?(s, repo: @repo)
      assert Erasure.pending(repo: @repo) |> Enum.all?(&(&1.subject_id != s))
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

      assert Vault.backup_exposure_message({:pending, @expiry}) =~ "not complete until 2026-01-31"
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
