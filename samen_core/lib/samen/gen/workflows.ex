defmodule Samen.Gen.Workflows do
  @moduledoc """
  `mix samen.gen.scope --workflows`: gives an app that exists the workflows of the framework (ADR-061), a new one or an old one.

  `plan!/2` reads the app and returns every file without writing; `reserve_abbrevs!/2` and `apply!/1` write. An app that has
  Automation already, has no web layer or no people, or was edited so far that a line has no place to go is refused before anything is
  written, with what is missing. What it writes:

    * `lib/<app>/automation.ex`, the domain with the five resources, whose prefixes `Samen.Abbrev.Allocator` picks;
    * in `config/config.exs` the domain in both lists, and the resources the engine writes to. `<App>.Vertical.Record`, where there
      is one, sends its changes to the workflows. Where the memberships are, when the app does not say it yet;
    * one migration, which calls `Samen.Automation.Migration.create_all/2`;
    * one line in the router, for the pages under `/automation`;
    * `test/workflows_test.exs`, in which a workflow runs to its decision and to its end, and the guard over the tenant mounts that
      every `mix samen.gen.scope` leaves in an app (`test/tenant_authn_coverage_test.exs`), when it is not there.
  """

  alias Samen.Abbrev.Allocator
  alias Samen.AbbrevRegistry
  alias Samen.Gen.{App, AppSource, Post}

  @resources [workflow: "Workflow", reminder: "Reminder", escalation: "Escalation", run: "Run", transition: "Transition"]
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

    abbrevs = propose!(app, registry)
    b = bindings(app, abbrevs, identity, config)
    render = &App.render(&1, b)

    writes = [
      {"lib/#{app.otp_app}/automation.ex", render.(domain())},
      {"config/config.exs", config |> Post.list_domain(path(app, "config/config.exs"), app.scope_module) |> add_config(render.(settings()))},
      {"priv/repo/migrations/#{Post.next_migration_ts(app.app_dir)}_add_automation.exs", render.(migration())},
      {"lib/#{app.otp_app}_web/router.ex", mount(router, render.(route()))},
      {"test/workflows_test.exs", render.(test())}
    ]

    for {rel, source} <- writes, do: parses!(rel, source)
    %{app: app, abbrevs: abbrevs, writes: for({rel, source} <- writes, do: {path(app, rel), source})}
  end

  @doc "Reserve the five prefixes of a plan (ADR-023), before its files are written."
  @spec reserve_abbrevs!(plan(), Path.t() | nil) :: :ok
  def reserve_abbrevs!(plan, registry \\ nil) do
    registry = registry || AbbrevRegistry.path_for(plan.app.app_dir)
    for {key, abbrev} <- plan.abbrevs, do: Allocator.reserve!(to_string(plan.app.otp_app), abbrev, owner(plan.app, key), registry)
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
      File.exists?(path(app, "lib/#{app.otp_app}/automation.ex")) -> refuse!("#{path(app, "lib/#{app.otp_app}/automation.ex")} is there already")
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

  defp propose!(app, registry) do
    names = AbbrevRegistry.load_namespaced(registry)

    {abbrevs, _names} =
      Enum.map_reduce(@resources, names, fn {key, _}, names ->
        rows = if is_map_key(names, :app), do: [:global], else: [:hosts, Access.key(to_string(app.otp_app), %{})]

        case Allocator.propose(to_string(app.otp_app), owner(app, key), names) do
          {:ok, abbrev} -> {{key, abbrev}, put_in(names, rows ++ [abbrev], owner(app, key))}
          {:error, reason} -> refuse!(reason)
        end
      end)

    abbrevs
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
      "abbrevs" => Enum.map_join(abbrevs, ", ", fn {key, abbrev} -> "#{key}: #{inspect(abbrev)}" end),
      "identity" => identity,
      "membership" => if(membership?(config), do: "", else: "config :samen_core, Samen.Identity.ActiveMember, membership: #{identity}.Membership\n"),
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

  defp owner(app, key), do: "#{app.scope_module}.#{@resources[key]}"
  defp path(app, rel), do: Path.join(app.app_dir, rel)

  # --- the files ----------------------------------------------------------------------------

  defp domain do
    """
    defmodule <%= module %>.Automation do
      @moduledoc \"\"\"
      The workflows of <%= module %> (written by `mix samen.gen.scope --workflows`): the workflow, its runs with their history, reminders and
      escalations. The framework brings the resources and the pages under `/automation`; the tables are this app's.
      \"\"\"
      use Ash.Domain, validate_config_inclusion?: false

      use Samen.Scopes.Automation,
        otp_app: :<%= otp_app %>,
        repo: <%= module %>.Repo,
        namespace: <%= module %>.Automation,
        abbrevs: %{<%= abbrevs %>}
    end
    """
  end

  defp settings do
    """
    # Workflows (written by `mix samen.gen.scope --workflows`). The changes of the `event_resources` start workflows and end their waits:
    # list each resource a workflow is about. Each one adds a query to its writes. The list is read when the resource compiles.
    config :samen_core, Samen.Automation,
      workflow_module: <%= module %>.Automation.Workflow,
      run_module: <%= module %>.Automation.Run,
      transition_module: <%= module %>.Automation.Transition,
      repo: <%= module %>.Repo,
      <%= events %>

    <%= membership %>config :samen_core, Samen.Automation.Remind, reminder_module: <%= module %>.Automation.Reminder, repo: <%= module %>.Repo
    config :samen_core, Samen.Automation.Escalate, escalation_module: <%= module %>.Automation.Escalation, repo: <%= module %>.Repo
    """
  end

  defp migration do
    """
    defmodule <%= module %>.Repo.Migrations.AddAutomation do
      @moduledoc "The tables of `<%= module %>.Automation`; the columns, the indexes and the catalog rows live in `Samen.Automation.Migration`."
      use Samen.Migration

      def up, do: Samen.Automation.Migration.create_all(__MODULE__, <%= module %>.Automation)
      def down, do: Samen.Automation.Migration.drop_all(<%= module %>.Automation)
    end
    """
  end

  defp route do
    """

        # Workflows (ADR-061): the list, the editor, the runs and the decisions, under `/automation`.
        samen_automation_routes(:automation, <%= module %>.Automation, repo: <%= module %>.Repo, labels: @current_org_labels)
    """
  end

  defp test do
    """
    defmodule <%= module %>.WorkflowsTest do
      @moduledoc "The workflows of this app work: one starts, asks an admin, and the answer takes it to its end."
      use <%= module %>.DataCase, async: false

      alias <%= module %>.Automation.{Run, Workflow}
      alias Samen.Automation.Decide
      alias <%= identity %>.{Membership, User}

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
