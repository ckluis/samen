defmodule Samen.GenDeployBootabilityTest do
  @moduledoc """
  P2-A DEPLOY BOOTABILITY (ADR-045 §4.2 + §2.1) — the sabotage-replayable twin of the
  `--deploy` gen probe (`priv/gen_app_deploy_probe.exs`), which runs under `mix run` and so
  cannot be targeted by the `mix test`-based sabotage harness. Each guarantee below is proven
  here as a NAMED `mix test` assertion the harness can flip:

    * **O5 / X6** — an unimplemented (raise-only skeleton) KMS adapter in prod. The `--deploy` app selects the
      file-backed key store from `SAMEN_KMS_KEY_DIR`; the framework prod BOOT GUARD (`Samen.Kms.assert_prod_adapter_ready!/1`) must
      REFUSE to boot in prod rather than let the app come up green and 500 on every vault op.
    * **O4** — the generated `aud_event` migration must derive its `REVOKE` role, never ship the
      hardcoded developer laptop role `"clank"` into an adopter's prod migration.
    * **§2.1** — the generator must emit a `config/prod.exs` so a prod `import_config` does not
      abort, and that file must load under `Config.Reader` in `:prod`.

  All assertions carry a positive control (anti-tautology): a test that cannot fail is a bug.
  """
  use ExUnit.Case, async: false

  alias Samen.Gen.App, as: Gen
  alias Samen.Gen.Templates

  # A fixed, hermetic spec (no registry / filesystem touch — mirrors templates_parity_test).
  defp spec(opts \\ []) do
    Gen.build_spec(
      [module: "Acme", prefix: "ac", abbrev: "acm", target: Gen.default_target()]
      |> Keyword.merge(opts)
    )
  end

  defp render_file(files, path, spec) do
    {^path, template} = Enum.find(files, fn {p, _} -> p == path end)
    Gen.render(template, Gen.bindings(spec))
  end

  describe "O5 / X6 — the prod KMS boot guard (Samen.Kms.assert_prod_adapter_ready!/1)" do
    setup do
      saved = Application.get_env(:samen_core, :kms_adapter)

      on_exit(fn ->
        if saved,
          do: Application.put_env(:samen_core, :kms_adapter, saved),
          else: Application.delete_env(:samen_core, :kms_adapter)
      end)

      :ok
    end

    test "refuses to boot in prod when an unimplemented skeleton KMS adapter is selected (O5)" do
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)

      err =
        assert_raise RuntimeError, fn ->
          Samen.Kms.assert_prod_adapter_ready!(fn -> :prod end)
        end

      # The error must be ACTIONABLE: name the adapter and list the ADR-001 §8.2 obligations,
      # so an operator knows exactly why the app refuses to boot and what to do.
      assert err.message =~ "SkeletonKms"
      assert err.message =~ "UNIMPLEMENTED SKELETON"
      assert err.message =~ "ADR-001 §8.2"
      assert err.message =~ "refuses to boot"
    end

    test "the skeleton refusal names a section that exists in the runbook the scaffold ships (O5)" do
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)
      err = assert_raise RuntimeError, fn -> Samen.Kms.assert_prod_adapter_ready!(fn -> :prod end) end

      assert [_, section] = Regex.run(~r/docs\/runbooks\/deploy\.md, section "([^"]+)"/, err.message),
             "the refusal must name the runbook section it points at"

      runbook = File.read!(Path.join([__DIR__, "..", "priv", "templates", "deploy_runbook.eex"]))
      headings = for "## " <> h <- String.split(runbook, "\n"), do: h

      assert Enum.any?(headings, &String.starts_with?(&1, section)),
             "the runbook has no section #{inspect(section)}; its sections are #{inspect(headings)}"

      # control: a section that is not there is not found
      refute Enum.any?(headings, &String.starts_with?(&1, "Operator TODO — wire a real KMS adapter"))
    end

    test "admits a working KMS adapter in prod — positive control (O5)" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)

      parent = Path.join(Mix.Project.build_path(), "bootability_keys_#{System.unique_integer([:positive])}")
      dir = Path.join(parent, "keys")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      File.chmod!(parent, 0o755)
      ext4 = Path.join(parent, "mountinfo")
      File.write!(ext4, "36 35 98:0 / / rw - ext4 src rw\n")
      # the location rules are proven in kms_key_dir_test.exs; here the checkout's own location must not matter
      opts = [temp_roots: [], mountinfo: ext4, trusted_root: parent]
      :ok = Samen.Kms.KeyDir.create_master_key(dir, opts)
      saved_dir = Application.get_env(:samen_core, :kms_key_dir)
      Application.put_env(:samen_core, :kms_key_dir, dir)

      on_exit(fn ->
        Samen.Kms.FileBacked.clear_verified_dir()
        if saved_dir, do: Application.put_env(:samen_core, :kms_key_dir, saved_dir), else: Application.delete_env(:samen_core, :kms_key_dir)
        File.rm_rf!(parent)
      end)

      assert :ok = Samen.Kms.assert_prod_adapter_ready!(fn -> :prod end, opts)
    end

    test "refuses a working adapter in prod while its key directory is not prepared (O5)" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
      saved_dir = Application.get_env(:samen_core, :kms_key_dir)
      Application.delete_env(:samen_core, :kms_key_dir)
      saved_var = System.get_env("SAMEN_KMS_KEY_DIR")
      System.delete_env("SAMEN_KMS_KEY_DIR")

      on_exit(fn ->
        if saved_dir, do: Application.put_env(:samen_core, :kms_key_dir, saved_dir)
        if saved_var, do: System.put_env("SAMEN_KMS_KEY_DIR", saved_var)
      end)

      err = assert_raise RuntimeError, fn -> Samen.Kms.assert_prod_adapter_ready!(fn -> :prod end) end
      assert err.message =~ "SAMEN_KMS_KEY_DIR"
    end

    test "the three in-repo hosts call the KMS boot guard from their application module (O5)" do
      root = Path.expand("../..", __DIR__)

      for host <- ["demo", "driftwood", "pawchart"] do
        {:ok, ast} = root |> Path.join("#{host}/lib/#{host}/application.ex") |> File.read!() |> Code.string_to_quoted()
        assert start_calls_guard?(ast), "#{host}/application.ex must call the KMS boot guard from start/2"
      end
    end

    test "the guard-call check reads code, not comments (control)" do
      {:ok, called} = Code.string_to_quoted("defmodule A do\n def start(_t, _a) do\n Samen.Kms.assert_prod_adapter_ready!()\n :ok\n end\nend")
      {:ok, commented} = Code.string_to_quoted("defmodule A do\n def start(_t, _a) do\n # Samen.Kms.assert_prod_adapter_ready!()\n :ok\n end\nend")
      {:ok, elsewhere} = Code.string_to_quoted("defmodule A do\n def other do\n Samen.Kms.assert_prod_adapter_ready!()\n end\n def start(_t, _a), do: :ok\nend")
      assert start_calls_guard?(called)
      refute start_calls_guard?(commented)
      refute start_calls_guard?(elsewhere)
    end

    test "is a no-op in dev even with a skeleton adapter selected — env-scope control (O5)" do
      Application.put_env(:samen_core, :kms_adapter, SamenCore.Support.SkeletonKms)

      assert :ok = Samen.Kms.assert_prod_adapter_ready!(fn -> :dev end)
      assert :ok = Samen.Kms.assert_prod_adapter_ready!(fn -> :test end)
    end

    test "an unwritten adapter declares itself a skeleton; FileBacked does not (O5 marker)" do
      assert SamenCore.Support.SkeletonKms.__kms_skeleton__?() == true
      refute function_exported?(Samen.Kms.FileBacked, :__kms_skeleton__?, 0)
    end
    # The remote call `Samen.Kms.assert_prod_adapter_ready!()` inside the body of `start/2`.
    defp start_calls_guard?(ast) do
      {_, found} =
        Macro.prewalk(ast, false, fn
          {:def, _, [{:start, _, [_, _]}, [do: body]]} = node, acc ->
            {node, acc or body_calls_guard?(body)}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp body_calls_guard?(body) do
      {_, found} =
        Macro.prewalk(body, false, fn
          {{:., _, [{:__aliases__, _, [:Samen, :Kms]}, :assert_prod_adapter_ready!]}, _, _} = node, _acc -> {node, true}
          node, acc -> {node, acc}
        end)

      found
    end
  end

  describe "O4 — the generated aud_event migration derives its REVOKE role" do
    test "the generated aud_event migration derives the DB app role, never a hardcoded 'clank' (O4)" do
      files = Templates.files(true, true, true)
      migration = render_file(files, "priv/repo/migrations/20260705020000_aud_event.exs", spec())

      # The defect: `REVOKE UPDATE, DELETE ON aud_event FROM clank` — a developer's laptop role.
      refute migration =~ "clank",
             "the generated aud_event migration must not ship a hardcoded 'clank' laptop role"

      # Positive control: the role IS resolved (the derivation seam is present), so the refute
      # above is meaningful — the REVOKE still happens, just against a derived role.
      assert migration =~ "REVOKE UPDATE, DELETE ON aud_event"
      assert migration =~ ":aud_event_app_role"
      assert migration =~ "Keyword.get(:username)" or migration =~ ":username"
    end
  end

  describe "§2.1 — the generator emits a loadable config/prod.exs" do
    test "config/prod.exs is emitted for the headless, web, and deploy sets (§2.1)" do
      for files <- [Templates.files(false, false, false), Templates.files(true, false, false), Templates.files(true, true, true)] do
        paths = Enum.map(files, &elem(&1, 0))
        assert "config/prod.exs" in paths, "every generated app set must emit config/prod.exs"
      end
    end

    test "the emitted config/prod.exs loads under Config.Reader in :prod without aborting (§2.1)" do
      files = Templates.files(true, true, true)
      rendered = render_file(files, "config/prod.exs", spec())

      dir = System.tmp_dir!() |> Path.join("samen_prod_exs_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      path = Path.join(dir, "prod.exs")

      try do
        File.write!(path, rendered)
        # A prod config-load must not abort (the §2.1 defect was the MISSING file).
        assert is_list(Config.Reader.read!(path, env: :prod))
      after
        File.rm_rf!(dir)
      end
    end
  end

  describe "the release carries the account commands (first account on a packaged release)" do
    @commands [:account_create, :account_password, :demo_account, :operator_create, :member_add, :account_connect]

    defp release_ast do
      src = render_file(Templates.files(true, true, true), "lib/<%= otp_app %>/release.ex", spec())
      {src, elem(Code.string_to_quoted(src), 1)}
    end

    # the body of `def`/`defp name(...)` (with or without a guard), read from the parsed module
    defp body_of(ast, kind, name) do
      {_, found} =
        Macro.prewalk(ast, nil, fn
          {^kind, _, [{:when, _, [{^name, _, _} | _]}, body]} = node, nil -> {node, body}
          {^kind, _, [{^name, _, _}, body]} = node, nil -> {node, body}
          node, acc -> {node, acc}
        end)

      found
    end

    # the names of the `Samen.Identity.<module>.<name>` functions a body calls (calls and captures alike)
    defp calls_of(body, module) do
      {_, names} =
        Macro.prewalk(body, [], fn
          {{:., _, [{:__aliases__, _, [:Samen, :Identity, ^module]}, name]}, _, _} = node, acc -> {node, [name | acc]}
          node, acc -> {node, acc}
        end)

      names |> Enum.uniq() |> Enum.sort()
    end

    defp uses_opts?(body) do
      {_, found} =
        Macro.prewalk(body, false, fn
          {:@, _, [{:opts, _, _}]} = node, _ -> {node, true}
          node, acc -> {node, acc}
        end)

      found
    end

    defp local_calls_of(body, name) do
      {_, found} =
        Macro.prewalk(body, false, fn
          {^name, _, args} = node, _ when is_list(args) -> {node, true}
          node, acc -> {node, acc}
        end)

      found
    end

    # What is wrong with the release module's public account functions (an empty list: nothing).
    defp release_findings(ast) do
      for command <- @commands, finding <- command_findings(ast, command), do: finding
    end

    defp command_findings(ast, command) do
      case body_of(ast, :def, command) do
        nil ->
          ["#{command}/1 is missing"]

        body ->
          own = calls_of(body, :AccountCommand) -- [:mods, :stdio]

          [
            if(local_calls_of(body, :server_command), do: nil, else: "#{command} does not go through server_command"),
            if(own == [command], do: nil, else: "#{command} calls #{inspect(own)}"),
            if(uses_opts?(body), do: nil, else: "#{command} does not pass the release form")
          ]
          |> Enum.reject(&is_nil/1)
      end
    end

    test "each release function goes through the shared runner, calls ITS OWN AccountCommand function and passes the release form" do
      {_src, ast} = release_ast()
      assert release_findings(ast) == []
    end

    test "control: the same check finds a swapped command, a function that skips the shared runner and one that drops the release form" do
      {src, _ast} = release_ast()
      parse = fn text -> elem(Code.string_to_quoted(text), 1) end

      swapped = String.replace(src, "&Samen.Identity.AccountCommand.account_password(&1, &2, &3, @opts)", "&Samen.Identity.AccountCommand.account_create(&1, &2, &3, @opts)")
      refute swapped == src
      assert Enum.any?(release_findings(parse.(swapped)), &(&1 =~ "account_password calls"))

      skipped = String.replace(src, "def demo_account(args) when is_list(args), do: server_command(args, ", "def demo_account(args) when is_list(args), do: other_runner(args, ")
      refute skipped == src
      assert "demo_account does not go through server_command" in release_findings(parse.(skipped))

      no_form = String.replace(src, "&Samen.Identity.AccountCommand.account_create(&1, &2, &3, @opts)", "&Samen.Identity.AccountCommand.account_create(&1, &2, &3)")
      refute no_form == src
      assert "account_create does not pass the release form" in release_findings(parse.(no_form))
    end

    test "the shared runner boots through AccountBoot.run_command! and holds no second key-store check" do
      {src, ast} = release_ast()
      body = body_of(ast, :defp, :server_command)
      assert calls_of(body, :AccountBoot) == [:run_command!]
      assert :mods in calls_of(body, :AccountCommand) and :stdio in calls_of(body, :AccountCommand)
      assert src =~ "@opts [form: :release]"
      refute src =~ "assert_prod_adapter_ready"
      refute src =~ "System.halt"
    end

    test "the mix tasks call the same AccountCommand functions (one implementation behind both)" do
      for command <- @commands do
        task = File.read!(Path.join([__DIR__, "..", "priv", "templates", "#{command}_task_ex.eex"]))
        assert task =~ "Samen.Identity.AccountCommand.#{command}("
      end
    end

    @kms_commands %{kms_report: :report, kms_accept_lost_keys: :accept_lost_keys, kms_reshred: :reshred, kms_after_restore: :after_restore, kms_erasure_list: :erasure_list}
    # their mix tasks are the framework's own, `mix samen.kms.<task>`
    @kms_framework_commands %{kms_rotation: :rotation, kms_import: :import, kms_export: :export}

    # What is wrong with the release module's key store functions (an empty list: nothing): each hands its own task to
    # the shared runner, and the runner boots through `AccountBoot.run_command!` and runs `Reconcile.command` in the release form.
    defp kms_findings(ast) do
      per_function =
        for {name, task} <- Map.merge(@kms_commands, @kms_framework_commands), finding <- kms_function_findings(ast, name, task), do: finding

      runner = body_of(ast, :defp, :kms_command)

      runner_findings =
        cond do
          is_nil(runner) -> ["kms_command is missing"]
          calls_of(runner, :AccountBoot) != [:run_command!] -> ["kms_command does not boot through AccountBoot.run_command!"]
          not uses_kms_opts?(runner) -> ["kms_command does not pass the release form"]
          true -> []
        end

      per_function ++ runner_findings
    end

    defp kms_function_findings(ast, name, task) do
      case body_of(ast, :def, name) do
        nil ->
          ["#{name}/1 is missing"]

        body ->
          if local_args_of(body, :kms_command) == [task], do: [], else: ["#{name} runs #{inspect(local_args_of(body, :kms_command))}"]
      end
    end

    # the atoms a body passes as the first argument of a `name(task, ...)` call
    defp local_args_of(body, name) do
      {_, found} =
        Macro.prewalk(body, [], fn
          {^name, _, [task | _]} = node, acc when is_atom(task) -> {node, [task | acc]}
          node, acc -> {node, acc}
        end)

      found
    end

    defp uses_kms_opts?(body) do
      {_, found} =
        Macro.prewalk(body, false, fn
          {:@, _, [{:kms_opts, _, _}]} = node, _ -> {node, true}
          node, acc -> {node, acc}
        end)

      found
    end

    test "each release key store function runs ITS OWN Reconcile task through the shared runner, in the release form" do
      {src, ast} = release_ast()
      assert kms_findings(ast) == []
      assert calls_of_kms(body_of(ast, :defp, :kms_command)) == [:command, :stdio]
      assert src =~ ~s(form: :release, release: )
      refute src =~ "System.halt"
    end

    test "control: the same check finds a swapped key store task, a function that skips the runner and a runner that drops the release form" do
      {src, _ast} = release_ast()
      parse = fn text -> elem(Code.string_to_quoted(text), 1) end

      swapped = String.replace(src, "def kms_reshred(args) when is_list(args), do: kms_command(:reshred, args)", "def kms_reshred(args) when is_list(args), do: kms_command(:accept_lost_keys, args)")
      refute swapped == src
      assert Enum.any?(kms_findings(parse.(swapped)), &(&1 =~ "kms_reshred runs [:accept_lost_keys]"))

      skipped = String.replace(src, "def kms_report(args) when is_list(args), do: kms_command(:report, args)", "def kms_report(args) when is_list(args), do: other_runner(:report, args)")
      refute skipped == src
      assert "kms_report runs []" in kms_findings(parse.(skipped))

      no_form = String.replace(src, "Samen.Kms.Reconcile.stdio(), @kms_opts)", "Samen.Kms.Reconcile.stdio(), [])")
      refute no_form == src
      assert "kms_command does not pass the release form" in kms_findings(parse.(no_form))
    end

    test "the mix tasks call the same Reconcile.command with the same task (one implementation behind both)" do
      for {name, task} <- @kms_commands do
        mix = File.read!(Path.join([__DIR__, "..", "priv", "templates", "#{name}_task_ex.eex"]))
        assert mix =~ "Samen.Kms.Reconcile.command(:#{task}, args"
      end

      for {_name, task} <- @kms_framework_commands do
        mix = File.read!(Path.join([__DIR__, "..", "lib", "mix", "tasks", "samen.kms.#{task}.ex"]))
        assert mix =~ "Reconcile.command(:#{task}, args"
      end
    end

    defp calls_of_kms(body) do
      {_, names} =
        Macro.prewalk(body, [], fn
          {{:., _, [{:__aliases__, _, [:Samen, :Kms, :Reconcile]}, name]}, _, _} = node, acc -> {node, [name | acc]}
          node, acc -> {node, acc}
        end)

      names |> Enum.uniq() |> Enum.sort()
    end

    # The rendered runtime config, read the way a release reads it at boot.
    defp runtime_config(source) do
      path = Path.join(System.tmp_dir!(), "runtime_eval_#{System.unique_integer([:positive])}.exs")
      File.write!(path, source)

      env = %{
        "DATABASE_URL" => "postgres://u:p@h/db?sslmode=require",
        "SECRET_KEY_BASE" => String.duplicate("z", 64),
        "PHX_HOST" => "example.test",
        "MAIL_PROVIDER" => "none"
      }

      saved = Map.new(Map.keys(env) ++ ["SAMEN_KMS_KEY_DIR", "POSTMARK_SERVER_TOKEN", "MAIL_FROM"], &{&1, System.get_env(&1)})

      try do
        for k <- ["SAMEN_KMS_KEY_DIR", "POSTMARK_SERVER_TOKEN", "MAIL_FROM"], do: System.delete_env(k)
        for {k, v} <- env, do: System.put_env(k, v)
        Config.Reader.read!(path, env: :prod)
      after
        for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
        File.rm(path)
      end
    end

    test "evaluated in production, the --deploy runtime config selects the file-backed key store, with no AWS settings" do
      rt = render_file(Templates.files(true, true, true), "config/runtime.exs", spec())
      core = runtime_config(rt)[:samen_core]
      assert core[:kms_adapter] == Samen.Kms.FileBacked
      refute Keyword.has_key?(core, Samen.Kms.AwsKmsDynamo)
      refute Keyword.has_key?(core, :aws_kms_dynamo_enabled)
    end

    test "an app on the managed key store selects it in config/config.exs, and its runtime config selects no other" do
      files = Templates.files(true, true, true, :database)
      assert render_file(files, "config/config.exs", spec()) =~ ~r/^config :samen_core, :kms_adapter, Samen\.Kms\.DatabaseBacked$/m
      rt = render_file(files, "config/runtime.exs", spec())
      refute Keyword.has_key?(runtime_config(rt)[:samen_core] || [], :kms_adapter)
      # the framework reads the master key; the config neither reads nor holds it
      refute rt =~ ~r/get_env\("SAMEN_KMS_MASTER_KEYS"|fetch_secret!\.\(\s*"SAMEN_KMS_MASTER_KEYS"/
    end

    test "control: the same evaluation sees the AWS skeleton when the line selects it" do
      rt = render_file(Templates.files(true, true, true), "config/runtime.exs", spec())
      sabotaged = String.replace(rt, "config :samen_core, :kms_adapter, Samen.Kms.FileBacked", "config :samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo")
      refute sabotaged == rt
      assert runtime_config(sabotaged)[:samen_core][:kms_adapter] == Samen.Kms.AwsKmsDynamo
    end
  end
end
