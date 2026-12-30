defmodule Samen.UpgradeRenameAbbrevTest do
  @moduledoc """
  Step D85 of the upgrade guide, for an app whose table has a prefix of the framework: the migration the guide prints runs here, out of
  the guide, on a table with data, and back.
  """
  use ExUnit.Case, async: false

  alias SamenCore.TestRepo

  @guide Path.expand("../../docs/upgrade/from-v0.1.0.md", __DIR__)
  @external_resource @guide

  setup do
    Samen.TestSandbox.shared!(TestRepo)

    for sql <- [
          "CREATE TABLE era_place (era_id uuid CONSTRAINT era_place_pkey PRIMARY KEY)",
          "CREATE TABLE era_visit_count (era_id uuid CONSTRAINT era_visit_count_pkey PRIMARY KEY, era_day date, era_new_era_total int CONSTRAINT era_visit_count_total_check CHECK (era_new_era_total >= 0), " <>
            "pii_era_note text, era_place_id uuid CONSTRAINT era_visit_count_place_fkey REFERENCES era_place, other text)",
          "CREATE UNIQUE INDEX era_visit_count_per_day_index ON era_visit_count (era_day)",
          "INSERT INTO era_visit_count VALUES (gen_random_uuid(), '2026-12-01', 7, 'vt_1', NULL, 'x')",
          "INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ('era_visit_count', 'MyApp.Reports.VisitCount'), ('era_place', 'MyApp.Reports.Place')",
          "INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type) VALUES ('era_visit_count', 'era_day', 'day', 'date'), " <>
            "('era_visit_count', 'pii_era_note', 'note', 'string'), ('era_place', 'era_id', 'id', 'uuid')",
          "INSERT INTO tnt_field (tnt_org_id, tnt_table_name, tnt_field_name, tnt_type, inserted_at, updated_at) VALUES (gen_random_uuid(), 'era_visit_count', 'mood', 'string', now(), now())"
        ],
        do: TestRepo.query!(sql)

    [_, code] = Regex.run(~r/```elixir\n(   defmodule MyApp\.Repo\.Migrations\.GiveVisitCountItsOwnAbbrev do.*?)   ```/s, File.read!(@guide))
    [{migration, _}] = Code.compile_string(code)
    on_exit(fn -> :code.purge(migration) && :code.delete(migration) end)
    %{migration: migration}
  end

  test "the migration of the guide renames the table with all it has, and nothing else; `down` is the way back", %{migration: migration} do
    before = state("era")
    place = names("era_place")

    run(migration, :up)
    assert names("avc_visit_count") == {~w(avc_day avc_id avc_new_era_total avc_place_id other pii_avc_note), ~w(avc_visit_count_per_day_index avc_visit_count_pkey), ~w(avc_visit_count_pkey avc_visit_count_place_fkey avc_visit_count_total_check)}
    assert TestRepo.query!("SELECT avc_new_era_total, pii_avc_note FROM avc_visit_count").rows == [[7, "vt_1"]]
    assert catalog("avc_visit_count") == {[["MyApp.Reports.VisitCount"]], [["avc_day", "day"], ["pii_avc_note", "note"]], [["mood"]]}
    assert catalog("era_visit_count") == {[], [], []}
    assert TestRepo.query!("SELECT to_regclass('era_visit_count')").rows == [[nil]]

    # the framework's own table and another table of the app stay as they are
    assert names("era_place") == place
    assert {[["MyApp.Reports.Place"]], [["era_id", "id"]], []} = catalog("era_place")

    run(migration, :down)
    assert state("era") == before
  end

  defp state(abbrev), do: {names("#{abbrev}_visit_count"), catalog("#{abbrev}_visit_count"), TestRepo.query!("SELECT * FROM #{abbrev}_visit_count").rows}

  # a migration runs as the owner of the tables, whom row-level security leaves alone (ADR-066); the user of the tests is bound by it
  defp run(migration, direction) do
    {:ok, result} =
      Samen.RowSecurity.across("a migration", fn ->
        TestRepo.transaction(fn -> Ecto.Migration.Runner.run(TestRepo, TestRepo.config(), 1, migration, :forward, direction, direction, log: false) end)
      end)

    result
  end

  defp names(table) do
    list = fn sql -> TestRepo.query!(sql).rows |> List.flatten() |> Enum.sort() end

    {list.("SELECT attname::text FROM pg_attribute WHERE attrelid = '#{table}'::regclass AND attnum > 0"), list.("SELECT indexrelid::regclass::text FROM pg_index WHERE indrelid = '#{table}'::regclass"),
     list.("SELECT conname::text FROM pg_constraint WHERE conrelid = '#{table}'::regclass AND contype <> 'n'")}
  end

  defp catalog(table) do
    {TestRepo.query!("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [table]).rows,
     TestRepo.query!("SELECT fld_column_name, fld_logical_name FROM fld_field WHERE fld_table_name = $1 ORDER BY fld_column_name", [table]).rows,
     TestRepo.query!("SELECT tnt_field_name FROM tnt_field WHERE tnt_table_name = $1", [table]).rows}
  end
end
