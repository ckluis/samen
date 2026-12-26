defmodule Samen.Schema.RecordSuitesMoveTest do
  @moduledoc """
  A deployed app moves its own Work and Tags into the framework's suites (`Samen.Schema.V06`, ADR-058), against a database built from
  the migrations driftwood had (`test/fixtures/old_app_records`), stamped at version 1. The suites under test are
  `SamenCore.Support.MovedSuites.Work` and `.Tags`, compiled with that app's names; the step is V06's own.

  Rows written by the app's own modules mean the same afterwards: a task keeps its project and its subtasks, a tag stays on the
  record it was put on, and both releases read and write one table.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Status, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.{Tags, Work}
  alias SamenCore.TestRepo

  @app_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @records Path.expand("../fixtures/old_app_records", __DIR__)
  @v1 20_300_901_000_000
  @v2 20_300_902_000_000

  # V06, for the suites compiled with the old app's names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V06}

    @suites [work: SamenCore.Support.MovedSuites.Work, tags: SamenCore.Support.MovedSuites.Tags]

    defdelegate create_sql(group), to: V06
    defdelegate indexes(group), to: V06
    defdelegate shape(group), to: V06

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V06.meta()
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.RecordSuitesMoveTest.Step]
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

  # the modules the deployed app has today
  defmodule Elixir.Driftwood.Work do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Work,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Work,
      abbrevs: %{project: "dwp", task: "dwt"}
  end

  defmodule Elixir.Driftwood.Tags do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Tags,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Tags,
      abbrevs: %{tag: "ftt", tagging: "tft"}
  end

  setup_all do
    Scratch.start_all!("records")
    :ok
  end

  setup do
    MovedSuites.run!([Work, Tags])
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @app_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), @records)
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
  defp resources, do: Enum.flat_map([Work, Tags], &Ash.Domain.Info.resources/1)
  defp move, do: Scratch.migrate(repo(), [{@v1, One}, {@v2, Two}])
  defp back, do: Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)
  defp rows, do: Map.new(Step.tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY 1")})
  defp indexes(shape), do: for({table, %{"indexes" => indexes}} <- shape, {name, _} <- indexes, do: {table, name})
  defp actor(org), do: %{id: Ash.UUID.generate(), org_id: org, role: :admin, kind: :tenant, plane: :tenant}

  defp create!(module, org, attrs) do
    module |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor(org)) |> Ash.create!()
  end

  test "a database from the old migrations is adopted: its rows are unchanged, and only the missing lookup indexes are added", %{org: org} do
    project = create!(Driftwood.Work.Project, org, %{name: "Roof"})
    task = create!(Driftwood.Work.Task, org, %{title: "Order tiles", project_id: project.id})
    tag = create!(Driftwood.Tags.Tag, org, %{name: "urgent"})
    create!(Driftwood.Tags.Tagging, org, %{tag_id: tag.id, subject_key: "work.task", subject_id: task.id})
    schema = Scratch.everything()
    rows = rows()

    move()

    assert rows() == rows
    after_ = Scratch.everything()
    without = fn shape -> Map.new(Map.delete(shape, "samen_schema_version"), fn {table, shape} -> {table, Map.delete(shape, "indexes")} end) end
    assert without.(after_) == without.(schema)
    assert indexes(schema) -- indexes(after_) == []

    assert Enum.sort(indexes(after_) -- indexes(schema)) == [
             {"dwp_project", "dwp_project_org_id_idx"},
             {"dwt_task", "dwt_task_dwt_custom_crm_refs_company_id_idx"},
             {"dwt_task", "dwt_task_dwt_custom_crm_refs_person_id_idx"},
             {"dwt_task", "dwt_task_org_title_id_idx"},
             {"ftt_tag", "ftt_tag_org_id_idx"},
             {"tft_tagging", "tft_tagging_org_id_idx"}
           ]

    assert %{"work" => "adopted", "tags" => "adopted"} = Version.groups(repo(), "samen")
    assert Version.names(repo(), "samen")[inspect(Work)]["adopted_from"] == "Driftwood.Work"
    assert [["#{inspect(Work)}.Task"]] == q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'dwt_task'")
    assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: Moved)
  end

  test "an index that keeps a tag's name or an attachment unique is not the step's to add: it refuses and names it" do
    for name <- ~w(ftt_tag_org_name_live_index tft_tagging_tag_subject_index) do
      [[definition]] = q("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [name])
      q("DROP INDEX #{name}")
      before = Scratch.everything()
      error = assert_raise Samen.Schema.AdoptionError, fn -> move() end
      assert Exception.message(error) =~ name
      assert Scratch.everything() == before
      q(definition)
    end

    # CONTROL: with both in place it moves
    move()
  end

  test "tasks and tags of before are what the framework's modules read, and the release before reads what they write", %{org: org} do
    project = create!(Driftwood.Work.Project, org, %{name: "Roof"})
    parent = create!(Driftwood.Work.Task, org, %{title: "Order tiles", project_id: project.id})
    child = create!(Driftwood.Work.Task, org, %{title: "Measure", parent_id: parent.id})
    move()

    task = Ash.get!(Work.Task, parent.id, actor: actor(org), load: [:project, :subtasks])
    assert %{title: "Order tiles", project: %Work.Project{name: "Roof"}, subtasks: [%Work.Task{title: "Measure"}]} = task

    # another organisation sees none of it, whichever module it asks
    for module <- [Work.Task, Driftwood.Work.Task], do: assert({:error, _} = Ash.get(module, parent.id, actor: actor(Ash.UUID.generate())))

    written = create!(Work.Task, org, %{title: "Call the roofer", project_id: project.id})
    assert Ash.get!(Driftwood.Work.Task, written.id, actor: actor(org)).title == "Call the roofer"

    # archiving a task takes its subtasks along, as the app's own module did: the suite's signals reach the suite's rows
    task |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor(org)) |> Ash.destroy!()
    assert [[true]] = q("SELECT dwt_archived_at IS NOT NULL FROM dwt_task WHERE dwt_id = $1", [Ecto.UUID.dump!(child.id)])
    assert [[false]] = q("SELECT dwt_archived_at IS NOT NULL FROM dwt_task WHERE dwt_id = $1", [Ecto.UUID.dump!(written.id)])
  end

  test "a tag goes on a record of the same organisation under the key it had before the move, and on no other", %{org: org} do
    old = create!(Driftwood.Work.Task, org, %{title: "Order tiles"})
    move()
    tag = create!(Tags.Tag, org, %{name: "urgent"})
    foreign = create!(Work.Task, Ash.UUID.generate(), %{title: "Not theirs"})
    key = Samen.ObjectKey.key_for(Work.Task)
    assert key == "work.task"

    attach = fn key, id ->
      Tags.Tagging |> Ash.Changeset.for_create(:create, %{org_id: org, tag_id: tag.id, subject_key: key, subject_id: id}, actor: actor(org)) |> Ash.create()
    end

    assert {:ok, _} = attach.(key, old.id)
    assert {:error, error} = attach.(key, foreign.id)
    assert Exception.message(error) =~ "no such subject in this organisation"
    assert {:error, error} = attach.("work.nothing", old.id)
    assert Exception.message(error) =~ "unknown subject type"
  end

  test "rolling back keeps every table, row and index, and the app's own modules read them", %{org: org} do
    row = q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
    move()
    task = create!(Work.Task, org, %{title: "Order tiles"})
    rows = rows()
    built = indexes(Scratch.everything())
    back()

    assert rows() == rows
    assert indexes(Scratch.everything()) == built
    assert q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s") == row
    assert [["Driftwood.Work.Task"]] = q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'dwt_task'")
    assert Ash.get!(Driftwood.Work.Task, task.id, actor: actor(org)).title == "Order tiles"
  end

  test "an app that lists the suite and still mounts the scope itself does not start, and hears which module is left over" do
    move()
    assert {:ok, _} = Status.check(repo(), component: Moved)
    before = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    Application.put_env(:samen_core, :host_domains, before ++ [Driftwood.Work])

    assert {:error, {:names, %{problems: [project, task]}}} = Status.check(repo(), component: Moved)
    assert project =~ "Driftwood.Work.Project"
    assert task =~ "Driftwood.Work.Task" and task =~ "Take the scope's `use` out"

    # CONTROL: a domain of the app that holds other resources may stay
    Application.put_env(:samen_core, :host_domains, before ++ [SamenCore.Support.WorkFixture])
    assert {:ok, _} = Status.check(repo(), component: Moved)
  end

  test "a resource of a suite is the one the app's own mount defined: the same fields, actions and rules" do
    described = fn module ->
      text = fn term -> term |> inspect(limit: :infinity, printable_limit: :infinity) |> String.replace(["SamenCore.Support.MovedSuites.", "Driftwood."], "") end
      attributes = for attribute <- Ash.Resource.Info.attributes(module), do: {attribute.name, attribute.type, attribute.source, attribute.allow_nil?, attribute.public?}
      actions = for action <- Ash.Resource.Info.actions(module), do: {action.name, action.type, action.primary?, Map.get(action, :accept)}
      rules = for policy <- Ash.Policy.Info.policies(module), do: {text.(policy.condition), for(check <- policy.policies, do: {check.type, text.(check.check)})}
      %{attributes: attributes, actions: actions, rules: rules, relationships: for(r <- Ash.Resource.Info.relationships(module), do: {r.name, r.type, text.(r.destination)})}
    end

    for module <- resources() do
      [_, former] = Names.names_of(module)
      assert described.(module) == described.(Module.concat([former]))
      assert %{attributes: [_ | _], actions: [_ | _], rules: [_ | _]} = described.(module)
    end
  end

  test "the lookup indexes over what a task says about a person or a company are the ones the pages use" do
    move()
    [[person]] = q("SELECT indexdef FROM pg_indexes WHERE indexname = 'dwt_task_dwt_custom_crm_refs_person_id_idx'")
    assert person =~ "'person_id'" and person =~ "WHERE" and person =~ "IS NOT NULL"
    assert SuiteMove.tables(Work) == ["dwp_project", "dwt_task"]
  end
end
