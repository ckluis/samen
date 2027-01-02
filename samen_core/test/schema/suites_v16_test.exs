defmodule Samen.Schema.SuitesV16Test do
  @moduledoc """
  Step V16 of the `samen` schema, against a scratch database: the index of the ticket list in its order, newest first.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Snapshot, Status, V16}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Support}
  alias SamenCore.Support.MovedSuites

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V16)) + 1
  @before 20_300_881_000_000
  @step 20_300_882_000_000
  @step_again 20_300_883_000_000
  @name "stk_ticket_org_inserted_at_id_idx"

  alias __MODULE__.{Before, Step, StepAgain, UpToTheStep}

  # The schema up to this step: which version an app needs is asked of it, whatever a later step adds.
  defmodule UpToTheStep do
    use Samen.Schema.Component, id: "samen", steps: Enum.take_while(Samen.Schema.steps(), &(&1 != V16)) ++ [V16]
  end

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V16))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V16)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v16")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql), do: repo().query!(sql, []).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_before, do: migrate([{@before, Before}])
  defp to_step, do: migrate([{@before, Before}, {@step, Step}])
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: UpToTheStep)
  defp support_listed, do: MovedSuites.run!([Support | Map.get(Support.__samen_suite__(), :linked, [])])
  defp indexes, do: q("SELECT tablename::text, indexname::text, replace(indexdef, ' ON public.', ' ON ') FROM pg_indexes WHERE schemaname = 'public' ORDER BY 1, 2")

  test "the step builds the committed index (priv/samen/schema/v16.json), keeps the one of the order by subject and changes nothing else" do
    support_listed()
    to_before()
    before = indexes()

    assert %{action: :converge, details: details} = Enum.find(report().groups, &(&1.group == :support))
    assert Enum.join(details) =~ "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@name} ON stk_ticket"

    migrate([{@step, Step}])
    assert [["stk_ticket", @name, definition]] = indexes() -- before
    assert before -- indexes() == []
    assert Enum.any?(indexes(), &match?([_, "stk_ticket_org_subject_id_idx", _], &1))
    assert V16.shape(:support) == %{"{ticket}_ticket" => %{"{ticket}_ticket_org_inserted_at_id_idx" => String.replace(definition, "stk_", "{ticket}_")}}
    assert report().groups == []
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
  end

  test "an app that does not list the suite does not need the step" do
    MovedSuites.run!([Approvals])
    assert UpToTheStep.current_version() < @version
    to_before()
    before = indexes()
    migrate([{@step, Step}])
    assert indexes() == before
    support_listed()
    assert UpToTheStep.current_version() == @version
  end

  test "an index built before the step is taken as it is" do
    support_listed()
    to_before()
    q("CREATE INDEX CONCURRENTLY #{@name} ON stk_ticket (stk_org_id, stk_inserted_at, stk_id)")
    built = q("SELECT '#{@name}'::regclass::oid::bigint")
    assert report().groups == []
    migrate([{@step, Step}])
    assert q("SELECT '#{@name}'::regclass::oid::bigint") == built
  end

  describe "the step refuses, and changes nothing" do
    setup do
      support_listed()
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
      ticket = "INSERT INTO stk_ticket (stk_subject, stk_org_id, stk_inserted_at, stk_updated_at) VALUES ('t', gen_random_uuid(), now(), now())"
      for _ <- 1..2, do: q(ticket)
      # CONTROL: as many rows as the limit are not too many
      refute report().refuses?

      q(ticket)
      statement = "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@name} ON stk_ticket (stk_org_id, stk_inserted_at, stk_id)"
      refused(["stk_ticket has more than 2 rows", statement <> ";"])
      # the statement it prints is all that is needed
      q(statement)
      migrate([{@step, Step}])
      assert report().groups == []
    end

    test "another index under the name" do
      q("CREATE INDEX #{@name} ON stk_ticket (stk_org_id)")
      refused([@name, "(stk_org_id, stk_inserted_at, stk_id)"])
    end

    test "an index whose build did not finish" do
      q("CREATE INDEX #{@name} ON stk_ticket (stk_org_id, stk_inserted_at, stk_id)")
      q("UPDATE pg_index SET indisvalid = false WHERE indexrelid = '#{@name}'::regclass")
      refused(["#{@name} is INVALID"])
    end
  end

  test "the way back removes the index of the step and no other" do
    support_listed()
    to_before()
    before = indexes()
    migrate([{@step, Step}])
    refute indexes() == before
    Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
    assert indexes() == before
  end

  test "the steps before take a table that has the index already, and refuse another index under its name" do
    support_listed()
    to_step()
    before = indexes()
    # what an app has that made its tables with this index itself: no record of the schema
    q("DELETE FROM samen_schema_version")

    # CONTROL: another definition is refused by the step that made the table
    q("DROP INDEX #{@name}")
    q("CREATE INDEX #{@name} ON stk_ticket (stk_org_id DESC)")
    assert_raise AdoptionError, ~r/#{@name}/, fn -> migrate([{@step_again + 1, Before}]) end

    q("DROP INDEX #{@name}")
    q("CREATE INDEX #{@name} ON stk_ticket (stk_org_id, stk_inserted_at, stk_id)")
    migrate([{@step_again, StepAgain}])
    assert indexes() == before
    assert report().groups == []
  end

  test "the step holds no table name of any app" do
    for text <- [File.read!(Snapshot.path(16)), inspect(V16.indexes(:support))], do: refute(text =~ ~r/(?<![a-z{])stk_/)
  end
end
