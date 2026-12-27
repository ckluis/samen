defmodule Samen.Schema.SuitesV06Test do
  @moduledoc """
  Step V06 of the `samen` schema (ADR-058), against a scratch database: the tables of Work, Calendar, Docs, Tags, Locations, Analytics
  and Views.

    * an app that lists none of them does not need the step, and nothing of it reaches its database or its reports;
    * a new app gets the tables of the suites it lists, and no others, as the committed snapshot describes them;
    * a suite listed later is moved by another delegate of the same version;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.RecordSuitesMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V01, V06, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Analytics, Approvals, Tags, Views, Work}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V06)) + 1
  @before 20_300_801_000_000
  @step 20_300_802_000_000
  @step_again 20_300_803_000_000

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V06))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V06)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v06")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_before, do: migrate([{@before, Before}])
  defp to_step, do: migrate([{@before, Before}, {@step, Step}])
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)
  defp all, do: Keyword.values(V06.suites())

  defp by_role(shape, suite) do
    prefixes = suite.__samen_suite__().prefixes
    any = prefixes |> Map.values() |> Enum.join("|")
    roles = Map.new(prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
    json = shape |> Jason.encode!() |> then(&Regex.replace(~r/(?<![a-z])(pii_)?(#{any})(?=_)/, &1, fn _, pii, prefix -> pii <> roles[prefix] end))
    Jason.decode!(json)
  end

  describe "an app that lists none of the suites" do
    test "does not need the step: what a delegate of its version does is the stamp" do
      MovedSuites.run!([Approvals])
      needed = SuiteSteps.current_version()
      assert needed < @version
      to_before()

      schema = Scratch.everything()
      [[row]] = version_row()
      migrate([{@step, Step}])
      assert Scratch.everything() == schema
      assert version_row() == [[%{row | "sch_version" => @version}]]
      assert {:ok, %{have: @version, need: ^needed}} = Status.check(repo(), component: SuiteSteps)
    end

    test "POSITIVE CONTROL: once it lists one of them, whichever it is, it needs the version and does not start without it" do
      to_before()

      for {group, suite} <- V06.suites() do
        MovedSuites.run!([suite])
        assert SuiteSteps.current_version() == @version
        assert SuiteSteps.tables() == V01.tables() ++ SuiteMove.tables(suite)
        assert {:error, {:behind, %{need: @version}} = reason} = Status.check(repo(), component: SuiteSteps)
        assert Status.describe(reason) =~ "step D90"
        assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo(), component: SuiteSteps) end
        assert [%{group: ^group, action: :create}] = report().groups
      end
    end
  end

  describe "a new app" do
    test "a fresh database equals the committed snapshot (priv/samen/schema/v06.json)" do
      MovedSuites.run!(all())
      to_step()
      shape = &Introspect.snapshot(repo(), SuiteMove.tables(&1), app_role: Scratch.role())
      built = Map.new(V06.suites(), fn {group, suite} -> {Atom.to_string(group), suite |> shape.() |> by_role(suite)} end)

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v06.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(6)

      # the shape carries the guarantees, not only the columns
      assert built["tags"]["{tag}_tag"]["indexes"]["{tag}_tag_org_name_live_index"] =~ "CREATE UNIQUE INDEX"
      assert built["tags"]["{tagging}_tagging"]["indexes"]["{tagging}_tagging_tag_subject_index"] =~ "CREATE UNIQUE INDEX"
      assert built["views"]["{saved_view}_saved_view"]["indexes"]["{saved_view}_saved_view_owner_surface_name_index"] =~ "CREATE UNIQUE INDEX"
      assert built["work"]["{task}_task"]["constraints"]["{task}_task_{task}_project_id_fkey"]["definition"] =~ "REFERENCES {project}_project"
      # rendered with the framework's names it is the database again
      for {group, suite} <- V06.suites(), do: assert(SuiteMove.render(V06.shape(group), suite.__samen_suite__().prefixes) == shape.(suite))
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      MovedSuites.run!(all())
      to_step()

      for suite <- all(), module <- Ash.Domain.Info.resources(suite) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        assert table["columns"] |> Map.keys() |> Enum.sort() == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()

        if Samen.Indexing.classify(module) == :org_scoped do
          assert {:ok, spec} = Samen.Indexing.spec(module)
          assert Map.has_key?(table["indexes"], spec.name), spec.name
        end
      end

      for {group, suite} <- V06.suites(), index <- V06.indexes(group) do
        assert index.name |> SuiteMove.render(suite.__samen_suite__().prefixes) |> byte_size() <= 63
      end
    end

    test "an app whose tables lack the lookup index of a page gets it from the step, for every table that is read by page" do
      MovedSuites.run!(all())
      to_step()

      names = for suite <- all(), module <- Ash.Domain.Info.resources(suite), {:ok, %{name: name}} <- [Samen.Indexing.spec(module)], do: name
      assert length(names) >= length(all())
      for name <- names, do: q("DROP INDEX #{name}")
      # what such an app has: the tables, and no record of the suites
      q("UPDATE samen_schema_version SET sch_groups = '{}', sch_names = '{}'")

      migrate([{@step_again, StepAgain}])
      built = Enum.flat_map(all(), &Map.values(Introspect.snapshot(repo(), SuiteMove.tables(&1), app_role: Scratch.role()))) |> Enum.flat_map(&Map.keys(&1["indexes"]))
      assert names -- built == []
      assert Version.groups(repo(), "samen") |> Map.values() |> Enum.uniq() == ["adopted"]
    end

    test "gets the tables of the suites it lists and of no other, catalogued under the framework's modules" do
      MovedSuites.run!([Work, Views])
      to_step()

      made = MapSet.new(Introspect.table_names(repo()))
      for suite <- all(), table <- SuiteMove.tables(suite), do: assert(MapSet.member?(made, table) == suite in [Work, Views], table)

      for suite <- [Work, Views], module <- Ash.Domain.Info.resources(suite) do
        assert q("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [Samen.Catalog.table_name(module)]) == [[inspect(module)]]
      end

      assert %{"work" => "created", "views" => "created"} = groups = Version.groups(repo(), "samen")
      refute Map.has_key?(groups, "tags")
      assert %{"adopted_from" => nil, "prefixes" => %{"project" => "wpj", "task" => "wtk"}} = Version.names(repo(), "samen")["Samen.Scopes.Work"]
      assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: SuiteSteps)
    end

    test "a suite listed later is moved by another delegate of the version, and the one already there is left alone" do
      MovedSuites.run!([Work])
      to_step()
      q("INSERT INTO wpj_project (wpj_name, wpj_org_id, wpj_inserted_at, wpj_updated_at) VALUES ('Roof', gen_random_uuid(), now(), now())")

      MovedSuites.run!([Work, Tags])
      assert {:error, {:names, %{problems: [problem]}}} = Status.check(repo(), component: SuiteSteps)
      assert problem =~ "Samen.Scopes.Tags: the database has no record of its names"
      assert [%{group: :tags, action: :create}] = report().groups

      migrate([{@step_again, StepAgain}])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
      assert [["Roof"]] = q("SELECT wpj_name FROM wpj_project")
    end

    test "the database keeps one live tag of a name in an organisation, and one attachment of a tag to a record" do
      MovedSuites.run!([Tags])
      to_step()
      [[org]] = q("SELECT gen_random_uuid()")
      tag = fn name -> repo().query("INSERT INTO qad_tag (qad_name, qad_org_id, qad_inserted_at, qad_updated_at) VALUES ($1, $2, now(), now()) RETURNING qad_id", [name, org]) end

      assert {:ok, %{rows: [[id]]}} = tag.("urgent")
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} = tag.("urgent")
      # CONTROLS: another name, and the same name once the first is archived
      assert {:ok, _} = tag.("late")
      q("UPDATE qad_tag SET qad_archived_at = now() WHERE qad_id = $1", [id])
      assert {:ok, _} = tag.("urgent")

      attach = fn subject ->
        repo().query("INSERT INTO qae_tagging (qae_subject_key, qae_subject_id, qae_tag_id, qae_org_id, qae_inserted_at, qae_updated_at) VALUES ('work.task', $1, $2, $3, now(), now())", [subject, id, org])
      end

      assert {:ok, _} = attach.(org)
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} = attach.(org)
      assert {:ok, _} = attach.(id)
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      MovedSuites.run!([Work, Analytics])
      to_before()
      row = version_row()
      schema = Scratch.everything()
      migrate([{@step, Step}])

      q("INSERT INTO wpj_project (wpj_name, wpj_org_id, wpj_inserted_at, wpj_updated_at) VALUES ('Roof', gen_random_uuid(), now(), now())")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back() end
      assert error.message =~ "wpj_project"
      assert [["Roof"]] = q("SELECT wpj_name FROM wpj_project")

      q("DELETE FROM wpj_project")
      back()
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end
    sql = Enum.flat_map(V06.suites(), fn {group, _} -> V06.create_sql(group) end)

    texts = [File.read!(Snapshot.path(6)) | sql] ++ for({group, _} <- V06.suites(), index <- V06.indexes(group), do: inspect(Map.values(index)))
    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    assert "wtk" in named.(V06.create_sql(:work) |> Enum.join() |> SuiteMove.render(Work.__samen_suite__().prefixes))
  end
end
