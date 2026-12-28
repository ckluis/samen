defmodule Samen.Schema.WorkflowSuitesMoveTest do
  @moduledoc """
  A deployed app moves its own Automation, Chat and CMS into the framework's suites (`Samen.Schema.V08`, ADR-058), against a database
  built from the migrations driftwood and demo had (`test/fixtures/old_app_workflows`), stamped at version 1. The suites under test are
  those of `SamenCore.Support.MovedSuites`, compiled with those apps' names; the step is V08's own.

  Rows written before the move mean the same afterwards. A job the release before put in the queue runs in this one, and one of this
  release carries the names the release before knows.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias Samen.Schema.{Status, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.{Automation, Chat, Cms}
  alias SamenCore.TestRepo

  @app_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @workflows Path.expand("../fixtures/old_app_workflows", __DIR__)
  @v1 20_300_921_000_000
  @v2 20_300_922_000_000

  # V08, for the suites compiled with the old apps' names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V08}

    @suites [
      automation: SamenCore.Support.MovedSuites.Automation,
      chat: SamenCore.Support.MovedSuites.Chat,
      cms: SamenCore.Support.MovedSuites.Cms
    ]

    defdelegate create_sql(group), to: V08
    defdelegate indexes(group), to: V08
    defdelegate shape(group), to: V08
    defdelegate drop_sql(group), to: V08
    defdelegate removed_later(group), to: V08

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V08.meta()
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites, __MODULE__)
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.WorkflowSuitesMoveTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule JobTables do
    use Ecto.Migration
    def up, do: Oban.Migration.up()
    def down, do: Oban.Migration.down()
  end

  # step D102 of the upgrade guide, for an app with an Automation of its own
  defmodule TimeZones do
    use Ecto.Migration
    def change, do: alter(table(:dwf_workflow), do: add(:dwf_schedule_time_zone, :text))
  end

  # what the generator of an earlier release wrote, for a module that is gone
  defmodule AllAtOnce do
    use Ecto.Migration
    def up, do: Samen.Automation.Migration.create_all(__MODULE__, Driftwood.Automation)
  end

  # The modules the deployed apps have today. Their Automation is not here: the scans and workers of the suite keep its names, so the two
  # cannot be in one build.
  defmodule Elixir.Driftwood.Chat do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Chat,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Chat,
      abbrevs: %{thread: "dct", participant: "dcp", message: "dcm", disclosure_setting: "dcd"}
  end

  defmodule Elixir.Demo.CmsScope do
    use Ash.Domain, validate_config_inclusion?: false
    use Samen.Scopes.Cms, otp_app: :samen_core, repo: SamenCore.TestRepo, namespace: Demo.CmsScope
  end

  @suites [Automation, Chat, Cms]

  setup_all do
    Scratch.start_all!("workflows")
    :ok
  end

  setup do
    MovedSuites.run!(@suites)
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @app_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), @workflows)
    Scratch.migrate(repo(), [{20_300_920_000_000, JobTables}, {20_300_920_000_001, TimeZones}])
    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)

    # the old migrations ran in the old release: the catalog names the app's own modules
    for module <- resources() do
      [_, former] = Names.names_of(module)
      q("UPDATE tam_table SET tam_resource = $1 WHERE tam_resource = $2", [former, inspect(module)])
    end

    Scratch.migrate(repo(), [{@v1, One}])

    before = TestRepo.get_dynamic_repo()
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))
    on_exit(fn -> TestRepo.put_dynamic_repo(before) end)
    {:ok, org: Ash.UUID.generate()}
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp resources, do: Enum.flat_map(@suites, &Ash.Domain.Info.resources/1)
  defp move, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  defp back, do: Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)
  defp rows, do: Map.new(Step.tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY 1")})
  defp indexes(shape), do: for({table, %{"indexes" => indexes}} <- shape, {name, _} <- indexes, do: {table, name})
  defp actor(org), do: %{id: Ash.UUID.generate(), org_id: org, role: :admin, kind: :tenant, plane: :tenant}
  # the release before does not know the suites
  defp as_before(fun) do
    listed = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, listed -- @suites)
    fun.()
  after
    MovedSuites.run!(@suites)
  end

  defp create!(module, org, attrs, action \\ :create) do
    module |> Ash.Changeset.for_create(action, Map.put(attrs, :org_id, org), actor: actor(org)) |> Ash.create!()
  end

  # what the release before wrote with its own Automation
  defp workflow!(org, more \\ []) do
    row = Keyword.merge([name: "Weekly check", status: "active", trigger_kind: "schedule", schedule_cron: "0 8 * * 1", next_fire_at: ago(60), owner_id: uuid(Ash.UUID.generate())], more)
    insert!("dwf_workflow", "dwf", org, row)
  end

  defp ago(seconds), do: NaiveDateTime.utc_now() |> NaiveDateTime.add(-seconds) |> NaiveDateTime.truncate(:second)

  defp insert!(table, prefix, org, row) do
    row = row ++ [org_id: uuid(org), inserted_at: ~N[2026-12-01 09:00:00], updated_at: ~N[2026-12-01 09:00:00]]
    columns = Enum.map_join(row, ", ", fn {name, _} -> "#{prefix}_#{name}" end)
    marks = Enum.map_join(1..length(row), ", ", &"$#{&1}")
    [[id]] = q("INSERT INTO #{table} (#{columns}) VALUES (#{marks}) RETURNING #{prefix}_id", Keyword.values(row))
    Ecto.UUID.load!(id)
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)
  defp column(id, column), do: q("SELECT #{column} FROM dwf_workflow WHERE dwf_id = $1", [uuid(id)]) |> hd() |> hd()

  # a conversation with one person in it, who wrote one message, written by `namespace`'s modules
  defp conversation!(namespace, org) do
    [thread, participant, message] = for name <- [:ChatThread, :ChatParticipant, :ChatMessage], do: Module.concat(namespace, name)
    conversation = create!(thread, org, %{subject: "Late load"})
    person = create!(participant, org, %{thread_id: conversation.id, principal_id: Ash.UUID.generate(), handle: "Dispatcher", full_name: "Ana Rivera"})
    {conversation, person, create!(message, org, %{thread_id: conversation.id, participant_id: person.id, body: "Call me on 555 0100"})}
  end

  defp read!(module, id, org, field), do: module |> Ash.Query.ensure_selected([field]) |> Ash.Query.do_filter(id: id) |> Ash.read_one!(actor: actor(org))

  test "a database from the old migrations is adopted: its rows are unchanged, and only the missing lookup indexes are added", %{org: org} do
    workflow = workflow!(org)
    insert!("dru_run", "dru", org, workflow_id: uuid(workflow), dispatch_key: "k-1")
    {conversation, _person, _message} = conversation!(Driftwood.Chat, org)
    page = create!(Demo.CmsScope.Page, org, %{title: "Welcome"})
    schema = Scratch.everything()
    rows = rows()

    move()

    assert rows() == rows
    after_ = Scratch.everything()
    without = fn shape -> Map.new(Map.delete(shape, "samen_schema_version"), fn {table, shape} -> {table, Map.delete(shape, "indexes")} end) end
    assert without.(after_) == without.(schema)
    assert indexes(schema) -- indexes(after_) == []

    # the ones that are not there yet: the page of each list, a list by its name and the list of runs
    assert Enum.sort(indexes(after_) -- indexes(schema)) == [
             {"cbl_block", "cbl_block_org_id_idx"},
             {"cbl_block_versions", "cbl_block_versions_org_id_idx"},
             {"cmd_media", "cmd_media_org_id_idx"},
             {"cnv_navigation", "cnv_navigation_org_id_idx"},
             {"cpg_page", "cpg_page_org_id_idx"},
             {"cpg_page_versions", "cpg_page_versions_org_id_idx"},
             {"cpt_post", "cpt_post_org_id_idx"},
             {"cpt_post_versions", "cpt_post_versions_org_id_idx"},
             {"csm_seo_meta", "csm_seo_meta_org_id_idx"},
             {"dcd_disclosure_setting", "dcd_disclosure_setting_org_id_idx"},
             {"dcm_message", "dcm_message_org_id_idx"},
             {"dcp_participant", "dcp_participant_org_id_idx"},
             {"dct_thread", "dct_thread_org_id_idx"},
             {"des_escalation", "des_escalation_org_id_idx"},
             {"drm_reminder", "drm_reminder_org_id_idx"},
             {"dru_run", "dru_run_org_id_idx"},
             {"dru_run", "dru_run_org_inserted_at_id_idx"},
             {"dwf_workflow", "dwf_workflow_org_name_id_idx"}
           ]

    assert %{"automation" => "adopted", "chat" => "adopted", "cms" => "adopted"} = Version.groups(repo(), "samen")
    assert %{"adopted_from" => "Demo.CmsScope", "prefixes" => %{"page_version" => "cpv"}} = Version.names(repo(), "samen")[inspect(Cms)]
    assert [["#{inspect(Cms)}.Page.Version"]] == q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'cpg_page_versions'")
    assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: Moved)
    assert Ash.get!(Automation.Workflow, workflow, actor: actor(org)).name == "Weekly check"
    assert Ash.get!(Chat.ChatThread, conversation.id, actor: actor(org)).subject == "Late load"
    assert Ash.get!(Cms.Page, page.id, actor: actor(org)).title == "Welcome"
    assert {:error, _} = Ash.get(Cms.Page, page.id, actor: actor(Ash.UUID.generate()))
  end

  test "a migration that lays every table for a module that is gone makes the tables under the app's names, and they are adopted" do
    refute Code.ensure_loaded?(Driftwood.Automation)
    tables = SuiteMove.tables(Automation)
    columns = fn -> for {table, shape} <- Scratch.everything(), table in tables, into: %{}, do: {table, shape["columns"]} end
    # today's tables: without the columns only an earlier release reads
    gone = Samen.Schema.EarlierEngines.columns(%{workflow: "dwf", run: "dru"})
    before = Enum.reduce(gone, columns.(), fn {table, column}, tables -> update_in(tables, [table], &Map.delete(&1, column)) end)
    assert map_size(before) == 5

    for table <- tables, do: q("DROP TABLE #{table} CASCADE")
    q("DROP FUNCTION dtr_transition_refuse_update()")
    Scratch.migrate(repo(), [{20_300_930_000_000, AllAtOnce}])
    assert columns.() == before

    move()
    assert Samen.Schema.Version.groups(repo(), "samen")["automation"] == "adopted"
  end

  # each change is a migration of its own, and a busy machine takes its time for them
  @tag timeout: :infinity
  test "what differs in another way is refused by name, and nothing is changed" do
    [[lets_through]] = q("SELECT pg_get_functiondef('dtr_transition_refuse_update'::regproc)")

    for {change, name, undo} <- [
          {"DROP INDEX dru_run_dispatch_key_idx", "dru_run_dispatch_key_idx", "CREATE UNIQUE INDEX dru_run_dispatch_key_idx ON dru_run (dru_dispatch_key)"},
          {"ALTER TABLE cpg_page ADD COLUMN cpg_colour text", "cpg_colour", "ALTER TABLE cpg_page DROP COLUMN cpg_colour"},
          # the history of the runs must refuse a change, by a trigger that is there and does it
          {"ALTER TABLE dtr_transition DISABLE TRIGGER dtr_transition_append_only", "dtr_transition_append_only", "ALTER TABLE dtr_transition ENABLE TRIGGER dtr_transition_append_only"},
          {"CREATE OR REPLACE FUNCTION dtr_transition_refuse_update() RETURNS TRIGGER LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$", "dtr_transition_append_only", lets_through}
        ] do
      q(change)
      before = Scratch.everything()
      error = assert_raise Samen.Schema.AdoptionError, fn -> move() end
      assert Exception.message(error) =~ name
      assert Scratch.everything() == before
      q(undo)
    end

    # CONTROL: as it was, it moves
    move()
  end

  test "names and messages of before stay protected: their organisation reads them, an operator without a grant does not", %{org: org} do
    {_conversation, person, message} = conversation!(Driftwood.Chat, org)
    move()
    {_conversation, person_now, message_now} = conversation!(Chat, org)

    for {module, id, field, text} <- [
          {Chat.ChatParticipant, person.id, :full_name, "Rivera"},
          {Chat.ChatMessage, message.id, :body, "555 0100"},
          {Chat.ChatParticipant, person_now.id, :full_name, "Rivera"},
          {Driftwood.Chat.ChatParticipant, person_now.id, :full_name, "Rivera"},
          {Driftwood.Chat.ChatMessage, message_now.id, :body, "555 0100"}
        ] do
      record = read!(module, id, org, field)
      clear = resolve_on_plane(record, module, :tenant, repo: TestRepo)
      masked = resolve_on_plane(record, module, :operator, repo: TestRepo)
      assert Map.fetch!(clear, field) =~ text
      assert_plane_masked!(Map.fetch!(masked, field), Map.fetch!(clear, field))
    end
  end

  test "the note of a reminder of the suite is protected too", %{org: org} do
    move()
    at = DateTime.add(DateTime.utc_now(), 3600)
    assert {:ok, reminder} = Samen.Automation.Remind.schedule(%{org_id: org, recipient_id: Ash.UUID.generate(), subject_ref: "samen:crm.company:1", remind_at: at, note: "Ask Ana Rivera", source: :user})
    assert [["vt_" <> _]] = q("SELECT pii_drm_note FROM drm_reminder")

    record = read!(Automation.Reminder, reminder.id, org, :note)
    clear = resolve_on_plane(record, Automation.Reminder, :tenant, repo: TestRepo)
    assert clear.note =~ "Rivera"
    assert_plane_masked!(resolve_on_plane(record, Automation.Reminder, :operator, repo: TestRepo).note, clear.note)
  end

  describe "a job in the queue" do
    @worker Driftwood.Automation.Workflow.ScheduleScanWorker

    test "of the release before runs in this one: the workflow starts, and its next time is set", %{org: org} do
      id = workflow!(org)
      # what the scan of the release before wrote into the queue
      job = %Oban.Job{args: %{"primary_key" => %{"id" => id}}, attempt: 1, max_attempts: 3}
      move()

      assert {:ok, _} = @worker.perform(job)
      assert NaiveDateTime.compare(column(id, "dwf_next_fire_at"), NaiveDateTime.utc_now()) == :gt
      assert [["Samen.Automation.DispatchWorker", ^id]] = q("SELECT worker, args ->> 'workflow_id' FROM oban_jobs")
    end

    test "of this release carries the names the release before knows", %{org: org} do
      move()
      workflow = Ash.get!(Automation.Workflow, workflow!(org), actor: actor(org))

      jobs =
        for resource <- [Automation.Workflow, Automation.Reminder, Automation.Escalation, Automation.Run], trigger <- AshOban.Info.oban_triggers(resource),
            do: {trigger.scheduler_module_name, trigger.worker_module_name}

      assert jobs == [
               {Driftwood.Automation.Workflow.ScheduleScanScheduler, @worker},
               {Driftwood.Automation.Reminder.ReminderDueScheduler, Driftwood.Automation.Reminder.ReminderDueWorker},
               {Driftwood.Automation.Escalation.EscalationDueScheduler, Driftwood.Automation.Escalation.EscalationDueWorker},
               {Driftwood.Automation.Run.StepDueScheduler, Driftwood.Automation.Run.StepDueWorker}
             ]

      job = AshOban.build_trigger(workflow, :schedule_scan)
      assert job.changes.worker == inspect(@worker)
      assert job.changes.args.primary_key == %{id: workflow.id}
      # CONTROL: in a new app they carry the suite's name
      assert [%{worker_module_name: Samen.Scopes.Automation.Workflow.ScheduleScanWorker}] = AshOban.Info.oban_triggers(Samen.Scopes.Automation.Workflow)
    end
  end

  test "the engine finds the resources of the listed suite with no line of config, and a line from before the move means them too" do
    config = Application.get_env(:samen_core, Samen.Automation, [])
    on_exit(fn -> Application.put_env(:samen_core, Samen.Automation, config) end)
    found = fn -> [Samen.Automation.workflow_module(), Samen.Automation.run_module(), Samen.Automation.transition_module(), Samen.Automation.repo()] end
    suite = [Automation.Workflow, Automation.Run, Automation.Transition, TestRepo]

    assert found.() == suite
    assert Samen.Automation.Escalate.configured?()
    assert Samen.Automation.resource(nil, :escalation) == Automation.Escalation

    former = [workflow_module: Driftwood.Automation.Workflow, run_module: Driftwood.Automation.Run, transition_module: Driftwood.Automation.Transition]
    Application.put_env(:samen_core, Samen.Automation, config ++ former)
    assert found.() == suite

    # an app that names a workflow of its own keeps its runs out of the suite's tables
    Application.put_env(:samen_core, Samen.Automation, config ++ [workflow_module: SamenCore.Support.AutomationFixture.Workflow])
    assert found.() == [SamenCore.Support.AutomationFixture.Workflow, nil, nil, TestRepo]
    refute Samen.Automation.Escalate.configured?()

    # CONTROL: an app that lists no such suite and names no module has none
    Application.put_env(:samen_core, Samen.Automation, config)
    as_before(fn -> assert found.() == [nil, nil, nil, nil] end)
    as_before(fn -> refute Samen.Automation.Escalate.configured?() end)
  end

  test "a page keeps its history: the changes of before and those of the suite are one list", %{org: org} do
    page = create!(Demo.CmsScope.Page, org, %{title: "Welcome"})
    move()
    Cms.Page |> Ash.get!(page.id, actor: actor(org)) |> Ash.Changeset.for_update(:update, %{title: "Hello"}, actor: actor(org)) |> Ash.update!()

    for module <- [Cms.Page.Version, Demo.CmsScope.Page.Version] do
      changes = module |> Ash.Query.do_filter(version_source_id: page.id) |> Ash.Query.sort(version_inserted_at: :asc) |> Ash.read!(actor: actor(org))
      assert for(change <- changes, do: change.changes["title"] || change.changes[:title]) == ["Welcome", "Hello"]
    end
  end

  test "a record keeps the key it was linked under, whichever of its names asks" do
    assert Samen.ObjectKey.key_for(Chat.ChatThread) == "chat.chat_thread"
    assert Samen.ObjectKey.key_for(Cms.Post) == "cms_scope.post"
    assert Enum.sort(Samen.ObjectKey.same("cms.post")) == ["cms.post", "cms_scope.post"]
    assert {:ok, Cms.Post} = Names.resolve("Demo.CmsScope.Post")
    assert {:ok, Automation.Workflow} = Names.resolve("Driftwood.Automation.Workflow")
  end

  test "rolling back keeps every table, row and index, and the app's own modules read them", %{org: org} do
    row = q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
    move()
    {conversation, _person, _message} = conversation!(Chat, org)
    rows = rows()
    built = indexes(Scratch.everything())
    back()

    assert rows() == rows
    assert indexes(Scratch.everything()) == built
    assert q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s") == row
    assert [["Driftwood.Chat.ChatThread"]] = q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'dct_thread'")
    assert Ash.get!(Driftwood.Chat.ChatThread, conversation.id, actor: actor(org)).subject == "Late load"
    # the history of the runs still refuses a change
    assert [["dtr_transition_refuse_update"]] = q("SELECT proname::text FROM pg_proc WHERE proname LIKE '%refuse_update'")
  end

  test "a resource of a suite is the one the app's own mount defined: the same fields, actions and rules" do
    described = fn module ->
      text = fn term -> term |> inspect(limit: :infinity, printable_limit: :infinity) |> String.replace("CmsScope", "Cms") |> String.replace(["SamenCore.Support.MovedSuites.", "Driftwood.", "Demo."], "") end
      attributes = for attribute <- Ash.Resource.Info.attributes(module), do: {attribute.name, attribute.type, attribute.source, attribute.allow_nil?, attribute.public?}
      actions = for action <- Ash.Resource.Info.actions(module), do: {action.name, action.type, action.primary?, Map.get(action, :accept)}
      rules = for policy <- Ash.Policy.Info.policies(module), do: {text.(policy.condition), for(check <- policy.policies, do: {check.type, text.(check.check)})}
      %{attributes: attributes, actions: actions, rules: rules, relationships: for(r <- Ash.Resource.Info.relationships(module), do: {r.name, r.type, text.(r.destination)})}
    end

    for module <- resources() -- Ash.Domain.Info.resources(Automation) do
      [_, former] = Names.names_of(module)
      assert described.(module) == described.(Module.concat([former]))
      assert %{attributes: [_ | _], actions: [_ | _], rules: [_ | _]} = described.(module)
    end
  end
end
