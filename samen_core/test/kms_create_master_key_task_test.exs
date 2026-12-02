defmodule Samen.KmsCreateMasterKeyTaskTest do
  @moduledoc """
  `mix samen.kms.create_master_key` creates a production key directory's master key once: from `--dir`, else from
  `SAMEN_KMS_KEY_DIR`. A second run refuses and leaves the key untouched; an unknown flag is refused before anything
  is written.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Samen.Kms.CreateMasterKey

  @var "SAMEN_KMS_KEY_DIR"

  setup do
    parent = Path.join(Path.join(Mix.Project.build_path(), "kms_task_test"), "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    File.chmod!(parent, 0o755)
    saved = System.get_env(@var)
    System.delete_env(@var)

    on_exit(fn ->
      if saved, do: System.put_env(@var, saved), else: System.delete_env(@var)
      File.rm_rf!(parent)
    end)

    dir = Path.join(parent, "keys")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    ext4 = Path.join(parent, "mountinfo_ext4")
    File.write!(ext4, "36 35 98:0 / / rw - ext4 src rw\n")
    Process.put(:base_opts, temp_roots: [], mountinfo: ext4, trusted_root: parent)
    saved_cfg = Application.get_env(:samen_core, :kms_key_dir)
    Application.delete_env(:samen_core, :kms_key_dir)
    on_exit(fn -> if saved_cfg, do: Application.put_env(:samen_core, :kms_key_dir, saved_cfg) end)
    {:ok, dir: dir}
  end

  # The location rules are proven in kms_key_dir_test.exs; the seams keep these tests independent of where the
  # checkout lives.
  defp run(argv), do: capture_io(fn -> CreateMasterKey.run(argv, Process.get(:base_opts)) end)

  test "creates the master key from --dir", %{dir: dir} do
    out = run(["--dir", dir])
    assert out =~ "master.key"
    assert byte_size(File.read!(Path.join(dir, "master.key"))) == 32
    assert {:ok, _} = Samen.Kms.KeyDir.check(dir, Process.get(:base_opts))
  end

  test "creates the master key from the variable when --dir is absent", %{dir: dir} do
    System.put_env(@var, dir)
    run([])
    assert byte_size(File.read!(Path.join(dir, "master.key"))) == 32
  end

  test "the configured :kms_key_dir is used when --dir is absent, and wins over the variable", %{dir: dir} do
    System.put_env(@var, Path.join(dir, "elsewhere"))
    Application.put_env(:samen_core, :kms_key_dir, dir)
    run([])
    assert byte_size(File.read!(Path.join(dir, "master.key"))) == 32
  end

  test "--dir wins over the variable", %{dir: dir} do
    System.put_env(@var, Path.join(dir, "elsewhere"))
    run(["--dir", dir])
    assert File.exists?(Path.join(dir, "master.key"))
  end

  test "a second run refuses and the key is unchanged", %{dir: dir} do
    run(["--dir", dir])
    before = File.read!(Path.join(dir, "master.key"))
    err = assert_raise Mix.Error, fn -> run(["--dir", dir]) end
    assert err.message =~ "already exists"
    assert File.read!(Path.join(dir, "master.key")) == before
  end

  test "with no directory it refuses naming the variable" do
    err = assert_raise Mix.Error, fn -> run([]) end
    assert err.message =~ @var
  end

  test "an unknown flag or a positional argument is refused before anything is written", %{dir: dir} do
    err = assert_raise Mix.Error, fn -> run(["--dir", dir, "--no-such-flag"]) end
    assert err.message =~ "mix samen.kms.create_master_key: unknown flag --no-such-flag"
    refute File.exists?(Path.join(dir, "master.key"))
    assert_raise Mix.Error, fn -> run(["--dir", dir, "stray"]) end
    refute File.exists?(Path.join(dir, "master.key"))
  end
end
