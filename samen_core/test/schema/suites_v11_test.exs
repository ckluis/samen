defmodule Samen.Schema.SuitesV11Test do
  @moduledoc """
  Step V11 of the `samen` schema, against a scratch database: the indexes an app with much data needs.

    * an app that lists none of the suites it adds to does not need the step;
    * a new app and an app that ran the steps before it get the same indexes, as the committed file says, and nothing else changes;
    * a suite listed later gets its indexes from another delegate of the same version;
    * an index that was built before, without a wait for writes, is taken as it is;
    * the step refuses a large table, an index that did not finish and another index under the name, and changes nothing;
    * the way back removes these indexes and no other.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Introspect, Snapshot, Status, SuiteMove, V11}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Crm, Support}
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11)) + 1
  @before 20_300_871_000_000
  @step 20_300_872_000_000
  @step_again 20_300_873_000_000

  alias __MODULE__.{Before, Step, StepAgain}

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v11")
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
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role())
  defp all, do: Keyword.values(V11.adds_to())

  # what the suites' rows refer to is listed with them
  defp everything_listed, do: MovedSuites.run!(Enum.uniq(all() ++ Enum.flat_map(all(), &Map.get(&1.__samen_suite__(), :linked, []))))

  defp indexes, do: q("SELECT tablename::text, indexname::text, replace(indexdef, ' ON public.', ' ON ') FROM pg_indexes WHERE schemaname = 'public' ORDER BY 1, 2")
  defp added(before), do: indexes() -- before

  defp committed do
    for {group, suite} <- V11.adds_to(), {table, defs} <- SuiteMove.render(V11.shape(group), Names.prefixes(suite)), {name, definition} <- defs, do: [table, name, definition]
  end

  defp without_indexes(shape), do: Map.new(shape, fn {table, parts} -> {table, Map.delete(parts, "indexes")} end)
  defp tables, do: Introspect.snapshot(repo(), Enum.flat_map(all(), &SuiteMove.tables/1), app_role: Scratch.role())

  test "an app that lists none of the suites it adds to does not need the step; one that lists any of them does" do
    MovedSuites.run!([Approvals])
    assert Samen.Schema.current_version() < @version
    to_before()
    before = indexes()
    migrate([{@step, Step}])
    assert added(before) == []

    for {_group, suite} <- V11.adds_to() do
      MovedSuites.run!([suite])
      assert Samen.Schema.current_version() == @version
    end
  end

  test "the step adds the committed indexes (priv/samen/schema/v11.json) and changes nothing else" do
    everything_listed()
    to_before()
    {before, shape} = {indexes(), without_indexes(tables())}

    # what the step is about to do is in the report, with a statement for writes that must not wait
    assert %{action: :converge, details: details} = Enum.find(report().groups, &(&1.group == :support))
    assert Enum.join(details) =~ "CREATE INDEX CONCURRENTLY IF NOT EXISTS smg_message_conversation_inserted_at_id_idx ON smg_message"
    refute report().refuses?

    migrate([{@step, Step}])

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      File.write!(Path.expand("../../priv/samen/schema/v11.json", __DIR__), Snapshot.encode(by_role(added(before))))
    end

    assert Enum.sort(added(before)) == Enum.sort(committed())
    assert length(committed()) == V11.adds_to() |> Enum.map(fn {group, _} -> length(V11.indexes(group)) end) |> Enum.sum()
    assert without_indexes(tables()) == shape
    assert report().groups == []
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo())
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
    [index, _] = for index <- V11.indexes(:support), do: SuiteMove.render_index(index, Names.prefixes(Support))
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

  test "the step holds no table name of any app" do
    texts = [File.read!(Snapshot.path(11)) | for({group, _} <- V11.adds_to(), index <- V11.indexes(group), do: inspect(index))]
    abbrevs = all() |> Enum.flat_map(&Map.values(Names.prefixes(&1))) |> Enum.join("|")
    for text <- texts, do: refute(text =~ ~r/(?<![a-z])(#{abbrevs})_/, "a table is named by its abbrev")
  end

  defp by_role(rows) do
    for {group, suite} <- V11.adds_to(), into: %{} do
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
