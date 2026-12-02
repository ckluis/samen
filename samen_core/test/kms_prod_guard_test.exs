defmodule Samen.KmsProdGuardTest do
  @moduledoc """
  A production build keeps its master key in a directory you configure, and refuses to start without it.

  Proven here: the file-backed store's directory resolution and `init!/1` in production, and the boot guard
  `Samen.Kms.assert_prod_adapter_ready!/1` (every refusal names the variable and the create command; a prepared
  directory is admitted; the in-memory adapter is refused; development and test are untouched). The real
  `MIX_ENV=prod` run of a generated app is the flagship probe (section 2b).
  """
  use ExUnit.Case, async: false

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
    if Keyword.get(opts, :master, true), do: :ok = KeyDir.create_master_key(dir), else: File.mkdir_p!(Path.join(dir, "subjects"))
    File.chmod!(Path.join(dir, "subjects"), 0o700)
    dir
  end

  defp prod, do: fn -> :prod end

  defp refusal(fun) do
    err = assert_raise RuntimeError, fun
    err.message
  end

  defp assert_create_instructions(message) do
    assert message =~ "SAMEN_KMS_KEY_DIR"
    assert message =~ "Samen.Kms.KeyDir.create_master_key!"
    assert message =~ "mix samen.kms.create_master_key --dir"
    assert message =~ "restores master.key from its backup"
    assert message =~ "mode 0700"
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

    test "in production a verified directory is pinned and then used", %{parent: p} do
      configured = prepared(p)
      other = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, configured)
      assert :ok = FileBacked.prod_readiness()
      Application.put_env(:samen_core, :kms_key_dir, other)
      assert FileBacked.key_dir(prod()) == elem(KeyDir.realpath(configured), 1)
      FileBacked.clear_verified_dir()
      assert FileBacked.key_dir(prod()) == other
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
      assert :ok = FileBacked.prod_readiness()
      FileBacked.clear_verified_dir()

      Application.put_env(:samen_core, :kms_key_dir, prepared(p, master: false))
      assert {:error, :master_missing, _} = FileBacked.prod_readiness()

      Application.delete_env(:samen_core, :kms_key_dir)
      assert {:error, :not_configured, _} = FileBacked.prod_readiness()

      System.put_env(@var, prepared(p))
      assert :ok = FileBacked.prod_readiness()
    end
  end

  describe "Samen.Kms.assert_prod_adapter_ready!/1" do
    test "a prepared directory is admitted and pinned", %{parent: p} do
      dir = prepared(p)
      Application.put_env(:samen_core, :kms_key_dir, dir)
      assert :ok = Kms.assert_prod_adapter_ready!(prod())
      assert FileBacked.key_dir(prod()) == elem(KeyDir.realpath(dir), 1)
    end

    test "the variable alone is enough", %{parent: p} do
      System.put_env(@var, prepared(p))
      assert :ok = Kms.assert_prod_adapter_ready!(prod())
    end

    test "no directory configured is refused with the variable and the create command" do
      message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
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
        {"relative/dir", "relative path"},
        {Path.join(System.tmp_dir!(), "samen_kd_guard_absent"), "temporary storage"},
        {Path.join(p, "absent"), "not a directory"},
        {open, "closed to group and others"},
        {prepared(p, master: false), "no master.key"},
        {uninitialised, "has not been initialised"}
      ]

      for {dir, fragment} <- cases do
        Application.put_env(:samen_core, :kms_key_dir, dir)
        message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
        assert message =~ fragment, "#{inspect(dir)}: #{message}"
        assert_create_instructions(message)
      end

      Application.put_env(:samen_core, :kms_key_dir, prepared(p))
      assert :ok = Kms.assert_prod_adapter_ready!(prod())
    end

    test "an earlier key directory under the temp directory is named when none is configured, uninitialised, or its key is missing", %{parent: p} do
      tmp = Path.join(p, "tmp")
      File.mkdir_p!(tmp)
      System.put_env("TMPDIR", tmp)
      earlier = Path.join(tmp, "samen_core_keystore")
      File.mkdir_p!(Path.join(earlier, "subjects"))
      File.write!(Path.join(earlier, "master.key"), :crypto.strong_rand_bytes(32))

      message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
      assert message =~ earlier
      assert message =~ "docs/upgrade/from-v0.1.0.md"

      Application.put_env(:samen_core, :kms_key_dir, prepared(p, master: false))
      message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
      assert message =~ earlier

      Application.put_env(:samen_core, :kms_key_dir, Path.join(p, "absent"))
      refute refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end) =~ earlier

      File.rm!(Path.join(earlier, "master.key"))
      Application.delete_env(:samen_core, :kms_key_dir)
      refute refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end) =~ "docs/upgrade/from-v0.1.0.md"
    end

    test "the in-memory adapter is refused in production and admitted elsewhere" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.InMemory)
      message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
      assert message =~ "Samen.Kms.InMemory"
      assert_create_instructions(message)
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
      message = refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end)
      assert message =~ "is not a module"
      refute message =~ "UNIMPLEMENTED SKELETON"
      assert_create_instructions(message)
    end

    test "only binaries can be reserved subjects" do
      assert Kms.reserved_subject?("sys:bidx")
      refute Kms.reserved_subject?("ordinary")
      refute Kms.reserved_subject?(123)
      refute Kms.reserved_subject?(nil)
    end

    test "an adapter that declares no readiness check is admitted; a skeleton is still refused" do
      Application.put_env(:samen_core, :kms_adapter, Samen.KmsProdGuardTest.Plain)
      assert :ok = Kms.assert_prod_adapter_ready!(prod())

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)
      assert refusal(fn -> Kms.assert_prod_adapter_ready!(prod()) end) =~ "UNIMPLEMENTED SKELETON"
    end
  end

  defmodule Plain do
    @moduledoc false
  end
end
