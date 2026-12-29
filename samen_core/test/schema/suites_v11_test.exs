defmodule Samen.Schema.SuitesV11Test do
  @moduledoc """
  Step V11 of the `samen` schema (ADR-061, ADR-062), against a scratch database: what release 0.9.0 was the last to run is gone.

    * it removes the columns only that release reads, with their catalog rows, and nothing else;
    * it refuses, and changes nothing, while the database holds work only that release can finish, and says what to do with each kind;
    * a suite listed later gets the same tables from another delegate of the same version;
    * it has no way back;
    * an app with tables of its own calls `Samen.Automation.Migration.finish_steps/2` and `Samen.Sequences.Migration.finish_sequences/2`.
  """
  use ExUnit.Case, async: false

  alias Samen.Automation.Definition
  alias Samen.Schema.{EarlierEngines, Introspect, OpenWork, Status, V09, V10, V11}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Automation, Crm, Outreach}
  alias SamenCore.Support.{AutomationFixture, MovedSuites, OutreachFixture}

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11)) + 1
  @jobs 20_300_840_000_000
  @before 20_300_841_000_000
  @step 20_300_842_000_000
  @again 20_300_843_000_000

  # the columns, in the names the framework gives the tables
  @gone [
    {"awf_workflow", "awf_actions"},
    {"awf_workflow", "awf_steps_from_digest"},
    {"sar_run", "sar_parked_state"}
  ]

  alias __MODULE__.{Again, Before, Down, Jobs, OwnAutomation, OwnOutreach, Step, UpToTheStep}

  # The schema up to this step: which version an app needs is asked of it, whatever a later step adds.
  defmodule UpToTheStep do
    use Samen.Schema.Component, id: "samen", steps: Enum.take_while(Samen.Schema.steps(), &(&1 != V11)) ++ [V11]
  end

  defmodule Jobs do
    use Ecto.Migration
    def up, do: Oban.Migration.up()
    def down, do: Oban.Migration.down()
  end

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V10)) + 1
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, Again] do
    defmodule name do
      use Samen.Migration, phase: :contract
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  defmodule Down do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V11)) + 1
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule OwnAutomation do
    use Samen.Migration, phase: :contract
    def up, do: Samen.Automation.Migration.finish_steps(repo(), Samen.Scopes.Automation)
  end

  defmodule OwnOutreach do
    use Samen.Migration, phase: :contract
    def up, do: Samen.Sequences.Migration.finish_sequences(repo(), Samen.Scopes.Outreach)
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

  defp before!(suites) do
    MovedSuites.run!(suites)
    migrate([{@jobs, Jobs}, {@before, Before}])
  end

  defp columns, do: Map.new(@gone, fn {table, column} -> {column, Map.has_key?(Introspect.table(repo(), table)["columns"], column)} end)
  defp fields, do: q("SELECT fld_column_name::text FROM fld_field WHERE fld_column_name = ANY($1) ORDER BY 1", [Enum.map(@gone, &elem(&1, 1))]) |> List.flatten()
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: UpToTheStep)
  defp id!(sql, params), do: q(sql <> " RETURNING 1", params)

  # What an app of 0.9.0 holds. `steps` and `digest` are the converted form.
  defp workflow!(attrs) do
    id = Ash.UUID.generate()
    attrs = Map.merge(%{actions: [%{"kind" => "add_tag", "tag" => "late"}], conditions: [], resource_key: nil, steps: [%{"key" => "s1"}]}, attrs)
    digest = Map.get_lazy(attrs, :digest, fn -> digest(attrs) end)

    id!(
      "INSERT INTO awf_workflow (awf_id, awf_org_id, awf_name, awf_actions, awf_conditions, awf_resource_key, awf_steps, awf_steps_from_digest, awf_inserted_at, awf_updated_at) VALUES ($1, gen_random_uuid(), 'w', $2, $3, $4, $5, $6, now(), now())",
      [Ecto.UUID.dump!(id), attrs.actions, attrs.conditions, attrs.resource_key, attrs.steps, digest]
    )

    id
  end

  defp digest(%{actions: actions, conditions: conditions, resource_key: key}), do: Definition.digest(%{"actions" => actions, "conditions" => conditions, "resource_key" => key})

  defp run!(parked) do
    id = Ash.UUID.generate()

    id!(
      "INSERT INTO sar_run (sar_id, sar_org_id, sar_workflow_id, sar_dispatch_key, sar_state, sar_parked_state, sar_inserted_at, sar_updated_at) VALUES ($1::uuid, gen_random_uuid(), gen_random_uuid(), $1::uuid::text, 'waiting', $2, now(), now())",
      [Ecto.UUID.dump!(id), parked]
    )

    id
  end

  defp job!(worker, state) do
    [[id]] = q("INSERT INTO oban_jobs (worker, queue, args, state) VALUES ($1, 'default', '{}', $2::text::oban_job_state) RETURNING id", [worker, state])
    id
  end

  defp sequence!(status, steps, workflow_id \\ nil) do
    [prefix] = for {:sequence, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
    id = Ash.UUID.generate()

    id!(
      "INSERT INTO #{prefix}_sequence (#{prefix}_id, #{prefix}_org_id, #{prefix}_name, #{prefix}_status, #{prefix}_steps, #{prefix}_workflow_id, #{prefix}_inserted_at, #{prefix}_updated_at) VALUES ($1, gen_random_uuid(), 's', $2, $3, $4, now(), now())",
      [Ecto.UUID.dump!(id), status, steps, workflow_id && Ecto.UUID.dump!(workflow_id)]
    )

    id
  end

  defp enrollment!(sequence, status) do
    [p] = for {:enrollment, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
    id = Ash.UUID.generate()

    id!(
      "INSERT INTO #{p}_enrollment (#{p}_id, #{p}_org_id, #{p}_person_id, #{p}_status, #{p}_sequence_id, #{p}_inserted_at, #{p}_updated_at) VALUES ($1, gen_random_uuid(), gen_random_uuid(), $2, $3, now(), now())",
      [Ecto.UUID.dump!(id), status, Ecto.UUID.dump!(sequence)]
    )

    id
  end

  # Refused: the sentence is there, and the database is what it was. Then `undo` is done, and it goes through.
  defp refused!(id, sentence) do
    schema = Scratch.everything()
    error = assert_raise OpenWork, fn -> migrate([{@step, Step}]) end
    assert Scratch.everything() == schema
    message = Exception.message(error)
    assert message =~ "nothing was changed or stamped"
    assert message =~ "docs/upgrade/from-v0.9.0.md step D59"
    assert message =~ sentence
    assert message =~ to_string(id)
    assert Enum.any?(report().groups, &(&1.action == :refuse and Enum.any?(&1.details, fn line -> line =~ sentence end)))
    error.work
  end

  defp goes_through! do
    migrate([{@step, Step}])
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
  end

  describe "an app that lists neither suite" do
    test "does not need the step, which changes nothing" do
      before!([Approvals])
      # the newest step such an app needs is the one before the indexes
      needed = Enum.find_index(Samen.Schema.steps(), &(&1 == V09)) + 1
      assert {:ok, %{need: ^needed}} = Status.check(repo(), component: UpToTheStep)
      schema = Map.delete(Scratch.everything(), "samen_schema_version")
      migrate([{@step, Step}])
      assert Map.delete(Scratch.everything(), "samen_schema_version") == schema
      assert {:ok, %{have: @version}} = Status.check(repo(), component: UpToTheStep)
    end
  end

  describe "an app that lists Automation" do
    test "loses the columns only 0.9.0 reads, with their catalog rows, and keeps every other column and its rows" do
      before!([Automation])
      assert EarlierEngines.columns(Samen.Suite.Names.prefixes(Automation)) == @gone
      assert columns() == Map.new(@gone, fn {_, column} -> {column, true} end)
      # the catalog rows 0.9.0 wrote for them
      for {table, column} <- @gone do
        q("INSERT INTO fld_field SELECT (jsonb_populate_record(f, jsonb_build_object('fld_id', gen_random_uuid(), 'fld_column_name', $2::text, 'fld_logical_name', $2::text))).* FROM fld_field f WHERE fld_table_name = $1 LIMIT 1", [table, column])
      end

      assert length(fields()) == 3
      others = q("SELECT count(*) FROM fld_field")
      assert {:error, {:behind, %{need: @version}}} = Status.check(repo(), component: UpToTheStep)
      assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end

      workflow = workflow!(%{})
      run = run!(nil)
      job!("Samen.Automation.StepWorker", "available")
      before = Scratch.everything()

      assert [%{group: :automation, action: :contract, details: details}] = report().groups
      for {table, column} <- @gone, do: assert(Enum.any?(details, &(&1 =~ "#{table}.#{column}")))
      goes_through!()

      assert columns() == Map.new(@gone, fn {_, column} -> {column, false} end)
      assert fields() == []
      assert [[count]] = q("SELECT count(*) + 3 FROM fld_field")
      assert [[count]] == others
      expected = Enum.reduce(@gone, before, fn {table, column}, tables -> update_in(tables, [table, "columns"], &Map.delete(&1, column)) end)
      assert Map.delete(Scratch.everything(), "samen_schema_version") == Map.delete(expected, "samen_schema_version")
      assert q("SELECT awf_id::text, awf_steps FROM awf_workflow") == [[workflow, [%{"key" => "s1"}]]]
      assert q("SELECT sar_id::text, sar_state FROM sar_run") == [[run, "waiting"]]
      assert report().groups == []

      # each column of the resources is there, so the pages and the engine read them
      for module <- Ash.Domain.Info.resources(Automation) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        # step 14 adds the time zone of a schedule
        fields = for %{column_name: column} <- Samen.Catalog.fields(module), column != "awf_schedule_time_zone", do: column
        assert table["columns"] |> Map.keys() |> Enum.sort() == Enum.sort(fields)
      end
    end

    test "is refused while a workflow is not converted, or was saved by an earlier release after it was" do
      before!([Automation])
      converted = workflow!(%{})
      none = workflow!(%{steps: nil, digest: nil})
      [work] = refused!(none, "1 workflow(s) are not converted to steps: run `mix samen.automation.convert --apply`")
      assert work =~ "it names each one it cannot convert and why"
      refute work =~ converted
      # ids and counts, never what somebody wrote
      refute work =~ "late"

      q("DELETE FROM awf_workflow WHERE awf_id = $1", [Ecto.UUID.dump!(none)])
      q("UPDATE awf_workflow SET awf_actions = '[]'")
      refused!(converted, "1 workflow(s) are not converted to steps")

      q("UPDATE awf_workflow SET awf_steps_from_digest = $1", [digest(%{actions: [], conditions: [], resource_key: nil})])
      goes_through!()
    end

    test "a workflow counts as converted by the digest 0.9.0 wrote" do
      before!([Automation])
      # what 0.9.0 writes for this workflow
      fields = %{
        actions: [%{"kind" => "webhook", "url" => "https://hooks.example.com/a", "include" => ["status"]}],
        conditions: [%{"attribute" => "status", "op" => "eq", "values" => ["open", 3]}],
        resource_key: "Samen.Scopes.Support.Ticket"
      }

      assert digest(fields) == "05fd456dde5ae59377f7e81230cd6e6142c6b40169ee6e553b2de17d42c4b288"
      workflow!(Map.put(fields, :digest, "05fd456dde5ae59377f7e81230cd6e6142c6b40169ee6e553b2de17d42c4b288"))
      goes_through!()
    end

    test "is refused while a run is parked for an earlier release" do
      before!([Automation])
      run!(nil)
      parked = run!("waiting")
      refused!(parked, "1 run(s) are parked for an earlier release: run `mix samen.automation.convert --apply`")
      q("UPDATE sar_run SET sar_parked_state = NULL")
      goes_through!()
    end

    test "is refused while a job of the earlier engine is not finished, in whichever state it is" do
      before!([Automation])
      for state <- ~w(completed discarded cancelled), do: job!("Samen.Automation.RunWorker", state)

      for state <- ~w(available scheduled executing retryable) do
        job = job!("Samen.Automation.RunWorker", state)
        refused!(job, "1 job(s) of Samen.Automation.RunWorker are not finished: let 0.9.0 run them")
        q("DELETE FROM oban_jobs WHERE id = $1", [job])
      end

      goes_through!()
    end

    test "an app without a table of jobs has none that waits" do
      MovedSuites.run!([Automation])
      migrate([{@before, Before}])
      goes_through!()
    end

    test "every kind of open work is named at once, and no more than twenty ids of one" do
      before!([Automation])
      for _ <- 1..23, do: workflow!(%{steps: nil, digest: nil})
      run!("queued")
      job = job!("Samen.Automation.RunWorker", "available")
      work = refused!(job, "23 workflow(s) are not converted to steps")
      assert length(work) == 3
      assert hd(work) =~ " and 3 more)"
      assert length(Regex.scan(~r/[0-9a-f-]{36}/, hd(work))) == 20

      # with twenty there is nothing more to say
      q("DELETE FROM awf_workflow WHERE awf_id IN (SELECT awf_id FROM awf_workflow LIMIT 3)")
      work = refused!(job, "20 workflow(s) are not converted to steps")
      refute hd(work) =~ " more)"
      assert length(Regex.scan(~r/[0-9a-f-]{36}/, hd(work))) == 20
    end

    test "more workflows than one batch holds are all looked at" do
      before!([Automation])
      q("INSERT INTO awf_workflow (awf_org_id, awf_name, awf_steps, awf_steps_from_digest, awf_inserted_at, awf_updated_at) SELECT gen_random_uuid(), 'w', '[]', $1, now(), now() FROM generate_series(1, 1100)", [
        digest(%{actions: [], conditions: [], resource_key: nil})
      ])

      # the last by id
      last = workflow!(%{steps: nil, digest: nil})
      q("UPDATE awf_workflow SET awf_id = 'ffffffff-ffff-ffff-ffff-ffffffffffff' WHERE awf_id = $1", [Ecto.UUID.dump!(last)])
      refused!("ffffffff-ffff-ffff-ffff-ffffffffffff", "1 workflow(s) are not converted")
      q("DELETE FROM awf_workflow WHERE awf_steps IS NULL")
      goes_through!()
    end
  end

  describe "an app that lists Outreach" do
    setup do
      before!([Crm, Outreach])
      :ok
    end

    test "keeps its tables as they are, and needs the version" do
      assert {:error, {:behind, %{need: @version}}} = Status.check(repo(), component: UpToTheStep)
      sequence = sequence!("active", [%{"subject" => "S"}], Ash.UUID.generate())
      ended = for status <- ~w(completed stopped), do: enrollment!(sequence, status)
      before = Map.delete(Scratch.everything(), "samen_schema_version")
      goes_through!()
      assert Map.delete(Scratch.everything(), "samen_schema_version") == before
      assert length(ended) == 2
    end

    test "is refused while an enrollment is open, in whichever state it is" do
      sequence = sequence!("active", [%{"subject" => "S"}], Ash.UUID.generate())

      for status <- ~w(active blocked paused) do
        id = enrollment!(sequence, status)
        refused!(id, "1 enrollment(s) are open (active, blocked or paused), and their sequence has not sent the rest of its emails: let them finish, or stop them with the `:stop` action of the enrollment")
        [p] = for {:enrollment, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
        q("UPDATE #{p}_enrollment SET #{p}_status = 'stopped'")
      end

      # a contact who replied gets no more emails, so that one has ended
      replied = enrollment!(sequence, "paused")
      [p] = for {:enrollment, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
      refused!(replied, "1 enrollment(s) are open")
      q("UPDATE #{p}_enrollment SET #{p}_paused_reason = 'replied' WHERE #{p}_id = $1", [Ecto.UUID.dump!(replied)])
      goes_through!()
    end

    test "is refused while a sequence with emails has no workflow; one that is archived, or has no emails, is none" do
      sequence!("archived", [%{"subject" => "S"}])
      sequence!("active", [])
      id = sequence!("draft", [%{"subject" => "S"}])
      refused!(id, "1 sequence(s) with emails have no workflow: run `mix samen.sequences.convert --apply`; it names each one that stays and why, so change those, or archive them")
      [p] = for {:sequence, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
      q("UPDATE #{p}_sequence SET #{p}_status = 'archived'")
      goes_through!()
    end

    test "is refused while a job of the earlier engine is not finished" do
      job!("Samen.Sequences.SendWorker", "completed")
      job = job!("Samen.Sequences.SendWorker", "scheduled")
      refused!(job, "1 job(s) of Samen.Sequences.SendWorker are not finished: let 0.9.0 run them")
      q("DELETE FROM oban_jobs WHERE id = $1", [job])
      goes_through!()
    end
  end

  test "a suite listed later is done by another delegate of the same version" do
    before!([Approvals])
    migrate([{@step, Step}])
    MovedSuites.run!([Approvals, Automation])
    assert {:error, _} = Status.check(repo(), component: UpToTheStep)
    migrate([{@again, Again}])
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
    assert columns() == Map.new(@gone, fn {_, column} -> {column, false} end)
    assert fields() == []
  end

  test "a suite whose tables never had the columns is taken over as it is" do
    before!([Automation])
    migrate([{@step, Step}])
    # what an app has that built the tables itself in a later release: the tables, and no record of the suite
    q("UPDATE samen_schema_version SET sch_groups = '{}', sch_names = '{}'")
    refute report() |> inspect() =~ "awf_actions"

    migrate([{@again, Again}])
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
    assert Samen.Schema.Version.groups(repo(), "samen")["automation"] == "adopted"
    assert columns() == Map.new(@gone, fn {_, column} -> {column, false} end)
  end

  test "there is no way back: the rollback is refused and changes nothing" do
    before!([Automation])
    migrate([{@step, Down}])
    schema = Scratch.everything()
    assert_raise Samen.Schema.Irreversible, fn -> Ecto.Migrator.run(repo(), [{@step, Down}], :down, step: 1, log: false, migration_lock: false) end
    assert Scratch.everything() == schema
  end

  test "an app that lists neither suite has nothing to bring back: the rollback goes through" do
    before!([Approvals])
    schema = Scratch.everything()
    migrate([{@step, Down}])
    assert Samen.Schema.Version.installed(repo(), "samen") == @version
    Ecto.Migrator.run(repo(), [{@step, Down}], :down, step: 1, log: false, migration_lock: false)
    assert Samen.Schema.Version.installed(repo(), "samen") < @version
    assert Map.delete(Scratch.everything(), "samen_schema_version") == Map.delete(schema, "samen_schema_version")
  end

  describe "tables an app mounts itself" do
    test "finish_steps/2 removes the columns, and refuses while there is work" do
      before!([Automation])
      id = workflow!(%{steps: nil, digest: nil})
      schema = Scratch.everything()
      error = assert_raise OpenWork, fn -> migrate([{@again, OwnAutomation}]) end
      assert Exception.message(error) =~ id
      assert Scratch.everything() == schema

      q("DELETE FROM awf_workflow")
      migrate([{@again, OwnAutomation}])
      assert columns() == Map.new(@gone, fn {_, column} -> {column, false} end)
      assert fields() == []
    end

    test "finish_sequences/2 changes nothing, and refuses while there is work" do
      before!([Crm, Outreach])
      sequence = sequence!("active", [%{"subject" => "S"}], Ash.UUID.generate())
      id = enrollment!(sequence, "active")
      schema = Scratch.everything()
      error = assert_raise OpenWork, fn -> migrate([{@again, OwnOutreach}]) end
      assert Exception.message(error) =~ id
      assert Scratch.everything() == schema

      [p] = for {:enrollment, prefix} <- Samen.Suite.Names.prefixes(Outreach), do: prefix
      q("DELETE FROM #{p}_enrollment")
      migrate([{@again, OwnOutreach}])
      assert Scratch.everything() == schema
    end

    test "the test host's own tables have none of the columns" do
      Samen.TestSandbox.shared!(SamenCore.TestRepo)
      for {module, name} <- [{AutomationFixture.Workflow, "workflow"}, {AutomationFixture.Run, "run"}] do
        table = Samen.Catalog.table_name(module)
        assert table =~ name
        found = SamenCore.TestRepo.query!("SELECT column_name::text FROM information_schema.columns WHERE table_name = $1", [table]).rows |> List.flatten()
        assert found != []
        refute Enum.any?(found, &(&1 =~ ~r/_(actions|steps_from_digest|parked_state)$/))
      end

      assert SamenCore.TestRepo.query!("SELECT to_regclass($1)::text", [Samen.Catalog.table_name(OutreachFixture.Enrollment)]).rows != [[nil]]
    end
  end
end
