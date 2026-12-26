defmodule Samen.Gen.Workflows do
  @moduledoc """
  `mix samen.gen.scope --workflows`: gives an app that exists the workflows of the framework (ADR-061), a new one or an old one.

  `plan!/2` reads the app and returns every file without writing; `reserve_abbrevs!/2` and `apply!/1` write. An app that has
  Automation already, has no web layer or no people, or was edited so far that a line has no place to go is refused before anything is
  written, with what is missing. The resources are the framework's (`Samen.Scopes.Automation`, ADR-058), so the app gets no module. What
  it writes:

    * in `config/config.exs` the domain in both lists, and the resources whose changes the workflows see. `<App>.Vertical.Record`, where
      there is one, is the first. Where the memberships are, when the app does not say it yet. Another name for a table whose own name
      the app has given to a resource of its own, picked and reserved by `Samen.Abbrev.Allocator`;
    * one migration, which calls `Samen.Schema.up/2`;
    * one line in the router, for the pages under `/automation`;
    * `test/workflows_test.exs`, in which a workflow runs to its decision and to its end, and the guard over the tenant mounts that
      every `mix samen.gen.scope` leaves in an app (`test/tenant_authn_coverage_test.exs`), when it is not there.
  """

  alias Samen.Abbrev.Allocator
  alias Samen.AbbrevRegistry
  alias Samen.Gen.{App, AppSource, Post}

  @suite Samen.Scopes.Automation
  @scope_open ~r/scope "\/" do\n[ \t]*pipe_through\(:browser\)\n/

  @type plan :: %{app: struct(), abbrevs: keyword(String.t()), writes: [{Path.t(), String.t()}]}

  @doc "Every file the installation needs, computed and checked but not written. `registry` is the file of the abbrev registry, the app's by default."
  @spec plan!(Path.t(), Path.t() | nil) :: plan()
  def plan!(app_dir, registry \\ nil) do
    registry = registry || AbbrevRegistry.path_for(app_dir)
    app = Post.build_scope_spec(app_dir: app_dir, scope: "Automation")
    config = read!(app, "config/config.exs")
    router = read!(app, "lib/#{app.otp_app}_web/router.ex")
    refuse_mounted!(app, config)

    identity =
      AppSource.identity(app.app_dir, app.app_module) || refuse!("the app has no Identity: a workflow acts for a person, and people decide in it")

    abbrevs = renamed!(app, registry)
    b = app |> bindings(abbrevs, identity, config) |> Map.merge(versions!(app))
    render = &App.render(&1, b)

    writes = [
      {"config/config.exs", config |> Post.list_domain(path(app, "config/config.exs"), inspect(@suite)) |> add_config(render.(settings()))},
      {"priv/repo/migrations/#{Post.next_migration_ts(app.app_dir)}_add_automation.exs", render.(migration())},
      {"lib/#{app.otp_app}_web/router.ex", mount(router, render.(route()))},
      {"test/workflows_test.exs", render.(test())}
    ]

    for {rel, source} <- writes, do: parses!(rel, source)
    %{app: app, abbrevs: abbrevs, writes: for({rel, source} <- writes, do: {path(app, rel), source})}
  end

  @doc "Reserve the names a plan had to pick (ADR-023), before its files are written."
  @spec reserve_abbrevs!(plan(), Path.t() | nil) :: :ok
  def reserve_abbrevs!(plan, registry \\ nil) do
    registry = registry || AbbrevRegistry.path_for(plan.app.app_dir)
    for {role, abbrev} <- plan.abbrevs, do: Allocator.reserve!(to_string(plan.app.otp_app), abbrev, owner(role), registry)
    :ok
  end

  @doc "Write a plan. Returns the paths written."
  @spec apply!(plan()) :: [Path.t()]
  def apply!(%{app: app, writes: writes}) do
    for {path, source} <- writes do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
    end

    Post.write_authn_coverage_guard!(app)
    Enum.map(writes, &elem(&1, 0))
  end

  # --- what is refused ---------------------------------------------------------------------

  defp refuse_mounted!(app, config) do
    mounted = for file <- Path.wildcard(path(app, "lib/**/*.ex")), File.read!(file) =~ ~r/^\s*use Samen\.Scopes\.Automation\b/m, do: file

    cond do
      mounted != [] -> refuse!("#{hd(mounted)} mounts Automation already")
      config =~ ~r/^[^#\n]*\bSamen\.Scopes\.Automation\b/m -> refuse!("config/config.exs lists Samen.Scopes.Automation already")
      config =~ ~r/^\s*config\s*\(?\s*:samen_core,\s*Samen\.Automation\b/m -> refuse!("config/config.exs has a `Samen.Automation` entry already")
      true -> :ok
    end
  end

  defp read!(app, rel) do
    case File.read(path(app, rel)) do
      {:ok, source} -> source
      {:error, _} -> refuse!("there is no #{path(app, rel)}. Workflows are a page, so the app needs the web layer")
    end
  end

  # The tables have the framework's names. One that the app gave to a resource of its own stays the app's, and the framework's table gets
  # another (`Samen.Suite.Names.clash/3`).
  defp renamed!(app, registry) do
    names = AbbrevRegistry.load_namespaced(registry)
    host = to_string(app.otp_app)
    rows = if is_map_key(names, :app), do: names.global, else: Map.get(names.hosts, host, %{})

    for {role, abbrev} <- @suite.__samen_suite__().defaults, owner = rows[abbrev], owner not in [nil, owner(role)] do
      case is_map_key(names, :app) && Allocator.propose(host, owner(role), names) do
        {:ok, other} -> {role, other}
        {:error, reason} -> refuse!(reason)
        false -> refuse!("#{owner} of this app has the name #{abbrev} of a table of the workflows. Give the app a registry of its own first (`mix samen.abbrev.extract`)")
      end
    end
  end

  # What the new migration goes up to, and the version the last one before it left.
  defp versions!(app) do
    sources = app |> path("priv/repo/migrations/*.exs") |> Path.wildcard() |> Enum.map(&File.read!/1)

    case for(source <- sources, [_, n] <- Regex.scan(~r/Samen\.Schema\.up\(\s*__MODULE__,\s*version:\s*(\d+)/, source), do: String.to_integer(n)) do
      [] -> refuse!("no migration of the app calls `Samen.Schema.up`, so the framework's tables are not there. The upgrade guide says how they come, in steps C2 and D33")
      before -> %{"up" => to_string(Samen.Schema.latest_version()), "down" => to_string(Enum.max(before))}
    end
  end

  defp parses!(rel, source) do
    with {:error, _} <- Code.string_to_quoted(source, emit_warnings: false), do: refuse!("#{rel} could not be edited: the result would not compile")
  end

  @spec refuse!(String.t()) :: no_return()
  defp refuse!(why), do: Mix.raise("mix samen.gen.scope --workflows: #{why}. Nothing was written.")

  # --- the edits ----------------------------------------------------------------------------

  # Before the last `import_config`, so an environment file can still override.
  defp add_config(source, block) do
    case Regex.scan(~r/^import_config\b/m, source, return: :index) do
      [] ->
        String.trim_trailing(source) <> "\n\n" <> block

      found ->
        [{start, _}] = List.last(found)
        binary_part(source, 0, start) <> block <> "\n" <> binary_part(source, start, byte_size(source) - start)
    end
  end

  # The labels carry the sign-in gate, so a router without them has no place for the line.
  defp mount(router, line) do
    unless router =~ ~r/^\s*@current_org_labels\b/m and router =~ @scope_open,
      do: refuse!("the router has no `@current_org_labels` and `scope \"/\" do` with `pipe_through(:browser)`, as a generated app has them")

    Regex.replace(@scope_open, router, &(&1 <> line), global: false)
  end

  defp bindings(app, abbrevs, identity, config) do
    record = "#{app.app_module}.Vertical.Record"
    record? = Enum.any?(Path.wildcard(path(app, "lib/#{app.otp_app}/**/*.ex")), &(File.read!(&1) =~ "defmodule #{record} do"))

    %{
      "module" => app.app_module,
      "otp_app" => to_string(app.otp_app),
      "prefixes" => if(abbrevs == [], do: "", else: "\nconfig :samen_core, Samen.Scopes.Automation, prefixes: [#{Enum.map_join(abbrevs, ", ", fn {role, abbrev} -> "#{role}: #{inspect(abbrev)}" end)}]"),
      "identity" => identity,
      "membership" => if(membership?(config), do: "", else: "\nconfig :samen_core, Samen.Identity.ActiveMember, membership: #{identity}.Membership"),
      "events" => if(record?, do: "event_resources: [#{record}]", else: "event_resources: []"),
      "trigger" => if(record?, do: ~s|trigger_kind: :resource_event, resource_key: "#{record}", event: "created"|, else: "trigger_kind: :manual"),
      "start" =>
        if(record?,
          do: "#{record} |> Ash.Changeset.for_create(:create, %{org_id: org, name: \"Lamp\"}) |> Ash.create!(authorize?: false)",
          else: "{:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: org})"
        ),
      "workflow" => if(record?, do: "_workflow", else: "workflow")
    }
  end

  # Whose rights a workflow acts with, and who may decide in it: an app made by an earlier release may not say it yet.
  defp membership?(config), do: config =~ ~r/^[^#\n]*(?:Samen\.Identity\.ActiveMember,\s*membership:|\bapprover_membership:)/m

  defp owner(role), do: @suite |> Samen.Suite.Names.resource_module(role) |> inspect()
  defp path(app, rel), do: Path.join(app.app_dir, rel)

  # --- the files ----------------------------------------------------------------------------

  defp settings do
    """
    # Workflows (written by `mix samen.gen.scope --workflows`). The changes of the `event_resources` start workflows and end their waits:
    # list each resource a workflow is about. Each one adds a query to its writes. The list is read when the resource compiles.
    config :samen_core, Samen.Automation, <%= events %><%= membership %><%= prefixes %>
    """
  end

  defp migration do
    """
    defmodule <%= module %>.Repo.Migrations.AddAutomation do
      @moduledoc "The tables of the workflows (`Samen.Scopes.Automation`), at version <%= up %> of the framework's schema."
      use Ecto.Migration

      def up, do: Samen.Schema.up(__MODULE__, version: <%= up %>, otp_app: :<%= otp_app %>, repo: <%= module %>.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: <%= down %>, otp_app: :<%= otp_app %>, repo: <%= module %>.Repo)
    end
    """
  end

  defp route do
    """

        # Workflows (ADR-061): the list, the editor, the runs and the decisions, under `/automation`.
        samen_automation_routes(:automation, Samen.Scopes.Automation, repo: <%= module %>.Repo, labels: @current_org_labels)
    """
  end

  defp test do
    """
    defmodule <%= module %>.WorkflowsTest do
      @moduledoc "The workflows of this app work: one starts, asks an admin, and the answer takes it to its end."
      use <%= module %>.DataCase, async: false

      alias <%= identity %>.{Membership, User}
      alias Samen.Automation.Decide
      alias Samen.Scopes.Automation.{Run, Workflow}

      setup do
        start_supervised!({Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))})
        org = Ecto.UUID.generate()
        name = %{handle: "ada", org_id: org, full_name: %{first: "Ada", last: "Lovelace"}, emails: ["ada@example.com"]}
        ada = create!(User, name)
        create!(Membership, %{org_id: org, user_id: ada.id, role: :admin})
        {:ok, org: org, admin: Samen.Scope.new(%{id: ada.id, org_id: org, role: :admin})}
      end

      defp create!(resource, attrs), do: resource |> Ash.Changeset.for_create(:create, attrs) |> Ash.create!(authorize?: false)
      defp work, do: for(queue <- [:automation, :automation_steps], do: Oban.drain_queue(queue: queue, with_recursion: true))

      test "a workflow runs to its decision, and the decision takes it to its end", %{org: org, admin: admin} do
        steps = [
          %{
            "key" => "ask",
            "kind" => "person",
            "title" => "Is this right?",
            "config" => %{"role" => "admin"},
            "outcomes" => [%{"key" => "yes", "label" => "Yes", "to" => "end"}, %{"key" => "no", "label" => "No", "to" => "end"}]
          }
        ]

        <%= workflow %> =
          create!(Workflow, %{org_id: org, owner_id: admin.actor.id, name: "Check it", status: :active, steps: steps, <%= trigger %>})

        <%= start %>
        work()
        assert [%{state: :waiting, current_step: "ask"} = run] = Ash.read!(Run, scope: admin)

        # Somebody of another organisation neither sees the run nor decides in it.
        stranger = Samen.Scope.new(%{id: Ecto.UUID.generate(), org_id: Ecto.UUID.generate(), role: :admin})
        assert Ash.read!(Run, scope: stranger) == []
        assert {:error, _refused} = Decide.decide(stranger, run.id, run.step_seq, "yes")

        assert {:ok, _decided} = Decide.decide(admin, run.id, run.step_seq, "yes")
        work()
        assert [%{state: :succeeded}] = Ash.read!(Run, scope: admin)
      end

      test "the pages are mounted, and the scan of the schedules is in the crontab" do
        assert "/automation" in Enum.map(<%= module %>Web.Router.__routes__(), & &1.path)
        opts = Samen.Jobs.install_defaults(repo: <%= module %>.Repo, plugins: [Oban.Plugins.Pruner])
        {_, cron} = List.keyfind(opts[:plugins], Oban.Plugins.Cron, 0)
        assert Workflow.ScheduleScanScheduler in Enum.map(cron[:crontab], &elem(&1, 1))
      end
    end
    """
  end
end
