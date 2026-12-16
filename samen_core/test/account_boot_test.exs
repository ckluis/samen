defmodule Samen.Identity.AccountBootTest do
  @moduledoc """
  The account commands start only what they need (`Samen.Identity.AccountBoot`): the repo and the key store, never the
  application's supervision tree, endpoint or job queues (ADR-054; the generated `Release.migrate` pattern).

  A command's real boot is run by the flagship probe (`MIX_ENV=prod mix <app>.account.create`, then a script asserting
  the host application, its endpoint and Oban are not running). Here, the parts a unit can pin: the three generated
  task templates boot through `AccountBoot` and through nothing that starts the application.
  """
  use ExUnit.Case, async: true

  alias Samen.Identity.AccountBoot

  defp code_only(src) do
    src
    |> String.replace(~r/"""(?:.|\n)*?"""/, "")
    |> String.replace(~r/(?m)(?<!#)#(?!\{).*$/, "")
  end

  @templates Path.expand("../priv/templates", __DIR__)
  @tasks ~w(account_create_task_ex.eex account_password_task_ex.eex demo_account_task_ex.eex operator_create_task_ex.eex)

  # What makes a task start more than the repo and key store (or fail to use AccountBoot), read as code.
  defp findings(src) do
    code = code_only(src)

    [
      {not (code =~ "Samen.Identity.AccountBoot.start!(:<%= otp_app %>, <%= module %>.Repo)"), "does not use AccountBoot"},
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
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)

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
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)
      assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo, env_reader: fn -> :test end)
    end
  end

  test "AccountBoot starts the kernel and the database drivers, not a host application, and returns :ok on a running repo" do
    assert AccountBoot.applications() == [:samen_core, :ecto_sql, :postgrex, :ash_postgres]
    assert :ok = AccountBoot.start!(:samen_core, SamenCore.TestRepo)
  end

  describe "run_command!/4 (the release's account commands)" do
    setup do
      adapter = Application.get_env(:samen_core, :kms_adapter)
      on_exit(fn -> if adapter, do: Application.put_env(:samen_core, :kms_adapter, adapter) end)
      :ok
    end

    defp collect(fun) do
      parent = self()

      opts = [
        env_reader: fn -> :test end,
        halt: fn code -> send(parent, {:halted, code}) end,
        err: fn line -> send(parent, {:err, line}) end
      ]

      result = fun.(opts)
      {result, parent}
    end

    test "a host application that is already started in this VM: nothing runs, the VM is not halted, the cause is printed" do
      assert List.keymember?(Application.started_applications(), :samen_core, 0)
      ran = :counters.new(1, [])

      {result, _} = collect(fn opts -> AccountBoot.run_command!(:samen_core, SamenCore.TestRepo, fn -> :counters.add(ran, 1, 1); 1 end, opts) end)

      assert result == {:error, :server_running}
      assert :counters.get(ran, 1) == 0
      refute_received {:halted, _}
      assert_received {:err, line}
      assert line =~ "is running in this VM"
      assert line =~ "eval"
    end

    test "a one-off eval (the host application is not started): a failing command halts with its exit code, a succeeding one does not" do
      # an application that is loaded and not started, as the host application is under `bin/<app> eval`
      spec = {:application, :account_boot_idle, [description: ~c"idle", vsn: ~c"1", modules: [], registered: [], applications: [:kernel, :stdlib]]}
      assert :ok = :application.load(spec)
      refute List.keymember?(Application.started_applications(), :account_boot_idle, 0)

      collect(fn opts -> AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 3 end, opts) end)
      assert_received {:halted, 3}

      {ok, _} = collect(fn opts -> AccountBoot.run_command!(:account_boot_idle, SamenCore.TestRepo, fn -> 0 end, opts) end)
      assert ok == :ok
      refute_received {:halted, _}
    end
  end
end
