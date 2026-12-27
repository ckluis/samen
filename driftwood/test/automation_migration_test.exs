defmodule Driftwood.AutomationMigrationTest do
  @moduledoc """
  `Samen.Automation.Migration.create_all/2` lays the tables an app that mounts Automation now begins with: on a scratch database it
  creates the columns, defaults, keys, triggers and indexes that this host's migrations of several releases create together, with the
  same catalog rows, and `drop_all/1` takes them away.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.Introspect

  @tables ~w(dwf_workflow drm_reminder des_escalation dru_run dtr_transition)

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :driftwood, adapter: Ecto.Adapters.Postgres
  end

  defmodule Prerequisites do
    use Samen.Migration
    def up, do: create_catalog_tables()
    def down, do: :ok
  end

  defmodule AddAutomation do
    use Samen.Migration
    def up, do: Samen.Automation.Migration.create_all(__MODULE__, Driftwood.Automation)
    def down, do: Samen.Automation.Migration.drop_all(Driftwood.Automation)
  end

  @steps [{20_300_901_000_000, Prerequisites}, {20_300_901_000_001, AddAutomation}]

  setup do
    base = Driftwood.Repo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_wf_#{:rand.uniform(1_000_000)}"
    config = base |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 3) |> Keyword.put(:database, db)
    :ok = Samen.TestDb.reset!(config)
    on_exit(fn -> Samen.TestDb.drop!(config) end)
    start_supervised!({ScratchRepo, config})
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Driftwood.Repo)
    Ecto.Migrator.run(ScratchRepo, @steps, :up, all: true, log: false, migration_lock: false)
    :ok
  end

  defp catalog(repo) do
    for table <- @tables, into: %{} do
      {table, repo.query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name = $1 ORDER BY 1", [table]).rows}
    end
  end

  defp functions(repo), do: repo.query!("SELECT proname FROM pg_proc WHERE proname = 'dtr_transition_refuse_update'").rows

  test "one migration lays exactly the tables this host has after its own" do
    role = Keyword.fetch!(Driftwood.Repo.config(), :username)
    here = Introspect.snapshot(Driftwood.Repo, @tables, app_role: role)

    assert Enum.sort(Map.keys(here)) == Enum.sort(@tables)
    # Three differences: this host keeps the index the list of runs used before it was ordered by time, and has the index and the wide column of schema step V10.
    ScratchRepo.query!("ALTER TABLE dru_run ALTER COLUMN dru_duration_ms TYPE BIGINT")
    ScratchRepo.query!("CREATE INDEX dru_run_running_idx ON dru_run (dru_started_at) WHERE dru_state = 'running'")
    ScratchRepo.query!("CREATE INDEX dru_run_org_id_idx ON dru_run (dru_org_id, dru_id)")
    for table <- @tables, do: assert(Introspect.snapshot(ScratchRepo, [table], app_role: role)[table] == here[table], "#{table} differs")
    assert catalog(ScratchRepo) == catalog(Driftwood.Repo)

    # CONTROL: the comparison sees one dropped index.
    ScratchRepo.query!("DROP INDEX drm_reminder_due_scan_idx")
    refute Introspect.snapshot(ScratchRepo, ["drm_reminder"], app_role: role)["drm_reminder"] == here["drm_reminder"]
  end

  test "the history of a run cannot be changed in the tables it lays" do
    insert = "INSERT INTO dtr_transition (dtr_run_id, dtr_seq, dtr_from_state, dtr_to_state, dtr_outcome, dtr_cause, dtr_org_id, dtr_inserted_at, dtr_updated_at) VALUES (gen_random_uuid(), 1, 'queued', 'running', 'start', 'engine', gen_random_uuid(), now(), now())"
    assert %{num_rows: 1} = ScratchRepo.query!(insert)
    assert {:error, %{postgres: %{message: message}}} = ScratchRepo.query("UPDATE dtr_transition SET dtr_outcome = 'ok'")
    assert message =~ "append-only"
  end

  test "drop_all/1 takes the tables, the function and the catalog rows away" do
    assert functions(ScratchRepo) != []
    Ecto.Migrator.run(ScratchRepo, @steps, :down, step: 1, log: false, migration_lock: false)
    present = Introspect.table_names(ScratchRepo)
    for table <- @tables, do: refute(MapSet.member?(present, table))
    assert functions(ScratchRepo) == []
    assert ScratchRepo.query!("SELECT count(*) FROM fld_field").rows == [[0]]
  end
end
