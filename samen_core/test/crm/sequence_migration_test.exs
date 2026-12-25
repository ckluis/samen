defmodule Samen.Crm.SequenceMigrationTest do
  @moduledoc "The migration that lets a worker take an email of a sequence (ADR-014 §8): it changes no stored row, and it can be undone."
  use ExUnit.Case, async: false

  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Sequences.Migration
  alias SamenCore.Support.OutreachFixture

  defmodule Claim do
    use Samen.Migration
    def up, do: Migration.add_claim(__MODULE__, OutreachFixture)
    def down, do: Migration.remove_claim(OutreachFixture)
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
    query!("DELETE FROM fld_field WHERE fld_table_name = 'sso_step_send' AND fld_column_name IN ('sso_reason', 'sso_taken_at')")
    :ok
  end

  defp run(direction), do: Scratch.migrate(Scratch.Repo, [{@version, Claim}], direction)
  defp query!(sql), do: Scratch.Repo.query!(sql).rows
  defp columns, do: query!("SELECT column_name FROM information_schema.columns WHERE table_name = 'sso_step_send' ORDER BY 1") |> List.flatten()
  defp fields, do: query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name = 'sso_step_send' ORDER BY 1") |> List.flatten()

  defp indexes, do: query!("SELECT indexname FROM pg_indexes WHERE tablename = 'sso_step_send' ORDER BY 1") |> List.flatten()

  test "adds two empty columns with their catalog rows, and takes exactly these away again" do
    org = Ecto.UUID.generate()
    query!("INSERT INTO sos_sequence (sos_org_id, sos_name, sos_inserted_at, sos_updated_at) VALUES ('#{org}', 'S', now(), now())")

    query!(
      "INSERT INTO soe_enrollment (soe_org_id, soe_person_id, soe_sequence_id, soe_inserted_at, soe_updated_at) SELECT sos_org_id, gen_random_uuid(), sos_id, now(), now() FROM sos_sequence"
    )

    query!(
      "INSERT INTO sso_step_send (sso_org_id, sso_enrollment_id, sso_step_index, sso_status, sso_inserted_at, sso_updated_at) SELECT soe_org_id, soe_id, 0, 'failed', now(), now() FROM soe_enrollment"
    )

    {columns, fields, indexes} = {columns(), fields(), indexes()}
    run(:up)
    assert columns() -- columns == ["sso_reason", "sso_taken_at"]
    assert fields() -- fields == ["sso_reason", "sso_taken_at"]
    assert indexes() -- indexes == ["sso_step_send_taken_index"]
    assert query!("SELECT sso_status, sso_reason, sso_taken_at FROM sso_step_send") == [["failed", nil, nil]]

    run(:down)
    assert {columns(), fields(), indexes()} == {columns, fields, indexes}
  end
end
