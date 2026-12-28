defmodule Samen.Schema.SuitesV08Test do
  @moduledoc """
  Step V08 of the `samen` schema (ADR-058), against a scratch database: the tables of Automation, Chat and Cms.

    * an app that lists none of them does not need the step, and nothing of it reaches its database or its reports;
    * a new app gets the tables of the suites it lists, and no others, as the committed snapshot describes them;
    * a suite listed later is moved by another delegate of the same version;
    * the database itself refuses a change of a run's history;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.WorkflowSuitesMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{EarlierEngines, Introspect, Snapshot, Status, SuiteMove, V01, V08, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias Samen.Scopes.{Approvals, Automation, Chat, Cms}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V08)) + 1
  @before 20_300_821_000_000
  @step 20_300_822_000_000
  @step_again 20_300_823_000_000

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V08))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  alias __MODULE__.{Step, StepAgain, StepSame}

  defmodule StepSame do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V08)) + 1
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V08)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v08")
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
  defp all, do: Keyword.values(V08.suites())

  defp functions, do: q("SELECT proname::text FROM pg_proc WHERE proname LIKE '%refuse_update'")
  defp page!(title), do: q("INSERT INTO cpg_page (cpg_title, cpg_org_id, cpg_inserted_at, cpg_updated_at) VALUES ($1, gen_random_uuid(), now(), now())", [title])

  defp by_role(shape, suite) do
    prefixes = Names.prefixes(suite)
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

      for {group, suite} <- V08.suites() do
        MovedSuites.run!([suite])
        assert SuiteSteps.current_version() == @version
        assert SuiteSteps.tables() == V01.tables() ++ SuiteMove.tables(suite)
        assert {:error, {:behind, %{need: @version}} = reason} = Status.check(repo(), component: SuiteSteps)
        assert Status.describe(reason) =~ "step D92"
        assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo(), component: SuiteSteps) end
        assert %{action: :create} = Enum.find(report().groups, &(&1.group == group))
      end
    end
  end

  describe "a new app" do
    test "a fresh database equals the committed snapshot (priv/samen/schema/v08.json)" do
      MovedSuites.run!(all())
      to_step()
      shape = &Introspect.snapshot(repo(), SuiteMove.tables(&1), app_role: Scratch.role())
      built = Map.new(V08.suites(), fn {group, suite} -> {Atom.to_string(group), suite |> shape.() |> by_role(suite)} end)

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v08.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(8)

      # the shape carries the guarantees, not only the columns
      assert built["automation"]["{run}_run"]["indexes"]["{run}_run_dispatch_key_idx"] =~ "CREATE UNIQUE INDEX"
      assert built["automation"]["{escalation}_escalation"]["indexes"]["{escalation}_escalation_active_dedupe_idx"] =~ "CREATE UNIQUE INDEX"
      assert built["automation"]["{transition}_transition"]["triggers"]["{transition}_transition_append_only"]["definition"] =~ "BEFORE UPDATE"
      assert built["chat"]["{chat_message}_message"]["constraints"]["{chat_message}_message_{chat_message}_thread_id_fkey"]["definition"] =~ "REFERENCES {chat_thread}_thread"
      assert Map.has_key?(built["cms"]["{page}_page_versions"]["columns"], "{page_version}_changes")
      # rendered with the framework's names it is the database again
      for {group, suite} <- V08.suites(), do: assert(SuiteMove.render(V08.shape(group), Names.prefixes(suite)) == shape.(suite))
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      MovedSuites.run!(all())
      to_step()
      removed = EarlierEngines.columns(Names.prefixes(Automation))
      assert length(removed) == 3

      for suite <- all(), module <- Ash.Domain.Info.resources(suite) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        fields = module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name)
        columns = Map.keys(table["columns"])
        # step 14 adds the time zone of a schedule
        assert fields -- columns == if(module == Samen.Scopes.Automation.Workflow, do: ["awf_schedule_time_zone"], else: [])
        # what is there besides is what V11 removes
        assert Enum.all?(columns -- fields, &({Samen.Catalog.table_name(module), &1} in removed)), inspect(columns -- fields)

        if Samen.Indexing.classify(module) == :org_scoped do
          assert {:ok, spec} = Samen.Indexing.spec(module)
          assert Map.has_key?(table["indexes"], spec.name), spec.name
        end
      end

      for {group, suite} <- V08.suites(), index <- V08.indexes(group) do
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

    test "an app whose tables lack every index that is no rule about the rows gets them all from the step, and keeps its rows" do
      MovedSuites.run!(all())
      to_step()
      page!("Welcome")

      tables = Enum.flat_map(all(), &SuiteMove.tables/1)
      lookups = fn -> for [name] <- q("SELECT indexname FROM pg_indexes WHERE tablename = ANY($1) AND indexdef LIKE 'CREATE INDEX%' ORDER BY 1", [tables]), do: name end
      built = lookups.()
      assert length(built) > length(all())
      for name <- built, do: q("DROP INDEX #{name}")
      assert lookups.() == []
      q("UPDATE samen_schema_version SET sch_groups = '{}', sch_names = '{}'")

      migrate([{@step_again, StepAgain}])
      assert lookups.() == built
      assert Version.groups(repo(), "samen") |> Map.values() |> Enum.uniq() == ["adopted"]
      assert [[1]] = q("SELECT count(*) FROM cpg_page")
    end

    test "gets the tables of the suites it lists and of no other, catalogued under the framework's modules" do
      MovedSuites.run!([Automation, Cms])
      to_step()

      made = MapSet.new(Introspect.table_names(repo()))
      for suite <- all(), table <- SuiteMove.tables(suite), do: assert(MapSet.member?(made, table) == suite in [Automation, Cms], table)

      for suite <- [Automation, Cms], module <- Ash.Domain.Info.resources(suite) do
        assert q("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [Samen.Catalog.table_name(module)]) == [[inspect(module)]]
      end

      assert %{"automation" => "created", "cms" => "created"} = groups = Version.groups(repo(), "samen")
      refute Map.has_key?(groups, "chat")
      assert %{"adopted_from" => nil, "prefixes" => %{"page" => "cpg", "page_version" => "qao"} = own} = Version.names(repo(), "samen")["Samen.Scopes.Cms"]
      # the history of a page, a post and a block has names of its own
      assert map_size(own) == 9
      assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: SuiteSteps)
    end

    test "a suite listed later is moved by another delegate of the version, and the one already there is left alone" do
      MovedSuites.run!([Cms])
      to_step()
      page!("Welcome")

      MovedSuites.run!([Cms, Automation, Chat])
      assert {:error, {:names, %{problems: problems}}} = Status.check(repo(), component: SuiteSteps)
      assert Enum.any?(problems, &(&1 =~ "Samen.Scopes.Automation: the database has no record of its names"))
      assert Enum.any?(problems, &(&1 =~ "Samen.Scopes.Chat: the database has no record of its names"))

      migrate([{@step_again, StepAgain}])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
      assert [["Welcome"]] = q("SELECT cpg_title FROM cpg_page")
    end

    test "going back from a suite added at the same version leaves its tables and rows, and listing it again finds them" do
      MovedSuites.run!([Automation])
      to_step()
      MovedSuites.run!([Automation, Cms])
      migrate([{@step_again, StepSame}])
      page!("Welcome")

      schema = Scratch.everything()
      Ecto.Migrator.run(repo(), [{@step_again, StepSame}], :down, step: 1, log: false, migration_lock: false)
      assert Scratch.everything() == schema
      assert [["Welcome"]] = q("SELECT cpg_title FROM cpg_page")
      MovedSuites.run!([Automation])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
      assert [["Samen.Scopes.Cms.Page"]] = q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'cpg_page'")

      MovedSuites.run!([Automation, Cms])
      migrate([{@step_again, StepSame}])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
      assert [["Welcome"]] = q("SELECT cpg_title FROM cpg_page")
    end

    test "the database keeps the history of a run as it was written: a move is added, never changed" do
      MovedSuites.run!([Automation])
      to_step()

      insert = "INSERT INTO atr_transition (atr_run_id, atr_seq, atr_from_state, atr_to_state, atr_outcome, atr_cause, atr_org_id, atr_inserted_at, atr_updated_at) VALUES ($1, 1, 'queued', 'running', 'started', 'job', gen_random_uuid(), now(), now())"
      [[run]] = q("SELECT gen_random_uuid()")
      q(insert, [run])
      assert {:error, %Postgrex.Error{postgres: %{message: message}}} = repo().query("UPDATE atr_transition SET atr_outcome = 'failed'")
      assert message =~ "append-only"
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} = repo().query(insert, [run])
      assert [["started"]] = q("SELECT atr_outcome FROM atr_transition")
      # CONTROL: a table of the same suite whose rows change
      q("INSERT INTO awf_workflow (awf_name, awf_org_id, awf_inserted_at, awf_updated_at) VALUES ('One', gen_random_uuid(), now(), now())")
      assert {:ok, %{num_rows: 1}} = repo().query("UPDATE awf_workflow SET awf_name = 'Two'")
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      to_before()
      row = version_row()
      schema = Scratch.everything()
      MovedSuites.run!(all())
      migrate([{@step, Step}])

      page!("Welcome")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back() end
      assert error.message =~ "cpg_page"
      assert [["Welcome"]] = q("SELECT cpg_title FROM cpg_page")

      # the messages refer to their thread: every table goes all the same, and the function of the history's trigger with them
      q("DELETE FROM cpg_page")
      assert [["atr_transition_refuse_update"]] = functions()
      back()
      assert functions() == []
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end
    sql = Enum.flat_map(V08.suites(), fn {group, _} -> V08.create_sql(group) end)

    texts = [File.read!(Snapshot.path(8)) | sql] ++ for({group, _} <- V08.suites(), index <- V08.indexes(group), do: inspect(Map.values(index)))
    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    assert "cmg" in named.(V08.create_sql(:chat) |> Enum.join() |> SuiteMove.render(Chat.__samen_suite__().prefixes))
  end
end
