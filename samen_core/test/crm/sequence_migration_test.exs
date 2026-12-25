defmodule Samen.Crm.SequenceMigrationTest do
  @moduledoc """
  The migrations of the Outreach tables: the one that lets a worker take an email (ADR-014 §8), and the one for the emails of workflow runs
  (ADR-061 §9). They change no stored row, and they can be undone.
  """
  use ExUnit.Case, async: false

  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Sequences.Migration
  alias SamenCore.Support.OutreachFixture

  defmodule Claim do
    use Samen.Migration
    def up, do: Migration.add_claim(__MODULE__, OutreachFixture)
    def down, do: Migration.remove_claim(OutreachFixture)
  end

  defmodule Runs do
    use Samen.Migration
    def up, do: Migration.add_runs(__MODULE__, OutreachFixture)
    def down, do: Migration.remove_runs(OutreachFixture)
  end

  @version 20_300_902_000_000

  setup_all do
    Scratch.start_all!("sequence")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate_host!()
    # the host's first migration lists the fields the resource has today; an app that mounted it before has only its columns
    query!("DELETE FROM fld_field WHERE fld_table_name = 'sso_step_send' AND fld_column_name IN ('sso_reason', 'sso_taken_at', 'sso_run_id', 'sso_visit', 'sso_person_id')")
    query!("DELETE FROM fld_field WHERE fld_table_name = 'sos_sequence' AND fld_column_name = 'sos_workflow_id'")
    :ok
  end

  defp run(direction, migration \\ {@version, Claim}), do: Scratch.migrate(Scratch.Repo, [migration], direction)
  defp query!(sql), do: Scratch.Repo.query!(sql).rows
  defp columns, do: query!("SELECT column_name FROM information_schema.columns WHERE table_name = 'sso_step_send' ORDER BY 1") |> List.flatten()
  defp fields, do: query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name = 'sso_step_send' ORDER BY 1") |> List.flatten()

  defp indexes, do: query!("SELECT indexname FROM pg_indexes WHERE tablename = 'sso_step_send' ORDER BY 1") |> List.flatten()

  defp store_an_email!(org) do
    query!("INSERT INTO sos_sequence (sos_org_id, sos_name, sos_inserted_at, sos_updated_at) VALUES ('#{org}', 'S', now(), now())")

    query!(
      "INSERT INTO soe_enrollment (soe_org_id, soe_person_id, soe_sequence_id, soe_inserted_at, soe_updated_at) SELECT sos_org_id, gen_random_uuid(), sos_id, now(), now() FROM sos_sequence"
    )

    query!(
      "INSERT INTO sso_step_send (sso_org_id, sso_enrollment_id, sso_step_index, sso_status, sso_inserted_at, sso_updated_at) SELECT soe_org_id, soe_id, 0, 'failed', now(), now() FROM soe_enrollment"
    )
  end

  test "adds two empty columns with their catalog rows, and takes exactly these away again" do
    store_an_email!(Ecto.UUID.generate())

    {columns, fields, indexes} = {columns(), fields(), indexes()}
    run(:up)
    assert columns() -- columns == ["sso_reason", "sso_taken_at"]
    assert fields() -- fields == ["sso_reason", "sso_taken_at"]
    assert indexes() -- indexes == ["sso_step_send_taken_index"]
    assert query!("SELECT sso_status, sso_reason, sso_taken_at FROM sso_step_send") == [["failed", nil, nil]]

    run(:down)
    assert {columns(), fields(), indexes()} == {columns, fields, indexes}
  end

  describe "the columns of an email of a workflow run" do
    setup do
      run(:up)
      :ok
    end

    @runs {20_300_902_000_001, Runs}

    defp workflow_column, do: query!("SELECT sos_workflow_id FROM sos_sequence")

    defp of_a_run!(org, run, visit) do
      query!(
        "INSERT INTO sso_step_send (sso_org_id, sso_run_id, sso_visit, sso_person_id, sso_step_index, sso_status, sso_inserted_at, sso_updated_at) " <>
          "VALUES ('#{org}', '#{run}', #{visit}, gen_random_uuid(), 0, 'queued', now(), now())"
      )
    end

    test "are empty on what is stored, are in the catalog, and go away again" do
      store_an_email!(Ecto.UUID.generate())
      {columns, fields, indexes} = {columns(), fields(), indexes()}
      run(:up, @runs)
      assert columns() -- columns == ["sso_person_id", "sso_run_id", "sso_visit"]
      assert fields() -- fields == ["sso_person_id", "sso_run_id", "sso_visit"]
      assert indexes() -- indexes == ["sso_step_send_run_index"]
      assert query!("SELECT sso_status, sso_run_id, sso_visit, sso_person_id FROM sso_step_send") == [["failed", nil, nil, nil]]
      assert workflow_column() == [[nil]]
      assert query!("SELECT count(*) FROM fld_field WHERE fld_column_name = 'sos_workflow_id'") == [[1]]

      run(:down, @runs)
      assert {columns(), fields(), indexes()} == {columns, fields, indexes}
      assert query!("SELECT count(*) FROM fld_field WHERE fld_column_name = 'sos_workflow_id'") == [[0]]
      assert_raise Postgrex.Error, ~r/undefined_column/, fn -> workflow_column() end
    end

    test "hold one email for each move of a run, and stay while one is stored" do
      {org, run} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
      run(:up, @runs)
      of_a_run!(org, run, 1)
      of_a_run!(org, run, 2)
      assert_raise Postgrex.Error, ~r/sso_step_send_run_index/, fn -> of_a_run!(org, run, 2) end
      assert_raise Postgrex.Error, ~r/not_null_violation/, fn -> run(:down, @runs) end
      assert query!("SELECT count(*) FROM sso_step_send WHERE sso_run_id IS NOT NULL") == [[2]]
    end
  end
end
