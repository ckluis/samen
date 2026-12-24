defmodule Samen.KmsProdGuardTest do
  @moduledoc """
  A production build keeps its master key in a directory you configure, and refuses to start without it.

  Proven here: the file-backed store's directory resolution and `init!/1` in production, and the boot guard
  `Samen.Kms.assert_prod_adapter_ready!/1` (every refusal names the variable and the create command; a prepared
  directory is admitted; the in-memory adapter is refused; development and test are untouched). The real
  `MIX_ENV=prod` run of a generated app is the flagship probe (section 2b).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Kms
  alias Samen.Kms.FileBacked
  alias Samen.Kms.KeyDir

  @base Path.join(Mix.Project.build_path(), "kms_prod_guard_test")
  @var "SAMEN_KMS_KEY_DIR"

  setup do
    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)

    saved_env = for k <- [@var, "TMPDIR"], do: {k, System.get_env(k)}
    saved_dir = Application.get_env(:samen_core, :kms_key_dir)
    saved_adapter = Application.get_env(:samen_core, :kms_adapter)

    System.delete_env(@var)
    Application.delete_env(:samen_core, :kms_key_dir)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    FileBacked.clear_verified_dir()

    # Positive controls must pass from any checkout location (under a temp root, on an overlay root): the location
    # rules are given seams here and are proven against real refusals in kms_key_dir_test.exs.
    ext4 = Path.join(parent, "mountinfo_ext4")
    File.write!(ext4, "36 35 98:0 / / rw,noatime - ext4 src rw\n")
    Process.put(:base_opts, temp_roots: [], mountinfo: ext4, trusted_root: parent)

    on_exit(fn ->
      for {k, v} <- saved_env, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      if saved_dir, do: Application.put_env(:samen_core, :kms_key_dir, saved_dir), else: Application.delete_env(:samen_core, :kms_key_dir)
      if saved_adapter, do: Application.put_env(:samen_core, :kms_adapter, saved_adapter), else: Application.delete_env(:samen_core, :kms_adapter)
      FileBacked.clear_verified_dir()
      File.rm_rf!(parent)
    end)

    {:ok, parent: parent}
  end

  defp prepared(parent, opts \\ []) do
    dir = Path.join(parent, "keys#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    if Keyword.get(opts, :master, true), do: :ok = KeyDir.create_master_key(dir, base()), else: File.mkdir_p!(Path.join(dir, "subjects"))
    File.chmod!(Path.join(dir, "subjects"), 0o700)
    dir
  end

  defp prod, do: fn -> :prod end

  defp base, do: Process.get(:base_opts)
  defp ready(extra \\ []), do: Kms.assert_prod_adapter_ready!(prod(), Keyword.merge(base(), extra))
  defp readiness(extra \\ []), do: FileBacked.prod_readiness(Keyword.merge(base(), extra))

  # The refusal message; also proves it is logged in full before it is raised.
  defp refusal(fun) do
    {message, log} =
      with_log(fn ->
        err = assert_raise RuntimeError, fun
        err.message
      end)

    if message =~ "refuses to boot", do: assert(log =~ String.slice(message, 0, 60))
    message
  end

  defp assert_create_instructions(message) do
    assert message =~ "SAMEN_KMS_KEY_DIR"
    assert message =~ "Samen.Kms.KeyDir.create_master_key!"
    assert message =~ "mix samen.kms.create_master_key --dir"
    assert message =~ "mode 0700"
    # an app that already stores vaulted data is told what to do first
    assert message =~ "already stores vaulted data"
    assert message =~ "restore master.key from its backup"
    assert message =~ "docs/upgrade/from-v0.1.0.md"
    assert message =~ "Only a NEW deployment"
    assert hd(String.split(message, "already stores vaulted data")) =~ "refuses to boot"
    refute hd(String.split(message, "Only a NEW deployment")) =~ "create_master_key!"
  end

  defp assert_adapter_instructions(message) do
    assert message =~ "config :samen_core, :kms_adapter"
    refute message =~ "create_master_key"
    refute message =~ "SAMEN_KMS_KEY_DIR"
  end

  describe "FileBacked.key_dir/1" do
    test "outside production the configured directory, else the system temp directory, is used", %{parent: p} do
      dir = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, dir)
      System.put_env(@var, Path.join(p, "ignored"))
      assert FileBacked.key_dir(fn -> :test end) == dir
      assert FileBacked.key_dir(fn -> :dev end) == dir

      Application.delete_env(:samen_core, :kms_key_dir)
      assert FileBacked.key_dir(fn -> :dev end) == Path.join(System.tmp_dir!(), "samen_core_keystore")
      assert FileBacked.key_dir() == Path.join(System.tmp_dir!(), "samen_core_keystore")
    end

    test "in production the configured directory wins over the variable; the variable is used when none is configured", %{parent: p} do
      configured = prepared(p)
      from_var = prepared(p)
      System.put_env(@var, from_var)
      assert FileBacked.key_dir(prod()) == from_var

      Application.put_env(:samen_core, :kms_key_dir, configured)
      assert FileBacked.key_dir(prod()) == configured
    end

    test "in production the verified path is pinned and then used", %{parent: p} do
      configured = prepared(p)
      other = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, configured)
      assert :ok = readiness()
      Application.put_env(:samen_core, :kms_key_dir, other)
      assert FileBacked.key_dir(prod()) == elem(KeyDir.realpath(configured), 1)
      FileBacked.clear_verified_dir()
      assert FileBacked.key_dir(prod()) == other
    end

    test "what is pinned is the path that was verified, with symbolic links resolved", %{parent: p} do
      real = prepared(p)
      link = Path.join(p, "link")
      :ok = File.ln_s(Path.basename(real), link)
      Application.put_env(:samen_core, :kms_key_dir, link)
      assert :ok = readiness()
      {:ok, resolved} = KeyDir.realpath(real)
      assert FileBacked.key_dir(prod()) == resolved
    end

    test "a second readiness check reads the configuration again and is not satisfied by the pin", %{parent: p} do
      verified = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, verified)
      assert :ok = ready()

      unprepared = prepared(p, master: false)
      Application.put_env(:samen_core, :kms_key_dir, unprepared)
      assert {:error, :master_missing, _} = readiness()
      refusal(fn -> ready() end)

      Application.put_env(:samen_core, :kms_key_dir, prepared(p))
      assert :ok = ready()
    end

    test "in production with nothing configured it raises naming the variable, never a temporary directory" do
      message = refusal(fn -> FileBacked.key_dir(prod()) end)
      assert message =~ @var

      System.put_env(@var, "")
      assert refusal(fn -> FileBacked.key_dir(prod()) end) =~ @var
      Application.put_env(:samen_core, :kms_key_dir, "")
      assert refusal(fn -> FileBacked.key_dir(prod()) end) =~ @var
    end
  end

  describe "FileBacked.init!/1" do
    test "outside production it creates the master key", %{parent: p} do
      dir = Path.join(p, "dev_keys")
      Application.put_env(:samen_core, :kms_key_dir, dir)

      for env <- [:dev, :test] do
        File.rm_rf!(dir)
        assert :ok = FileBacked.init!(fn -> env end)
        assert byte_size(File.read!(Path.join(dir, "master.key"))) == 32
        assert File.dir?(Path.join(dir, "subjects"))
      end

      assert :ok = FileBacked.init!()
    end

    test "in production it creates nothing in a prepared empty directory", %{parent: p} do
      dir = prepared(p, master: false)
      Application.put_env(:samen_core, :kms_key_dir, dir)
      assert :ok = FileBacked.init!(prod())
      assert File.ls!(dir) == ["subjects"]
      assert File.ls!(Path.join(dir, "subjects")) == []
    end

    test "in production it creates nothing where the directory does not exist yet", %{parent: p} do
      dir = Path.join(p, "not_prepared")
      Application.put_env(:samen_core, :kms_key_dir, dir)
      assert :ok = FileBacked.init!(prod())
      refute File.exists?(dir)
    end

    test "in production with nothing configured it raises naming the variable" do
      assert refusal(fn -> FileBacked.init!(prod()) end) =~ @var
    end
  end

  describe "FileBacked.prod_readiness/1" do
    test "a prepared directory is ready; an unprepared one reports its rule", %{parent: p} do
      Application.put_env(:samen_core, :kms_key_dir, prepared(p))
      assert :ok = readiness()
      FileBacked.clear_verified_dir()

      Application.put_env(:samen_core, :kms_key_dir, prepared(p, master: false))
      assert {:error, :master_missing, _} = readiness()

      Application.delete_env(:samen_core, :kms_key_dir)
      assert {:error, :not_configured, _} = readiness()

      System.put_env(@var, prepared(p))
      assert :ok = readiness()
    end
  end

  describe "Samen.Kms.assert_prod_adapter_ready!/1" do
    test "a prepared directory is admitted and pinned", %{parent: p} do
      dir = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, dir)
      assert :ok = ready()
      assert FileBacked.key_dir(prod()) == elem(KeyDir.realpath(dir), 1)
    end

    test "the variable alone is enough", %{parent: p} do
      System.put_env(@var, prepared(p))
      assert :ok = ready()
    end

    test "no directory configured is refused with the variable and the create command" do
      message = refusal(fn -> ready() end)
      assert_create_instructions(message)
      assert message =~ "refuses to boot"
    end

    test "every key-directory rule is refused with the variable and the create command", %{parent: p} do
      open = prepared(p)
      File.chmod!(open, 0o755)

      uninitialised = Path.join(p, "uninitialised")
      File.mkdir_p!(uninitialised)
      File.chmod!(uninitialised, 0o700)

      cases = [
        {"relative/dir", "relative path", []},
        {Path.join(System.tmp_dir!(), "samen_kd_guard_absent"), "temporary storage", [temp_roots: [System.tmp_dir!()]]},
        {Path.join(p, "absent"), "not a directory", []},
        {open, "closed to group and others", []},
        {prepared(p, master: false), "no master.key", []},
        {uninitialised, "has not been initialised", []}
      ]

      for {dir, fragment, extra} <- cases do
        Application.put_env(:samen_core, :kms_key_dir, dir)
        message = refusal(fn -> ready(extra) end)
        assert message =~ fragment, "#{inspect(dir)}: #{message}"
        assert_create_instructions(message)
      end

      Application.put_env(:samen_core, :kms_key_dir, prepared(p))
      assert :ok = ready()
    end

    test "an earlier key directory under the temp directory is named when none is configured, uninitialised, or its key is missing", %{parent: p} do
      tmp = Path.join(p, "tmp")
      File.mkdir_p!(tmp)
      System.put_env("TMPDIR", tmp)
      earlier = Path.join(tmp, "samen_core_keystore")
      File.mkdir_p!(Path.join(earlier, "subjects"))
      File.write!(Path.join(earlier, "master.key"), :crypto.strong_rand_bytes(32))

      message = refusal(fn -> ready() end)
      assert message =~ "A key directory exists at #{earlier}"
      assert message =~ "Keep the key store in a directory you configure"

      Application.put_env(:samen_core, :kms_key_dir, prepared(p, master: false))
      message = refusal(fn -> ready() end)
      assert message =~ earlier

      Application.put_env(:samen_core, :kms_key_dir, Path.join(p, "absent"))
      refute refusal(fn -> ready() end) =~ earlier

      File.rm!(Path.join(earlier, "master.key"))
      Application.delete_env(:samen_core, :kms_key_dir)
      refute refusal(fn -> ready() end) =~ "A key directory exists at"
    end

    test "the in-memory adapter is refused in production and admitted elsewhere" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.InMemory)
      message = refusal(fn -> ready() end)
      assert message =~ "Samen.Kms.InMemory"
      assert_adapter_instructions(message)
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :test end)
      assert {:error, :ephemeral, _} = Samen.Kms.InMemory.prod_readiness()
    end

    test "development and test do nothing, whatever the directory" do
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :dev end)
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :test end)
      assert :ok = Kms.assert_prod_adapter_ready!()
    end

    test "a configured adapter that is not a module is refused in production" do
      Application.put_env(:samen_core, :kms_adapter, "not a module")
      message = refusal(fn -> ready() end)
      assert message =~ "is not a module"
      refute message =~ "UNIMPLEMENTED SKELETON"
      assert_adapter_instructions(message)
    end

    test "a configured adapter that cannot be loaded is refused in production" do
      Application.put_env(:samen_core, :kms_adapter, Samen.NoSuchKmsAdapter)
      message = refusal(fn -> ready() end)
      assert message =~ "Samen.NoSuchKmsAdapter"
      assert message =~ "cannot be loaded"
      assert_adapter_instructions(message)
    end

    test "only binaries can be reserved subjects" do
      assert Kms.reserved_subject?("sys:bidx")
      refute Kms.reserved_subject?("ordinary")
      refute Kms.reserved_subject?(123)
      refute Kms.reserved_subject?(nil)
    end

    test "an adapter that declares no readiness check is admitted; a skeleton is still refused" do
      Application.put_env(:samen_core, :kms_adapter, Samen.KmsProdGuardTest.Plain)
      assert :ok = ready()

      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)
      assert refusal(fn -> ready() end) =~ "UNIMPLEMENTED SKELETON"
    end
  end

  defmodule Plain do
    @moduledoc false
  end
end
