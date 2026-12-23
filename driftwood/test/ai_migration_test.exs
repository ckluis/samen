defmodule Driftwood.AiMigrationTest do
  @moduledoc """
  `Samen.AI.Migration` lays the AI tables a host gets by hand: on a scratch database it creates the columns, defaults,
  keys and indexes that this host's own twelve migrations create, with the same catalog rows, and `down/0` takes them away.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.Introspect

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :driftwood, adapter: Ecto.Adapters.Postgres
  end

  defmodule Prerequisites do
    use Samen.Migration
    def up, do: create_catalog_tables()
    def down, do: :ok
  end

  defmodule SamenAi do
    use Samen.Migration
    def up, do: Samen.AI.Migration.up(__MODULE__)
    def down, do: Samen.AI.Migration.down()
  end

  @steps [{20_300_901_000_000, Prerequisites}, {20_300_901_000_001, SamenAi}]

  setup do
    base = Driftwood.Repo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_ai_#{:rand.uniform(1_000_000)}"
    config = base |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 3) |> Keyword.put(:database, db)
    :ok = Samen.TestDb.reset!(config)
    on_exit(fn -> Samen.TestDb.drop!(config) end)
    start_supervised!({ScratchRepo, config})
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Driftwood.Repo)
    Ecto.Migrator.run(ScratchRepo, @steps, :up, all: true, log: false, migration_lock: false)
    :ok
  end

  defp catalog(repo) do
    for table <- Samen.AI.Install.tables(), into: %{} do
      {table, repo.query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name = $1 ORDER BY 1", [table]).rows}
    end
  end

  test "the framework's migration lays exactly this host's AI tables" do
    tables = Samen.AI.Install.tables()
    role = Keyword.fetch!(Driftwood.Repo.config(), :username)
    here = Introspect.snapshot(Driftwood.Repo, tables, app_role: role)

    assert Enum.sort(Map.keys(here)) == Enum.sort(tables)
    for table <- tables, do: assert(Introspect.snapshot(ScratchRepo, [table], app_role: role)[table] == here[table], "#{table} differs")
    assert catalog(ScratchRepo) == catalog(Driftwood.Repo)

    # CONTROL: the comparison sees one dropped index.
    ScratchRepo.query!("DROP INDEX ai_agent_run_org_idx")
    refute Introspect.snapshot(ScratchRepo, ["ai_agent_run"], app_role: role)["ai_agent_run"] == here["ai_agent_run"]
  end

  test "down/0 takes the tables and their catalog rows away" do
    Ecto.Migrator.run(ScratchRepo, @steps, :down, step: 1, log: false, migration_lock: false)
    present = Introspect.table_names(ScratchRepo)
    for table <- Samen.AI.Install.tables(), do: refute(MapSet.member?(present, table))
    assert ScratchRepo.query!("SELECT count(*) FROM fld_field").rows == [[0]]
  end
end
