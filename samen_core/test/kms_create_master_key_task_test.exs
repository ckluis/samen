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
    {:ok, dir: dir}
  end

  defp run(argv), do: capture_io(fn -> CreateMasterKey.run(argv) end)

  test "creates the master key from --dir", %{dir: dir} do
    out = run(["--dir", dir])
    assert out =~ "master.key"
    assert byte_size(File.read!(Path.join(dir, "master.key"))) == 32
    assert :ok = Samen.Kms.KeyDir.check(dir)
  end

  test "creates the master key from the variable when --dir is absent", %{dir: dir} do
    System.put_env(@var, dir)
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
