defmodule Samen.Identity.AccountBootTest do
  @moduledoc """
  The account commands and the key store commands start only what they need (`Samen.Identity.AccountBoot`): the repo and the key store, never the
  application's supervision tree, endpoint or job queues (ADR-054; the generated `Release.migrate` pattern).

  A command's real boot is run by the flagship probe (`MIX_ENV=prod mix <app>.account.create`, then a script asserting
  the host application, its endpoint and Oban are not running). Here, the parts a unit can pin: the six generated
  task templates boot through `AccountBoot` and through nothing that starts the application.
  """
  # not async: it shares the sandbox connection and sets the app's key store, both of the whole node
  use ExUnit.Case, async: false

  alias Samen.Identity.AccountBoot

  defp code_only(src) do
    src
    |> String.replace(~r/"""(?:.|\n)*?"""/, "")
    |> String.replace(~r/(?m)(?<!#)#(?!\{).*$/, "")
  end

  @templates Path.expand("../priv/templates", __DIR__)
  @tasks ~w(account_connect_task_ex.eex account_create_task_ex.eex account_password_task_ex.eex demo_account_task_ex.eex member_add_task_ex.eex operator_create_task_ex.eex
            kms_report_task_ex.eex kms_accept_lost_keys_task_ex.eex kms_reshred_task_ex.eex kms_bind_task_ex.eex
            kms_after_restore_task_ex.eex kms_erasure_list_task_ex.eex)

  # What makes a task start more than the repo and key store (or fail to use AccountBoot), read as code.
  defp findings(src) do
    code = code_only(src)

    [
      {not (code =~ "Samen.Identity.AccountBoot.start!(:<%= otp_app %>, <%= module %>.Repo"), "does not use AccountBoot"},
      {not (code =~ ~s|Mix.Task.run("app.config")|), "does not load the config"},
      {code =~ "app.start", "starts the application"},
      {code =~ "SeedBoot", "boots through the seed boot (the whole tree)"},
      {code =~ "ensure_all_started(:<%= otp_app %>)", "starts the application"},
      {code =~ "Endpoint", "names the endpoint"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  test "every account task boots through AccountBoot and starts neither the application nor the endpoint" do
    for task <- @tasks, do: assert(findings(File.read!(Path.join(@templates, task))) == [], task)
  end

  test "control: the same detector finds a task that starts the application, one that boots through the seed boot, one that names the endpoint" do
    good = File.read!(Path.join(@templates, "account_password_task_ex.eex"))

    bad_app = String.replace(good, ~s|Mix.Task.run("app.config")|, ~s|Mix.Task.run("app.start")|)
    assert "starts the application" in findings(bad_app)
    assert "does not load the config" in findings(bad_app)

    bad_seed = String.replace(good, "Samen.Identity.AccountBoot.start!(:<%= otp_app %>, <%= module %>.Repo)", "Samen.SeedBoot.start!(:<%= otp_app %>, X.Endpoint)")
    found = findings(bad_seed)
    assert "does not use AccountBoot" in found
    assert "boots through the seed boot (the whole tree)" in found
    assert "names the endpoint" in found

    # and a mention in the docs is not a finding
    assert findings(good <> "\n# app.start SeedBoot Endpoint\n") == []
  end

  describe "the command refuses where the server would refuse (Samen.Kms.assert_prod_adapter_ready!/2)" do
    setup do
      adapter = Application.get_env(:samen_core, :kms_adapter)
      dir = Application.get_env(:samen_core, :kms_key_dir)

      on_exit(fn ->
        if adapter, do: Application.put_env(:samen_core, :kms_adapter, adapter), else: Application.delete_env(:samen_core, :kms_adapter)
        Application.put_env(:samen_core, :kms_key_dir, dir)
      end)

      :ok
    end

    test "a production environment with an unimplemented key-store adapter: the command refuses, naming it" do
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)

      error =
        assert_raise RuntimeError, fn ->
          ExUnit.CaptureLog.capture_log(fn -> AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :prod end) end)
        end

      assert error.message =~ "UNIMPLEMENTED SKELETON"
    end

    test "a production environment with a key directory the check refuses (a temporary path): the command refuses" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
      Application.put_env(:samen_core, :kms_key_dir, Path.join(System.tmp_dir!(), "account_boot_refused_#{System.unique_integer([:positive])}"))

      error =
        assert_raise RuntimeError, fn ->
          ExUnit.CaptureLog.capture_log(fn -> AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :prod end) end)
        end

      assert error.message =~ ~r/temporary|SAMEN_KMS_KEY_DIR/i
    end

    test "control: outside production the same adapters are not refused" do
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)
      assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :test end)
    end
  end

  describe "a key directory that belongs to another database (Samen.Kms.Binding)" do
    alias Samen.Kms.FileBacked

    @base Path.join(Mix.Project.build_path(), "account_boot_binding_test")

    setup do
      Samen.TestSandbox.shared!(SamenCore.TestRepo)
      id = System.unique_integer([:positive])
      a = Path.join(@base, "a#{id}")
      b = Path.join(@base, "b#{id}")

      for d <- [a, b] do
        # a directory of an earlier run that was stopped before it cleaned up must not be taken for this test's own
        File.rm_rf!(d)
        File.mkdir_p!(d)
        File.chmod!(d, 0o700)
        :ok = Samen.Kms.KeyDir.create_master_key!(d)
      end

      saved = {Application.get_env(:samen_core, :kms_adapter), Application.get_env(:samen_core, :kms_key_dir)}
      Application.put_env(:samen_core, :kms_adapter, FileBacked)
      Application.put_env(:samen_core, :kms_key_dir, a)
      SamenCore.TestRepo.delete_all(Samen.Vault.VaultRow)
      SamenCore.TestRepo.query!("DELETE FROM kms_store_binding")
      {:ok, _} = Samen.Vault.store_field("abb-#{id}", :pii_email, :emails, "a@example.test", SamenCore.TestRepo)

      on_exit(fn ->
        {adapter, dir} = saved
        if adapter, do: Application.put_env(:samen_core, :kms_adapter, adapter), else: Application.delete_env(:samen_core, :kms_adapter)
        Application.put_env(:samen_core, :kms_key_dir, dir)
        FileBacked.clear_verified_dir()
        File.rm_rf!(a)
        File.rm_rf!(b)
      end)

      {:ok, a: a, b: b}
    end

    test "control: the directory the database is bound to starts the command in production", %{a: a} do
      Application.put_env(:samen_core, :kms_key_dir, a)
      assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :prod end)
    end

    test "another valid directory refuses the command in production, naming both identifiers; the key store commands say it themselves", %{b: b} do
      Application.put_env(:samen_core, :kms_key_dir, b)

      error =
        assert_raise Samen.Kms.Binding.Refused, fn ->
          ExUnit.CaptureLog.capture_log(fn -> AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :prod end) end)
        end

      assert error.message =~ "belongs to another database"
      assert error.message =~ "SAMEN_KMS_KEY_DIR"
      assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :prod end, binding: :report)
    end

    test "outside production the command starts", %{b: b} do
      Application.put_env(:samen_core, :kms_key_dir, b)
      assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :dev end)
    end
  end

  test "AccountBoot starts the kernel and the database drivers, not a host application, and returns :ok on a running repo" do
    assert AccountBoot.applications() == [:samen_core, :ecto_sql, :postgrex, :ash_postgres]
    assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo)
  end

  describe "run_command!/4 (the release's account commands)" do
    import ExUnit.CaptureIO

    setup do
      adapter = Application.get_env(:samen_core, :kms_adapter)
      on_exit(fn -> if adapter, do: Application.put_env(:samen_core, :kms_adapter, adapter) end)
      :ok
    end

    defp opts_with(extra) do
      parent = self()
      [env_reader: fn -> :test end, halt: fn code -> send(parent, {:halted, code}) end] ++ extra
    end

    test "a host application that is already started in this VM: the refusal is printed to the caller and raised, nothing runs, the VM is not halted" do
      assert List.keymember?(Application.started_applications(), :samen_core, 0)
      ran = :counters.new(1, [])
      command = fn -> :counters.add(ran, 1, 1); 1 end

      out =
        capture_io(fn ->
          error = assert_raise RuntimeError, fn -> AccountBoot.run_command!(:samen_core, SamenCore.TestRepo, command, opts_with(one_off?: true)) end
          assert error.message =~ "is running in this VM"
        end)

      assert out =~ "error: samen_core is running in this VM"
      assert out =~ "eval"
      assert :counters.get(ran, 1) == 0
      refute_received {:halted, _}
    end

    test "not a one-off eval (an rpc on a node that is still starting): the same refusal, the host application need not be started" do
      assert_idle_app()

      out =
        capture_io(fn ->
          assert_raise RuntimeError, fn -> AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 1 end, opts_with(one_off?: false)) end
        end)

      assert out =~ "not a one-off eval"
      refute_received {:halted, _}
    end

    test "the one-off is decided by RELEASE_COMMAND: eval runs, anything else is refused" do
      assert_idle_app()
      saved = System.get_env("RELEASE_COMMAND")
      on_exit(fn -> if saved, do: System.put_env("RELEASE_COMMAND", saved), else: System.delete_env("RELEASE_COMMAND") end)

      System.put_env("RELEASE_COMMAND", "rpc")
      capture_io(fn -> assert_raise RuntimeError, fn -> AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 0 end, opts_with([])) end end)

      System.put_env("RELEASE_COMMAND", "eval")
      assert :ok = AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 0 end, opts_with([]))
    end

    test "a one-off eval (the host application is not started): a failing command halts with its exit code, a succeeding one does not" do
      assert_idle_app()

      AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 3 end, opts_with(one_off?: true))
      assert_received {:halted, 3}

      assert :ok = AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 0 end, opts_with(one_off?: true))
      refute_received {:halted, _}
    end

    # An application that is loaded and not started, as the host application is under `bin/<app> eval`; unloaded after.
    defp assert_idle_app do
      spec = {:application, :account_boot_idle, [description: ~c"idle", vsn: ~c"1", modules: [], registered: [], applications: [:kernel, :stdlib]]}
      assert :ok = :application.load(spec)
      on_exit(fn -> :application.unload(:account_boot_idle) end)
      refute List.keymember?(Application.started_applications(), :account_boot_idle, 0)
    end
  end
end
