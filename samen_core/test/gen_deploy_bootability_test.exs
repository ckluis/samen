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
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)

      err =
        assert_raise RuntimeError, fn ->
          Samen.Kms.assert_prod_adapter_ready!(fn -> :prod end)
        end

      # The error must be ACTIONABLE: name the adapter and list the ADR-001 §8.2 obligations,
      # so an operator knows exactly why the app refuses to boot and what to do.
      assert err.message =~ "AwsKmsDynamo"
      assert err.message =~ "UNIMPLEMENTED SKELETON"
      assert err.message =~ "ADR-001 §8.2"
      assert err.message =~ "refuses to boot"
    end

    test "the skeleton refusal names a section that exists in the runbook the scaffold ships (O5)" do
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)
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
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.AwsKmsDynamo)

      assert :ok = Samen.Kms.assert_prod_adapter_ready!(fn -> :dev end)
      assert :ok = Samen.Kms.assert_prod_adapter_ready!(fn -> :test end)
    end

    test "AwsKmsDynamo declares itself an unimplemented skeleton; FileBacked does not (O5 marker)" do
      assert Samen.Kms.AwsKmsDynamo.__kms_skeleton__?() == true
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
    @commands [
      account_create: :account_create,
      account_password: :account_password,
      demo_account: :demo_account,
      operator_create: :operator_create
    ]

    test "Release has one arity-1 function per account command, each through AccountBoot and the shared AccountCommand" do
      files = Templates.files(true, true, true)
      src = render_file(files, "lib/<%= otp_app %>/release.ex", spec())
      {:ok, ast} = Code.string_to_quoted(src)

      for {fun, command} <- @commands do
        assert defines?(ast, fun, 1), "Acme.Release.#{fun}/1 is missing"
        # the same function the mix task calls
        assert src =~ "Samen.Identity.AccountCommand.#{command}/3" or src =~ "Samen.Identity.AccountCommand.#{command}(",
               "#{fun} does not call AccountCommand.#{command}"
      end

      # one boot path: the shared AccountBoot, no second key-store check
      assert src =~ "Samen.Identity.AccountBoot.start!(@app, Acme.Repo)"
      # messages that name a next step name the release form, not a mix task
      assert src =~ "@opts [form: :release]"
      assert length(Regex.scan(~r/@opts/, src)) >= 5
      refute src =~ "assert_prod_adapter_ready"

      # the task templates call the same commands (one implementation behind both)
      for {_fun, command} <- @commands do
        task = File.read!(Path.join([__DIR__, "..", "priv", "templates", "#{task_file(command)}_task_ex.eex"]))
        assert task =~ "Samen.Identity.AccountCommand.#{command}("
      end
    end

    test "a command that refuses ends the process with its exit code" do
      src = render_file(Templates.files(true, true, true), "lib/<%= otp_app %>/release.ex", spec())
      assert src =~ "code -> System.halt(code)"
    end

    test "the --deploy runtime selects the file-backed key store and not the AWS skeleton (control: the skeleton is refused)" do
      rt = render_file(Templates.files(true, true, true), "config/runtime.exs", spec())
      assert rt =~ "config :samen_core, :kms_adapter, Samen.Kms.FileBacked"
      refute rt =~ "AwsKmsDynamo"
    end

    defp task_file(:account_create), do: "account_create"
    defp task_file(:account_password), do: "account_password"
    defp task_file(:demo_account), do: "demo_account"
    defp task_file(:operator_create), do: "operator_create"

    defp defines?(ast, name, arity) do
      {_, found} =
        Macro.prewalk(ast, false, fn
          {:def, _, [{^name, _, args} | _]} = node, acc when is_list(args) -> {node, acc or length(args) == arity}
          {:def, _, [{:when, _, [{^name, _, args} | _]} | _]} = node, acc when is_list(args) -> {node, acc or length(args) == arity}
          node, acc -> {node, acc}
        end)

      found
    end
  end
end
