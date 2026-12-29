defmodule Samen.Schema.SuitesV12Test do
  @moduledoc """
  Step V12 of the `samen` schema, against a scratch database: the language of a person and of an organization.

    * an app that does not list Identity does not need the step; one that does, does not start without it;
    * a new app and an app that ran the steps before it get the same two columns, with their catalog rows, and nothing else changes;
    * a column that is there already is taken when it is a text that may be empty, and refused otherwise, with nothing changed;
    * the way back removes what the step made, and leaves a column it found.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{AdoptionError, Introspect, Status, SuiteMove, V12}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Identity}
  alias SamenCore.Support.MovedSuites

  @version 12
  @before 20_301_201_000_000
  @step 20_301_202_000_000
  @step_again 20_301_203_000_000

  alias __MODULE__.{Before, Step, StepAgain}

  defmodule Before do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 11, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      def up, do: Samen.Schema.up(__MODULE__, version: 12, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 11, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v12")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role())
  # what is left of this step; the steps after it are in the report too
  defp languages, do: Enum.filter(report().groups, &(&1.group in [:language_of_organization, :language_of_person]))
  defp groups, do: q("SELECT sch_groups FROM samen_schema_version WHERE sch_component = 'samen'") |> hd() |> hd()
  defp columns, do: q("SELECT table_name::text, column_name::text, data_type::text, is_nullable::text FROM information_schema.columns WHERE table_schema = 'public' ORDER BY 1, 2")
  defp catalog, do: q("SELECT fld_table_name, fld_column_name FROM fld_field WHERE fld_column_name LIKE '%language' ORDER BY 1")

  @added [["ido_org", "ido_language", "text", "YES"], ["usr_user", "usr_language", "text", "YES"]]

  # a database whose Identity was moved by the steps before this one, as an app has it that ran them with the release before
  defp to_before do
    MovedSuites.run!([Identity])
    migrate([{@before, Before}])
    q("DELETE FROM fld_field WHERE fld_column_name LIKE '%language'")
    assert catalog() == []
  end

  test "an app that does not list Identity does not need the step; one that does, does not start without it" do
    MovedSuites.run!([Approvals])
    assert Samen.Schema.current_version() < @version
    MovedSuites.run!([Identity])
    assert Samen.Schema.current_version() >= @version

    migrate([{@before, Before}])
    assert {:error, {:behind, %{have: 11}} = reason} = Status.check(repo())
    assert Status.describe(reason) =~ ~r{docs/upgrade/from-v0\.9\.0\.md [^)]*step D100}
    migrate([{@step, Step}])
    assert languages() == []
  end

  test "the step adds the two columns with their catalog rows and changes nothing else; a second run changes nothing" do
    to_before()
    before = columns()
    shape = Introspect.snapshot(repo(), SuiteMove.tables(Identity), app_role: Scratch.role())
    recorded = groups()

    # what the step is about to do is in the report
    assert [%{group: :language_of_organization, action: :converge}, %{group: :language_of_person, action: :converge, details: [detail]}] = languages()
    assert detail =~ "usr_language"

    migrate([{@step, Step}])
    assert columns() -- before == @added
    assert before -- columns() == []
    assert catalog() == [["ido_org", "ido_language"], ["usr_user", "usr_language"]]
    assert groups() == Map.merge(recorded, %{"language_of_organization" => "created", "language_of_person" => "created"})
    assert languages() == []

    built = Scratch.everything()
    migrate([{@step_again, StepAgain}])
    assert Scratch.everything() == built

    # the way back leaves the database as the steps before made it
    Scratch.migrate(repo(), [{@step_again, StepAgain}], :down)
    assert columns() == before
    assert Introspect.snapshot(repo(), SuiteMove.tables(Identity), app_role: Scratch.role()) == shape
    assert catalog() == []
    assert groups() == recorded
    assert Samen.Schema.installed(repo()) == 11
  end

  test "a new app gets the same columns from one migration" do
    MovedSuites.run!([Identity])
    migrate([{@step, Step}])
    assert for([table, column | _] = row <- columns(), column in ["ido_language", "usr_language"], table in ["ido_org", "usr_user"], do: row) == @added
    assert catalog() == [["ido_org", "ido_language"], ["usr_user", "usr_language"]]
    assert languages() == []
  end

  test "a suite listed later gets its columns from another delegate of the same version" do
    MovedSuites.run!([Approvals])
    migrate([{@step, Step}])
    refute Enum.any?(columns(), &("usr_language" in &1))
    MovedSuites.run!([Approvals, Identity])
    migrate([{@step_again, StepAgain}])
    assert Enum.filter(columns(), &(hd(&1) in ["ido_org", "usr_user"] and Enum.at(&1, 1) =~ "language")) == @added
  end

  test "nothing waits in a suite whose tables an earlier step has still to move" do
    MovedSuites.run!([Approvals])
    migrate([{@before, Before}])
    assert V12.pending_groups(repo(), "samen") == []
    MovedSuites.run!([Approvals, Identity])
    assert V12.pending_groups(repo(), "samen") == []
    # CONTROL: once they are moved it does
    Scratch.reset!()
    to_before()
    assert [language_of_organization: _, language_of_person: _] = V12.pending_groups(repo(), "samen")
  end

  test "a column that is there already is taken as it is, and the way back leaves it with what it holds" do
    to_before()
    q("ALTER TABLE usr_user ADD COLUMN usr_language TEXT")
    q("INSERT INTO usr_user (usr_language, usr_org_id, usr_inserted_at, usr_updated_at) VALUES ('nl', gen_random_uuid(), now(), now())")
    migrate([{@step, Step}])
    assert %{"language_of_organization" => "created", "language_of_person" => "adopted"} = groups()
    assert catalog() == [["ido_org", "ido_language"], ["usr_user", "usr_language"]]

    back()
    assert q("SELECT usr_language FROM usr_user") == [["nl"]]
    refute Enum.any?(columns(), &("ido_language" in &1))
  end

  test "a column of another kind under the name is refused, and nothing changes" do
    for definition <- ["INTEGER", "TEXT NOT NULL DEFAULT 'en'"] do
      Scratch.reset!()
      to_before()
      q("ALTER TABLE usr_user ADD COLUMN usr_language #{definition}")
      before = Scratch.everything()
      error = assert_raise AdoptionError, fn -> migrate([{@step, Step}]) end
      assert error.message =~ "usr_language"
      assert [%{name: "usr_language", expected: %{"type" => "text", "null" => true}}] = error.differences
      assert Scratch.everything() == before
      assert report().refuses?
    end
  end

  test "the step holds no table name of any app" do
    refute File.read!(V12.module_info(:compile)[:source]) =~ ~r/(usr|ido)_/
  end
end
