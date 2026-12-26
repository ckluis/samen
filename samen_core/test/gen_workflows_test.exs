defmodule Samen.Gen.WorkflowsTest do
  @moduledoc """
  `mix samen.gen.scope --workflows` adds the framework's workflows to an app that exists. The apps are the generator's own golden files,
  so the edits are made to the config and the router a generated app really has. That the result compiles, migrates and runs a workflow
  to its decision is proven in `priv/gen_post_probe.exs`.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.Workflows

  @golden Path.expand("fixtures/templates_golden", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "samen_gen_workflows_#{System.unique_integer([:positive])}_#{System.system_time(:nanosecond)}")
    app = Path.join(dir, "app")
    File.mkdir_p!(app)
    on_exit(fn -> File.rm_rf!(dir) end)
    registry = Path.join(dir, "registry.json")
    File.cp!(Samen.AbbrevRegistry.path(), registry)
    {:ok, app: app, registry: registry}
  end

  defp app!(dir, shape) do
    root = Path.join(@golden, shape)

    for file <- Path.wildcard(Path.join(root, "**/*.golden")) do
      dest = Path.join(dir, file |> Path.relative_to(root) |> String.trim_trailing(".golden"))
      File.mkdir_p!(Path.dirname(dest))
      File.cp!(file, dest)
    end

    dir
  end

  defp add!(ctx) do
    plan = Workflows.plan!(ctx.app, ctx.registry)
    Workflows.reserve_abbrevs!(plan, ctx.registry)
    Workflows.apply!(plan)
    plan
  end

  defp source(dir, rel), do: File.read!(Path.join(dir, rel))
  defp edit!(dir, rel, from, to), do: File.write!(Path.join(dir, rel), String.replace(source(dir, rel), from, to))
  defp settings(dir), do: Config.Reader.read!(Path.join(dir, "config/config.exs"), env: :test)
  defp tree(dir), do: for(file <- Path.wildcard(Path.join(dir, "**/*")), File.regular?(file), into: %{}, do: {Path.relative_to(file, dir), File.read!(file)})
  defp lines(source), do: length(String.split(source, "\n")) - 1

  test "an app made without them has neither the domain nor the route, and one command adds both", ctx do
    app!(ctx.app, "web_api")
    before = settings(ctx.app)
    refute Enum.any?(tree(ctx.app), fn {_, source} -> source =~ "samen_automation_routes" or source =~ "Samen.Scopes.Automation" end)
    modules = Path.wildcard(Path.join(ctx.app, "lib/**/*.ex"))

    add!(ctx)

    now = settings(ctx.app)
    assert now[:acme][:ash_domains] == before[:acme][:ash_domains] ++ [Samen.Scopes.Automation]
    assert now[:samen_core][:host_domains] == before[:samen_core][:host_domains] ++ [Samen.Scopes.Automation]

    # the engine finds the framework's resources, so the config names none, and the app gets no module
    assert now[:samen_core][Samen.Automation] == [event_resources: [Acme.Vertical.Record]]
    for key <- [Samen.Automation.Remind, Samen.Automation.Escalate, Samen.Scopes.Automation], do: refute(Keyword.has_key?(now[:samen_core], key))
    assert Path.wildcard(Path.join(ctx.app, "lib/**/*.ex")) == modules

    assert [migration] = Path.wildcard(Path.join(ctx.app, "priv/repo/migrations/*_add_automation.exs"))
    assert migration == Path.wildcard(Path.join(ctx.app, "priv/repo/migrations/*.exs")) |> Enum.max()
    version = Samen.Schema.latest_version()
    assert File.read!(migration) =~ "Samen.Schema.up(__MODULE__, version: #{version}, otp_app: :acme, repo: Acme.Repo)"
    # the migration of the framework's tables in a new app is at that version already
    assert File.read!(migration) =~ "Samen.Schema.down(__MODULE__, version: #{version}, otp_app: :acme, repo: Acme.Repo)"
  end

  test "the way back of the migration ends at the version the app had", ctx do
    app!(ctx.app, "web_api")
    [kernel] = Path.wildcard(Path.join(ctx.app, "priv/repo/migrations/*_samen_kernel.exs"))
    File.write!(kernel, kernel |> File.read!() |> String.replace("up(__MODULE__, version: #{Samen.Schema.latest_version()}", "up(__MODULE__, version: 3"))
    add!(ctx)
    assert [migration] = Path.wildcard(Path.join(ctx.app, "priv/repo/migrations/*_add_automation.exs"))
    assert File.read!(migration) =~ "Samen.Schema.down(__MODULE__, version: 3,"
  end

  test "the pages are behind the app's sign-in gate", ctx do
    app!(ctx.app, "web_api")
    add!(ctx)
    router = source(ctx.app, "lib/acme_web/router.ex")

    assert length(String.split(source(ctx.app, "config/config.exs"), "Samen.Identity.ActiveMember, membership:")) == 2
    assert router =~ ~s|scope "/" do\n    pipe_through(:browser)\n\n    # Workflows|
    assert router =~ "samen_automation_routes(:automation, Samen.Scopes.Automation, repo: Acme.Repo, labels: @current_org_labels)"
    assert source(ctx.app, "test/tenant_authn_coverage_test.exs") =~ "defmodule AcmeWeb.TenantAuthnCoverageTest"
  end

  test "nothing else of the app changes, and the cost in lines is small", ctx do
    app!(ctx.app, "web_api")
    before = tree(ctx.app)
    add!(ctx)
    now = tree(ctx.app)

    edited = ["config/config.exs", "lib/acme_web/router.ex"]
    assert Map.drop(before, edited) == now |> Map.take(Map.keys(before)) |> Map.drop(edited)

    # Only lines are added, but for the comma after the last domain of the two lists.
    for file <- edited do
      gone = String.split(before[file], "\n") -- String.split(now[file], "\n")
      assert Enum.all?(gone, &(String.trim(&1) == "Samen.Replay.Domain")), "#{file} lost #{inspect(gone)}"
    end

    app_lines = Enum.sum(for {file, source} <- now, not String.starts_with?(file, "test/"), do: lines(source) - lines(before[file] || ""))
    assert app_lines in 1..20, "it costs #{app_lines} lines outside the tests"
  end

  test "the tables have the framework's names; one the app gave to a resource of its own stays the app's", ctx do
    app!(ctx.app, "web_api")
    registry = Path.join(ctx.app, "priv/abbrev_registry.json")
    abbrev = Samen.Scopes.Automation.__samen_suite__().defaults[:run]
    :ok = Samen.Abbrev.Allocator.write_own!(registry, "acme", %{abbrev => "Acme.Vertical.Runner"})
    ctx = %{ctx | registry: registry}
    plan = add!(ctx)

    assert [run: other] = plan.abbrevs
    assert other != abbrev
    rows = Samen.AbbrevRegistry.load(registry)
    assert rows[abbrev] == "Acme.Vertical.Runner"
    assert rows[other] == "Samen.Scopes.Automation.Run"
    assert settings(ctx.app)[:samen_core][Samen.Scopes.Automation] == [prefixes: [run: other]]
  end

  test "CONTROL: without such a resource nothing is reserved", ctx do
    app!(ctx.app, "web_api")
    before = File.read!(ctx.registry)
    assert add!(ctx).abbrevs == []
    assert File.read!(ctx.registry) == before
  end

  test "an app without the generated record starts by hand and lists no resource", ctx do
    app!(ctx.app, "web_api")
    File.rm!(Path.join(ctx.app, "lib/acme/vertical.ex"))
    add!(ctx)
    assert settings(ctx.app)[:samen_core][Samen.Automation][:event_resources] == []
    assert source(ctx.app, "test/workflows_test.exs") =~ "trigger_manual"
    assert source(ctx.app, "test/workflows_test.exs") =~ "trigger_kind: :manual"
  end

  test "an app that does not say where its memberships are is told, and one that does keeps its line", ctx do
    app!(ctx.app, "web_api")
    line = "config :samen_core, Samen.Identity.ActiveMember, membership: Samen.Scopes.Identity.Membership"
    assert source(ctx.app, "config/config.exs") =~ line
    before = settings(ctx.app)[:samen_core][Samen.Identity.ActiveMember]

    # Commented out, the line says nothing.
    edit!(ctx.app, "config/config.exs", line, "# " <> line)
    assert settings(ctx.app)[:samen_core][Samen.Identity.ActiveMember] == nil
    add!(ctx)
    assert settings(ctx.app)[:samen_core][Samen.Identity.ActiveMember] == before
    assert length(String.split(source(ctx.app, "config/config.exs"), "\n" <> line)) == 2
  end

  describe "is refused, with nothing written, when" do
    for {name, change, message} <- [
          {"the app has them already", :twice, "lists Samen.Scopes.Automation already"},
          {"the app mounts its own", {"lib/acme/vertical.ex", "defmodule Acme.Vertical do", "defmodule Acme.Own do\n  use Samen.Scopes.Automation, otp_app: :acme\nend\n\ndefmodule Acme.Vertical do"}, "mounts Automation already"},
          {"the framework's tables are not there", {"priv/repo/migrations/20260705120000_samen_kernel.exs", "Samen.Schema.up(", "Own.up("}, "no migration of the app calls `Samen.Schema.up`"},
          {"the config has an entry", {"config/config.exs", "import Config\n", "import Config\nconfig :samen_core, Samen.Automation, repo: Acme.Repo\n"}, "entry already"},
          {"the router lost its labels", {"lib/acme_web/router.ex", "@current_org_labels", "@other"}, "`@current_org_labels`"},
          {"the router has no such scope", {"lib/acme_web/router.ex", "scope \"/\" do", "scope \"/app\" do"}, "`scope \"/\" do`"},
          {"the app has no people", {"config/config.exs", "Samen.Scopes.Identity,", ""}, "no Identity"}
        ] do
      test name, ctx do
        app!(ctx.app, "web_api")

        case unquote(Macro.escape(change)) do
          :twice -> add!(ctx)
          {file, from, to} -> edit!(ctx.app, file, from, to)
        end

        before = {tree(ctx.app), File.read!(ctx.registry)}
        error = assert_raise Mix.Error, fn -> Workflows.plan!(ctx.app, ctx.registry) end
        assert error.message =~ unquote(message)
        assert error.message =~ "Nothing was written"
        assert {tree(ctx.app), File.read!(ctx.registry)} == before
      end
    end

    test "the app has no web layer", ctx do
      app!(ctx.app, "headless")
      assert_raise Mix.Error, ~r/needs the web layer/, fn -> Workflows.plan!(ctx.app, ctx.registry) end
    end

    test "both options are given, or none", ctx do
      app!(ctx.app, "web_api")
      before = tree(ctx.app)
      run = fn args -> Mix.Tasks.Samen.Gen.Scope.run(args ++ ["--app-dir", ctx.app]) end
      assert_raise Mix.Error, ~r/not both/, fn -> run.(["--scope", "Crm", "--workflows"]) end
      assert_raise Mix.Error, ~r/missing required --scope/, fn -> run.([]) end
      assert tree(ctx.app) == before
    end
  end
end
