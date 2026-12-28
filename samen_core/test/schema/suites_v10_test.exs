defmodule Samen.Schema.SuitesV10Test do
  @moduledoc """
  Step V10 of the `samen` schema, against a scratch database: the indexes an app with much data needs, and `BIGINT` for the numbers it outgrows.

    * an app that lists none of the suites it adds to does not need the step;
    * a new app and an app that ran the steps before it get the same indexes, as the committed file says, and nothing else changes;
    * a suite listed later gets its indexes from another delegate of the same version;
    * an index that was built before, without a wait for writes, is taken as it is;
    * the step refuses a large table, an index that did not finish and another index under the name, and changes nothing;
    * the columns that grow with an installation are `BIGINT` after it, in a new app and in one with rows, and hold what they held;
    * it refuses to widen a column of a large table, or under a view, with what to do first;
    * the way back removes these indexes and no other, and leaves the columns wide; the steps before then take the tables as they are.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Introspect, Snapshot, Status, SuiteMove, V10, Widen}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Crm, Support}
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V10)) + 1
  @before 20_300_871_000_000
  @step 20_300_872_000_000
  @step_again 20_300_873_000_000

  alias __MODULE__.{Before, Step, StepAgain, UpToTheStep}

  # The schema up to this step: which version an app needs is asked of it, whatever a later step adds.
  defmodule UpToTheStep do
    use Samen.Schema.Component, id: "samen", steps: Enum.take_while(Samen.Schema.steps(), &(&1 != V10)) ++ [V10]
  end

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V10))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V10)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v10")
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
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: UpToTheStep)
  defp all, do: Keyword.values(V10.adds_to())

  # what the suites' rows refer to is listed with them
  defp everything_listed, do: MovedSuites.run!(Enum.uniq(all() ++ Enum.flat_map(all(), &Map.get(&1.__samen_suite__(), :linked, []))))

  defp indexes, do: q("SELECT tablename::text, indexname::text, replace(indexdef, ' ON public.', ' ON ') FROM pg_indexes WHERE schemaname = 'public' ORDER BY 1, 2")
  defp added(before), do: indexes() -- before

  defp committed do
    for {group, suite} <- V10.adds_to(), {table, defs} <- SuiteMove.render(V10.shape(group), Names.prefixes(suite)), {name, definition} <- defs, do: [table, name, definition]
  end

  defp without_indexes(shape), do: Map.new(shape, fn {table, parts} -> {table, Map.delete(parts, "indexes")} end)
  defp wide, do: for({group, _suite} <- V10.adds_to(), {table, columns} <- V10.wide(group), do: {table, columns})
  # `shape` with the columns of the step as it leaves them
  defp widened(shape), do: for({table, columns} <- wide(), column <- columns, reduce: shape, do: (shape -> update_in(shape, [table, "columns", column, "type"], fn "integer" -> "bigint" end)))
  defp type(table, column), do: q("SELECT format_type(atttypid, NULL) FROM pg_attribute WHERE attrelid = $1::text::regclass AND attname = $2", [table, column]) |> hd() |> hd()
  defp tables, do: Introspect.snapshot(repo(), Enum.flat_map(all(), &SuiteMove.tables/1), app_role: Scratch.role())

  test "an app that lists none of the suites it adds to does not need the step; one that lists any of them does" do
    MovedSuites.run!([Approvals])
    assert UpToTheStep.current_version() < @version
    to_before()
    before = indexes()
    assert type("mrr_revenue_rollup", "mrr_delta_cents") == "integer"
    migrate([{@step, Step}])
    assert added(before) == []
    # the kernel's own table is in every app
    assert type("mrr_revenue_rollup", "mrr_delta_cents") == "bigint"

    for {_group, suite} <- V10.adds_to() do
      MovedSuites.run!([suite])
      assert UpToTheStep.current_version() == @version
    end
  end

  test "the step adds the committed indexes (priv/samen/schema/v10.json), widens its columns and changes nothing else" do
    everything_listed()
    to_before()
    {before, shape} = {indexes(), without_indexes(tables())}

    # what the step is about to do is in the report, with a statement for writes that must not wait
    assert %{action: :converge, details: details} = Enum.find(report().groups, &(&1.group == :billing))
    for {table, columns} <- V10.wide(:billing), do: assert(Enum.join(details) =~ "#{table}: #{Enum.join(columns, ", ")} may outgrow INTEGER")
    assert %{action: :converge, details: details} = Enum.find(report().groups, &(&1.group == :support))
    assert Enum.join(details) =~ "CREATE INDEX CONCURRENTLY IF NOT EXISTS smg_message_conversation_inserted_at_id_idx ON smg_message"
    refute report().refuses?

    migrate([{@step, Step}])

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      File.write!(Path.expand("../../priv/samen/schema/v10.json", __DIR__), Snapshot.encode(by_role(added(before))))
    end

    assert Enum.sort(added(before)) == Enum.sort(committed())
    assert length(committed()) == V10.adds_to() |> Enum.map(fn {group, _} -> length(V10.indexes(group)) end) |> Enum.sum()
    assert without_indexes(tables()) == widened(shape)
    # a new column in cents of any suite is BIGINT from the start, or named in this step or a later one
    assert Widen.money(repo()) == []
    assert report().groups == []
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
  end

  test "a suite listed later gets its indexes from another delegate of the same version" do
    MovedSuites.run!([Crm])
    to_step()
    MovedSuites.run!([Crm, Support])
    before = indexes()
    migrate([{@step_again, StepAgain}])

    names = for [_, name, _] <- added(before), do: name
    assert "scv_conversation_ticket_idx" in names and "smg_message_conversation_inserted_at_id_idx" in names
    assert report().groups == []
  end

  test "an index built before the step is taken as it is, and the others are built" do
    MovedSuites.run!([Support])
    to_before()
    [index, _] = for index <- V10.indexes(:support), do: SuiteMove.render_index(index, Names.prefixes(Support))
    q(SuiteMove.index_sql(index, "CONCURRENTLY IF NOT EXISTS "))
    [[built]] = q("SELECT '#{index.name}'::regclass::oid::bigint")

    assert %{details: [other]} = Enum.find(report().groups, &(&1.group == :support))
    refute other =~ index.name
    migrate([{@step, Step}])
    assert q("SELECT '#{index.name}'::regclass::oid::bigint") == [[built]]
    assert report().groups == []
  end

  describe "the step refuses, and changes nothing" do
    setup do
      MovedSuites.run!([Crm, Support])
      to_before()
      :ok
    end

    defp refused(texts) do
      before = Scratch.everything()
      error = assert_raise AdoptionError, fn -> migrate([{@step, Step}]) end
      for text <- texts, do: assert(error.message =~ text)
      assert Scratch.everything() == before
      assert report().refuses?
    end

    test "a table with more rows than the limit, with the statement to run first" do
      previous = Application.fetch_env(:samen_core, :schema_index_row_limit)
      Application.put_env(:samen_core, :schema_index_row_limit, 2)
      on_exit(fn -> with({:ok, limit} <- previous, do: Application.put_env(:samen_core, :schema_index_row_limit, limit), else: (_ -> Application.delete_env(:samen_core, :schema_index_row_limit))) end)
      for _ <- 1..3, do: q("INSERT INTO stk_ticket (stk_subject, stk_org_id, stk_inserted_at, stk_updated_at) VALUES ('t', gen_random_uuid(), now(), now())")
      # CONTROL: the step adds nothing to that table, so its rows do not matter
      assert %{action: :converge} = Enum.find(report().groups, &(&1.group == :support))

      q("INSERT INTO scv_conversation (scv_ticket_id, scv_org_id, scv_inserted_at, scv_updated_at) SELECT stk_id, stk_org_id, now(), now() FROM stk_ticket")
      refused(["scv_conversation has more than 2 rows", "CREATE INDEX CONCURRENTLY IF NOT EXISTS scv_conversation_ticket_idx ON scv_conversation (scv_ticket_id);"])

      # the statement it prints is all that is needed
      q("CREATE INDEX CONCURRENTLY IF NOT EXISTS scv_conversation_ticket_idx ON scv_conversation (scv_ticket_id)")
      migrate([{@step, Step}])
      assert report().groups == []
    end

    test "another index under the name" do
      q("CREATE INDEX scv_conversation_ticket_idx ON scv_conversation (scv_org_id)")
      refused(["scv_conversation_ticket_idx", "(scv_ticket_id)", "(scv_org_id)"])
    end

    test "an index whose build did not finish" do
      q("CREATE INDEX scv_conversation_ticket_idx ON scv_conversation (scv_ticket_id)")
      q("UPDATE pg_index SET indisvalid = false WHERE indexrelid = 'scv_conversation_ticket_idx'::regclass")
      refused(["scv_conversation_ticket_idx is INVALID"])
    end
  end

  test "the way back removes the indexes of the step and no other" do
    everything_listed()
    to_before()
    before = indexes()
    migrate([{@step, Step}])
    refute added(before) == []
    back()
    assert indexes() == before
  end

  describe "the columns it widens" do
    @large 3_000_000_000

    defp entitlement, do: hd(for {table, [column]} <- V10.wide(:billing), String.ends_with?(table, "_entitlement"), do: {table, column})

    # the rows of the kernel's table stand in for those of any: no other column of it asks for a parent
    defp revenue!(cents, count \\ 1) do
      q("INSERT INTO mrr_revenue_rollup (mrr_org_id, mrr_period_month, mrr_kind, mrr_delta_cents) SELECT gen_random_uuid(), '2026-12-01', 'new', $1 FROM generate_series(1, $2)", [cents, count])
    end

    defp revenue, do: q("SELECT mrr_delta_cents FROM mrr_revenue_rollup ORDER BY 1") |> List.flatten()

    test "keep their values, and take more than 21.4 million dollars" do
      MovedSuites.run!([Samen.Scopes.Billing])
      to_before()
      revenue!(-500)
      # CONTROL: an INTEGER does not take it
      assert {:error, _} = repo().query("UPDATE mrr_revenue_rollup SET mrr_delta_cents = #{@large}")
      migrate([{@step, Step}])
      revenue!(@large)
      assert revenue() == [-500, @large]
      assert Widen.narrow(repo(), wide()) == []
    end

    test "are refused on a table over the limit, with the statement to run first; then the step finds nothing left to do" do
      previous = Application.fetch_env(:samen_core, :schema_index_row_limit)
      Application.put_env(:samen_core, :schema_index_row_limit, 2)
      on_exit(fn -> with({:ok, limit} <- previous, do: Application.put_env(:samen_core, :schema_index_row_limit, limit), else: (_ -> Application.delete_env(:samen_core, :schema_index_row_limit))) end)
      MovedSuites.run!([Samen.Scopes.Billing])
      to_before()
      revenue!(1, 2)
      # CONTROL: as many rows as the limit are not too many
      refute report().refuses?
      revenue!(1)
      statement = "ALTER TABLE mrr_revenue_rollup ALTER COLUMN mrr_delta_cents TYPE BIGINT"
      refused(["mrr_revenue_rollup has more than 2 rows", statement <> ";"])
      q(statement)
      migrate([{@step, Step}])
      assert report().groups == []
    end

    test "are refused under a view that reads them, and not under one that reads another column" do
      MovedSuites.run!([Samen.Scopes.Billing])
      to_before()
      {table, column} = entitlement()
      q("CREATE VIEW all_rows AS SELECT #{String.slice(table, 0, 3)}_id FROM #{table}")
      refute report().refuses?
      q("CREATE VIEW book AS SELECT #{column} FROM #{table}")
      refused(["the view book reads #{column} of #{table}"])
    end

    test "stay wide on the way back, and the steps before take them as they are when they run again" do
      MovedSuites.run!([Approvals])
      to_step()
      {table, column} = {"mrr_revenue_rollup", "mrr_delta_cents"}
      back()
      assert type(table, column) == "bigint"
      q("DELETE FROM samen_schema_version")
      # CONTROL: any other type is a difference
      q("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE numeric")
      assert_raise AdoptionError, ~r/#{column}/, fn -> migrate([{@step_again, StepAgain}]) end
      q("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE bigint")
      migrate([{@step_again, StepAgain}])
      assert report().groups == []
    end
  end

  test "the steps before take a table that has the indexes already, and refuse another index under the name of one" do
    MovedSuites.run!([Support, Samen.Scopes.Automation])
    to_step()
    before = indexes()
    [index | _] = for index <- V10.indexes(:automation), do: SuiteMove.render_index(index, Names.prefixes(Samen.Scopes.Automation))
    # what an app has that made its tables with these indexes itself: no record of the schema
    q("DELETE FROM samen_schema_version")

    # CONTROL: another definition is refused by the step that made the table
    q("DROP INDEX #{index.name}")
    q("CREATE INDEX #{index.name} ON #{index.table} (#{hd(index.columns)} DESC)")
    assert_raise AdoptionError, ~r/#{index.name}/, fn -> migrate([{@step_again + 1, Before}]) end

    q("DROP INDEX #{index.name}")
    q(SuiteMove.index_sql(index, ""))
    migrate([{@step_again, StepAgain}])
    assert indexes() == before
    assert report().groups == []
  end

  test "the step holds no table name of any app" do
    texts = [File.read!(Snapshot.path(10)) | for({group, _} <- V10.adds_to(), index <- V10.indexes(group), do: inspect(index))]
    abbrevs = all() |> Enum.flat_map(&Map.values(Names.prefixes(&1))) |> Enum.join("|")
    for text <- texts, do: refute(text =~ ~r/(?<![a-z])(#{abbrevs})_/, "a table is named by its abbrev")
  end

  defp by_role(rows) do
    for {group, suite} <- V10.adds_to(), into: %{} do
      prefixes = Names.prefixes(suite)
      roles = Map.new(prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
      any = Enum.join(Map.keys(roles), "|")
      name = fn text -> Regex.replace(~r/(?<![a-z])(#{any})(?=_)/, text, fn _, prefix -> roles[prefix] end) end
      tables = SuiteMove.tables(suite)

      {Atom.to_string(group),
       rows |> Enum.filter(&(hd(&1) in tables)) |> Enum.group_by(&name.(hd(&1)), fn [_, index, definition] -> {name.(index), name.(definition)} end) |> Map.new(fn {table, defs} -> {table, Map.new(defs)} end)}
    end
  end
end
