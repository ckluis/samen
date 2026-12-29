defmodule Samen.Schema.SuitesV14Test do
  @moduledoc """
  Step V14 of the `samen` schema, against a scratch database: the time zone of a person, of an organization and of a workflow's schedule.

    * an app that lists neither Identity nor Automation does not need the step; one that does, does not start without it;
    * a new app and an app that ran the steps before it get the same columns, with their catalog rows, and nothing else changes;
    * a schedule that is there keeps an empty zone;
    * each suite gets its own columns, also when an app lists it later;
    * a column that is there already is taken when it is a text that may be empty, and refused otherwise, with nothing changed;
    * the way back removes what the step made, and leaves a column it found.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Introspect, Status, SuiteMove, V14}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Automation, Identity}
  alias SamenCore.Support.MovedSuites

  @version 14
  @before 20_301_301_000_000
  @step 20_301_302_000_000
  @step_again 20_301_303_000_000

  alias __MODULE__.{Before, Step, StepAgain, UpToTheStep}

  defmodule UpToTheStep do
    use Samen.Schema.Component, id: "samen", steps: Enum.take_while(Samen.Schema.steps(), &(&1 != V14)) ++ [V14]
  end

  defmodule Before do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 13, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      def up, do: Samen.Schema.up(__MODULE__, version: 14, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 13, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v14")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp report, do: Status.dry_run(repo(), component: UpToTheStep, app_role: Scratch.role())
  defp groups, do: q("SELECT sch_groups FROM samen_schema_version WHERE sch_component = 'samen'") |> hd() |> hd()
  defp columns, do: q("SELECT table_name::text, column_name::text, data_type::text, is_nullable::text FROM information_schema.columns WHERE table_schema = 'public' ORDER BY 1, 2")
  defp zones, do: Enum.filter(columns(), fn [_, column | _] -> column =~ ~r/_time_zone$/ end)
  defp catalog, do: q("SELECT fld_table_name, fld_column_name FROM fld_field WHERE fld_column_name LIKE '%time_zone' ORDER BY 1")
  defp shape(suites), do: Introspect.snapshot(repo(), Enum.flat_map(suites, &SuiteMove.tables/1), app_role: Scratch.role())

  @org ["ido_org", "ido_time_zone", "text", "YES"]
  @person ["usr_user", "usr_time_zone", "text", "YES"]
  @schedule ["awf_workflow", "awf_schedule_time_zone", "text", "YES"]

  # a database whose suites were moved by the steps before this one, as an app has it that ran them with the release before
  defp to_before(suites) do
    MovedSuites.run!(suites)
    migrate([{@before, Before}])
    q("DELETE FROM fld_field WHERE fld_column_name LIKE '%time_zone'")
    assert {catalog(), zones()} == {[], []}
  end

  test "an app that lists neither suite does not need the step; one that does, does not start without it" do
    MovedSuites.run!([Approvals])
    assert UpToTheStep.current_version() < @version

    for suite <- [Identity, Automation] do
      Scratch.reset!()
      MovedSuites.run!([suite])
      assert UpToTheStep.current_version() == @version
      migrate([{@before, Before}])
      assert {:error, {:behind, %{need: @version}} = reason} = Status.check(repo(), component: UpToTheStep)
      assert Status.describe(reason) =~ ~r{docs/upgrade/from-v0\.9\.0\.md [^)]*step D102}
      migrate([{@step, Step}])
      assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: UpToTheStep)
    end
  end

  test "the step adds the columns with their catalog rows and changes nothing else; a second run changes nothing" do
    suites = [Identity, Automation]
    to_before(suites)
    q("INSERT INTO awf_workflow (awf_name, awf_schedule_cron, awf_org_id, awf_inserted_at, awf_updated_at) VALUES ('w', '0 9 * * *', gen_random_uuid(), now(), now())")
    before = columns()
    shape = shape(suites)
    recorded = groups()

    # what the step is about to do is in the report
    assert [%{group: :time_zone_of_organization, action: :converge}, %{group: :time_zone_of_person}, %{group: :time_zone_of_schedule, action: :converge, details: [detail]}] = report().groups
    assert detail =~ "awf_schedule_time_zone"

    migrate([{@step, Step}])
    assert columns() -- before == [@schedule, @org, @person]
    assert before -- columns() == []
    assert catalog() == [["awf_workflow", "awf_schedule_time_zone"], ["ido_org", "ido_time_zone"], ["usr_user", "usr_time_zone"]]
    assert groups() == Map.merge(recorded, %{"time_zone_of_organization" => "created", "time_zone_of_person" => "created", "time_zone_of_schedule" => "created"})
    assert report().groups == []
    # an empty zone is UTC: the schedule keeps its times
    assert q("SELECT awf_schedule_time_zone FROM awf_workflow") == [[nil]]

    built = Scratch.everything()
    migrate([{@step_again, StepAgain}])
    assert Scratch.everything() == built

    # the way back leaves the database as the steps before made it
    Scratch.migrate(repo(), [{@step_again, StepAgain}], :down)
    assert columns() == before
    assert shape(suites) == shape
    assert catalog() == []
    assert groups() == recorded
    assert Samen.Schema.installed(repo()) == 13
  end

  test "a new app gets the same columns from one migration" do
    MovedSuites.run!([Identity, Automation])
    migrate([{@step, Step}])
    assert zones() == [@schedule, @org, @person]
    assert length(catalog()) == 3
    assert {:ok, _} = Status.check(repo(), component: UpToTheStep)
  end

  test "each suite gets its own columns, and one listed later from another delegate of the same version" do
    MovedSuites.run!([Approvals])
    migrate([{@step, Step}])
    assert zones() == []
    MovedSuites.run!([Approvals, Identity])
    migrate([{@step_again, StepAgain}])
    assert zones() == [@org, @person]
    MovedSuites.run!([Approvals, Identity, Automation])
    migrate([{@step_again + 1, StepAgain}])
    assert zones() == [@schedule, @org, @person]
  end

  test "a column that is there already is taken as it is, and the way back leaves it with what it holds" do
    to_before([Identity])
    q("ALTER TABLE usr_user ADD COLUMN usr_time_zone TEXT")
    q("INSERT INTO usr_user (usr_time_zone, usr_org_id, usr_inserted_at, usr_updated_at) VALUES ('Asia/Tokyo', gen_random_uuid(), now(), now())")
    migrate([{@step, Step}])
    assert %{"time_zone_of_organization" => "created", "time_zone_of_person" => "adopted"} = groups()
    assert catalog() == [["ido_org", "ido_time_zone"], ["usr_user", "usr_time_zone"]]

    back()
    assert q("SELECT usr_time_zone FROM usr_user") == [["Asia/Tokyo"]]
    assert zones() == [@person]
  end

  test "a column of another kind under the name is refused, and nothing changes" do
    for definition <- ["INTEGER", "TEXT NOT NULL DEFAULT 'Etc/UTC'"] do
      Scratch.reset!()
      to_before([Identity])
      q("ALTER TABLE usr_user ADD COLUMN usr_time_zone #{definition}")
      before = Scratch.everything()
      error = assert_raise AdoptionError, fn -> migrate([{@step, Step}]) end
      assert error.message =~ "usr_time_zone"
      assert [%{name: "usr_time_zone", expected: %{"type" => "text", "null" => true}}] = error.differences
      assert Scratch.everything() == before
      assert report().refuses?
    end
  end

  test "the step holds no table name of any app" do
    refute File.read!(V14.module_info(:compile)[:source]) =~ ~r/(usr|ido|awf)_/
  end
end
