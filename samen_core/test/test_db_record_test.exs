defmodule Samen.TestDbRecordTest do
  @moduledoc """
  `Samen.TestDb.record!/1`: a run that wants to drop the databases it made reads them in the file `SAMEN_TEST_DB_RECORD` names
  (`scripts/gen_probe_guard.sh`). The variable holds for the whole VM, so this module runs alone.
  """
  use ExUnit.Case, async: false

  alias Samen.TestDb

  setup do
    base = SamenCore.TestRepo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_testdbrec_#{System.unique_integer([:positive])}_#{:rand.uniform(1_000_000)}"
    config = base |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 1) |> Keyword.put(:database, db)
    record = Path.join(System.tmp_dir!(), "test_db_record_#{System.unique_integer([:positive])}")
    File.write!(record, "")
    System.put_env("SAMEN_TEST_DB_RECORD", record)

    on_exit(fn ->
      System.delete_env("SAMEN_TEST_DB_RECORD")
      File.rm(record)
      TestDb.drop!(config)
    end)

    {:ok, config: config, db: db, record: record}
  end

  defp oid(config) do
    {:ok, conn} = Postgrex.start_link(config |> Keyword.drop([:pool, :name]) |> Keyword.put(:database, "postgres"))
    result = Postgrex.query!(conn, "SELECT oid FROM pg_database WHERE datname = $1", [config[:database]])
    GenServer.stop(conn)
    List.first(List.flatten(result.rows))
  end

  test "each database reset! and copy! make is in the record, with the oid of the one that had the name before", %{config: config, db: db, record: record} do
    copy = Keyword.update!(config, :database, &(&1 <> "_scratch_copy_1"))
    on_exit(fn -> TestDb.drop!(copy) end)

    :ok = TestDb.reset!(config)
    first = oid(config)
    :ok = TestDb.reset!(config)
    refute oid(config) == first
    :ok = TestDb.copy!(copy, db)

    assert File.read!(record) == "#{db}\t-\n#{db}\t#{first}\n#{copy[:database]}\t-\n"
  end

  test "the name is written before the database is touched", %{config: config, db: db, record: record} do
    :ok = TestDb.reset!(config)
    File.write!(record, "")
    {:ok, conn} = Postgrex.start_link(Keyword.drop(config, [:pool, :name]))
    Postgrex.query!(conn, "SELECT 1", [])
    assert_raise RuntimeError, ~r/in use by other sessions/, fn -> TestDb.reset!(config) end
    GenServer.stop(conn)
    assert File.read!(record) == "#{db}\t#{oid(config)}\n"
  end

  test "no database is made once the record is gone, and none is written without the variable", %{config: config, record: record} do
    File.rm!(record)
    assert_raise RuntimeError, ~r/the run that keeps the record is over/, fn -> TestDb.reset!(config) end
    refute oid(config)

    System.put_env("SAMEN_TEST_DB_RECORD", "")
    assert :ok = TestDb.reset!(config)
    assert oid(config)
    refute File.exists?(record)
  end

  test "a name that is no test database is refused", %{record: record} do
    assert_raise ArgumentError, ~r/refuses/, fn -> TestDb.record!(database: "app_production") end
    assert File.read!(record) == ""
  end
end
