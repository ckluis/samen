defmodule Samen.KmsFileBackedCannotTellTest do
  @moduledoc """
  The file-backed key store tells "no key" from "cannot tell". One rule for every reader of a key or tombstone name
  (`attest`, `unwrap`, `key_material_present?`, `shred`): `lstat`; `:enoent` is not there, a regular file is there, and
  anything else (another error, a directory, a link, a tombstone that cannot be read or decoded) is
  `{:error, :unavailable}` or, for `key_material_present?/1`, "not proven destroyed". In a production build a key
  directory whose `subjects/` directory is missing is "cannot tell" too.

  The tests are independent of the user that runs them: the `:lstat` option replaces `File.lstat/1`, and
  `:env_reader` is the `Samen.Kms.prod?/1` seam. The mode-000 tests are end-to-end checks of the same rule and are
  skipped when the suite runs as root.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Erasure
  alias Samen.Kms.FileBacked
  alias Samen.Vault

  import Ecto.Query, only: [from: 2]

  @repo SamenCore.TestRepo
  @base Path.join(Mix.Project.build_path(), "kms_cannot_tell_test")
  @root? match?({"0\n", _}, System.cmd("id", ["-u"]))

  defmodule Wrapped do
    @moduledoc false
    # The file-backed store as seen by a build whose environment is `:prod` (or `:dev`): the options of the real
    # store's own seam, given through the Samen.Kms behaviour.
    defmacro __using__(env) do
      quote do
        @behaviour Samen.Kms
        alias Samen.Kms.FileBacked, as: F
        defp opts, do: [env_reader: fn -> unquote(env) end]
        @impl true
        def generate_subject_key(s), do: F.generate_subject_key(s)
        @impl true
        def unwrap(s), do: F.unwrap(s, opts())
        @impl true
        def shred(s), do: F.shred(s, opts())
        @impl true
        def attest(s), do: F.attest(s, opts())
        @impl true
        def key_material_present?(s), do: F.key_material_present?(s, opts())
        @impl true
        def backups_disabled?, do: true
        @impl true
        def pseudonym(a, b), do: with({:ok, dek} <- unwrap(a), do: {:ok, Samen.Kms.Crypto.pseudonym(dek, b)})
        @impl true
        def list_active_subjects, do: F.list_active_subjects()
      end
    end
  end

  defmodule ProdStore do
    @moduledoc false
    use Wrapped, :prod
  end

  defmodule DevStore do
    @moduledoc false
    use Wrapped, :dev
  end

  setup do
    Samen.TestSandbox.shared!(@repo)
    FileBacked.simulate_outage(false)
    dir = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    saved_dir = Application.get_env(:samen_core, :kms_key_dir)
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    :ok = FileBacked.init!()

    on_exit(fn ->
      if saved_dir,
        do: Application.put_env(:samen_core, :kms_key_dir, saved_dir),
        else: Application.delete_env(:samen_core, :kms_key_dir)

      Application.put_env(:samen_core, :kms_adapter, FileBacked)
      File.chmod(Path.join(dir, "subjects"), 0o700)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp subj, do: "cnt-#{System.unique_integer([:positive])}"
  defp dek(dir, s), do: Path.join([dir, "subjects", s <> ".dek"])
  defp tomb(dir, s), do: Path.join([dir, "subjects", s <> ".tombstone"])
  defp prod, do: fn -> :prod end
  defp dev, do: fn -> :dev end

  # An `lstat` that answers `answer` for names ending in `suffix` and the real answer for everything else.
  defp lstat_for(suffix, answer) do
    fn path -> if String.ends_with?(path, suffix), do: answer, else: File.lstat(path) end
  end

  describe "a name that cannot be looked at (the lstat seam)" do
    test "attest answers :unavailable for a key name, and for a tombstone name" do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      log =
        capture_log(fn ->
          assert {:error, :unavailable} = FileBacked.attest(s, lstat: lstat_for(".dek", {:error, :eacces}))
          assert {:error, :unavailable} = FileBacked.attest(s, lstat: lstat_for(".tombstone", {:error, :eio}))
        end)

      assert log =~ "cause=eacces"
      assert log =~ "cause=eio"
    end

    test "control: enoent is absent, a regular file is active" do
      s = subj()
      assert {:ok, %{state: :absent}} = FileBacked.attest(s, lstat: lstat_for(".dek", {:error, :enoent}))
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, %{state: :active}} = FileBacked.attest(s, [])
    end

    test "key_material_present? is true for a name it cannot look at and false only for enoent" do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      assert FileBacked.key_material_present?(s, lstat: lstat_for(".dek", {:error, :eacces})) == true
      assert FileBacked.key_material_present?(s, lstat: lstat_for(".dek", {:error, :enoent})) == false
      assert FileBacked.key_material_present?(s, []) == true
    end

    test "unwrap answers :unavailable (never :absent) for a key name it cannot look at" do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.unwrap(s, lstat: lstat_for(".dek", {:error, :eacces}))
        assert {:error, :unavailable} = FileBacked.unwrap(s, lstat: lstat_for(".tombstone", {:error, :eacces}))
      end)

      assert {:ok, _} = FileBacked.unwrap(s, [])
    end

    test "shred refuses with :unavailable and writes nothing when a name cannot be looked at", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.shred(s, lstat: lstat_for(".dek", {:error, :eacces}))
        assert {:error, :unavailable} = FileBacked.shred(s, lstat: lstat_for(".tombstone", {:error, :eacces}))
      end)

      refute File.exists?(tomb(dir, s))
      assert File.exists?(dek(dir, s))
      assert {:ok, %{state: :shredded}} = FileBacked.shred(s, [])
    end
  end

  describe "a tombstone that cannot be read is not 'no tombstone'" do
    test "a directory, a dangling link and undecodable bytes at the tombstone name are :unavailable to attest and shred, never a raise", %{dir: dir} do
      s1 = subj()
      s2 = subj()
      s3 = subj()
      File.mkdir_p!(tomb(dir, s1))
      File.ln_s!(Path.join(dir, "nowhere"), tomb(dir, s2))
      File.write!(tomb(dir, s3), "{ not json")

      capture_log(fn ->
        for s <- [s1, s2, s3] do
          assert {:error, :unavailable} = FileBacked.attest(s)
          assert {:error, :unavailable} = FileBacked.shred(s)
        end

        for s <- [s1, s2], do: assert({:error, :unavailable} = FileBacked.unwrap(s))
      end)

      # A regular tombstone file denies decryption whatever its bytes are (it is never read as "no tombstone").
      assert {:error, :shredded} = FileBacked.unwrap(s3)
    end

    test "valid JSON that is not a tombstone is :unavailable", %{dir: dir} do
      s = subj()
      File.write!(tomb(dir, s), ~s({"hello": "world"}))
      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s) end)
    end

    test "control: a real tombstone is :shredded" do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, _} = FileBacked.shred(s)
      assert {:ok, %{state: :shredded, destroyed_at: %DateTime{}}} = FileBacked.attest(s)
      assert {:error, :shredded} = FileBacked.unwrap(s)
    end

    @tag skip: if(@root?, do: "runs as root: a mode-000 tombstone is still readable")
    test "end to end: a tombstone the app user cannot read is :unavailable", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, _} = FileBacked.shred(s)
      File.chmod!(tomb(dir, s), 0o000)
      on_exit(fn -> File.chmod(tomb(dir, s), 0o600) end)

      capture_log(fn -> assert {:error, :unavailable} = FileBacked.attest(s) end)
    end
  end

  describe "finishing a shred" do
    test "a removal that cannot be made durable is :key_material_not_destroyed, not a cannot-tell", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, _} = FileBacked.shred(s)
      # A stopped shred: the tombstone is there and the key file came back.
      File.write!(dek(dir, s), "wrapped")

      assert {:error, :key_material_not_destroyed} = FileBacked.shred(s, sync: fn _dir -> {:error, :eio} end)

      # Control: with a working sync the same shred finishes and returns the attestation already recorded.
      assert {:ok, %{state: :shredded}} = FileBacked.shred(s, [])
      refute File.exists?(dek(dir, s))
    end
  end

  describe "a production build whose subjects directory is missing" do
    setup %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      File.rm_rf!(Path.join(dir, "subjects"))
      %{s: s}
    end

    test "every reader answers cannot-tell, and nothing is created", %{dir: dir, s: s} do
      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.attest(s, env_reader: prod())
        assert {:error, :unavailable} = FileBacked.unwrap(s, env_reader: prod())
        assert {:error, :unavailable} = FileBacked.shred(s, env_reader: prod())
      end)

      assert FileBacked.key_material_present?(s, env_reader: prod()) == true
      refute File.exists?(Path.join(dir, "subjects"))

      # The same rule inside the readers: a key name that is `:enoent` below a `subjects/` that cannot be seen is
      # "cannot tell" in production (the store's own health check is not what answers here: `subjects/` exists).
      File.mkdir_p!(Path.join(dir, "subjects"))
      gone = fn path -> if String.ends_with?(path, ["subjects", ".dek", ".tombstone"]), do: {:error, :enoent}, else: File.lstat(path) end

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.attest(s, env_reader: prod(), lstat: gone)
        assert {:error, :unavailable} = FileBacked.unwrap(s, env_reader: prod(), lstat: gone)
      end)

      assert FileBacked.key_material_present?(s, env_reader: prod(), lstat: gone) == true
    end

    test "development keeps its behaviour: the name is absent", %{s: s} do
      assert {:ok, %{state: :absent}} = FileBacked.attest(s, env_reader: dev())
      assert FileBacked.key_material_present?(s, env_reader: dev()) == false
      assert {:error, :absent} = FileBacked.unwrap(s, env_reader: dev())
    end

    test "control: an existing subjects directory without the key is absent in production too", %{dir: dir, s: s} do
      File.mkdir_p!(Path.join(dir, "subjects"))
      assert {:ok, %{state: :absent}} = FileBacked.attest(s, env_reader: prod())
      assert FileBacked.key_material_present?(s, env_reader: prod()) == false
    end

    test "an erasure on such a directory is NOT complete; a subject with no vaulted data still completes as absent on a development store", %{dir: dir} do
      subject = Ash.UUID.generate()
      File.mkdir_p!(Path.join(dir, "subjects"))
      assert {:ok, _} = Vault.store_field(subject, :pii_email, :emails, "e@example.test", @repo)
      File.rm_rf!(Path.join(dir, "subjects"))

      Application.put_env(:samen_core, :kms_adapter, ProdStore)
      capture_log(fn -> assert {:error, _} = Erasure.shred(subject, repo: @repo) end)

      assert @repo.aggregate(
               from_active(subject),
               :count
             ) == 1

      refute Erasure.erased?(subject, repo: @repo)
      assert @repo.aggregate(from(r in Samen.Erasure.Report, where: r.subject_id == ^subject), :count) == 0

      # Control: a subject with no vaulted data (plaintext only) on the same directory in a development build has no
      # key to lose: its erasure ends as absent.
      Application.put_env(:samen_core, :kms_adapter, DevStore)
      plaintext_only = Ash.UUID.generate()
      assert {:ok, %{report: report}} = Erasure.shred(plaintext_only, repo: @repo)
      assert report.outcome == "absent"
    end
  end

  defp from_active(subject), do: from(v in Samen.Vault.VaultRow, where: v.subject_id == ^subject and v.state == "active")

  describe "end to end with a directory the app user cannot read" do
    @describetag skip: if(@root?, do: "runs as root: mode 000 does not stop root")

    test "attest, unwrap and key_material_present? cannot tell", %{dir: dir} do
      s = subj()
      assert {:ok, _} = FileBacked.generate_subject_key(s)
      File.chmod!(Path.join(dir, "subjects"), 0o000)
      on_exit(fn -> File.chmod(Path.join(dir, "subjects"), 0o700) end)

      capture_log(fn ->
        assert {:error, :unavailable} = FileBacked.attest(s)
        assert {:error, :unavailable} = FileBacked.unwrap(s)
      end)

      assert FileBacked.key_material_present?(s) == true
    end
  end
end
