defmodule Samen.Schema.ComponentTest do
  @moduledoc """
  `Samen.Schema.Component` (ADR-055) with throwaway steps, run for real through `Ecto.Migrator` against a scratch database:

    * the version stamp is written in the SAME transaction as the DDL it records (a failure after the component ran
      leaves no table and no stamp; the positive control without the failure stamps);
    * a failing step rolls the whole run back; a second run at an installed version changes nothing;
    * rolling back to version 0 runs the steps' `down` (consent to destroy rows is the step's business, never an option); an irreversible step is never rolled back;
    * a version outside the component's range, and a delegate that disables the DDL transaction, are refused.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Version}
  alias Samen.SchemaScratch, as: Scratch

  @v1 20_300_301_000_000
  @v2 20_300_302_000_000

  defmodule One do
    @behaviour Samen.Schema.Step
    def tables, do: ["samen_schema_version", "sch_stub_one"]
    def meta, do: %{phase: :expand, reversible: true}

    def up(ctx) do
      unless MapSet.member?(ctx.existing, "samen_schema_version"), do: Ecto.Migration.execute(Samen.Schema.Version.create_sql())
      Ecto.Migration.execute("CREATE TABLE sch_stub_one (id int)")
    end

    def down(_ctx) do
      Ecto.Migration.execute("DROP TABLE sch_stub_one")
      Ecto.Migration.execute("DROP TABLE samen_schema_version")
    end
  end

  defmodule Two do
    @behaviour Samen.Schema.Step
    def tables, do: ["sch_stub_two"]
    def meta, do: %{phase: :expand, reversible: true}
    def up(_ctx), do: Ecto.Migration.execute("CREATE TABLE sch_stub_two (id int)")
    def down(_ctx), do: Ecto.Migration.execute("DROP TABLE sch_stub_two")
  end

  defmodule Boom do
    @behaviour Samen.Schema.Step
    def tables, do: []
    def meta, do: %{phase: :expand, reversible: true}
    def up(_ctx), do: raise("step two failed")
    def down(_ctx), do: :ok
  end

  defmodule Contract do
    @behaviour Samen.Schema.Step
    def tables, do: ["sch_stub_contract"]
    def meta, do: %{phase: :contract, reversible: false}
    def up(_ctx), do: Ecto.Migration.execute("CREATE TABLE sch_stub_contract (id int)")
    def down(_ctx), do: raise("must never run")
  end

  defmodule Good do
    use Samen.Schema.Component, id: "stub", steps: [Samen.Schema.ComponentTest.One, Samen.Schema.ComponentTest.Two]
  end

  defmodule Failing do
    use Samen.Schema.Component, id: "stub", steps: [Samen.Schema.ComponentTest.One, Samen.Schema.ComponentTest.Boom]
  end

  defmodule WithContract do
    use Samen.Schema.Component, id: "stub", steps: [Samen.Schema.ComponentTest.One, Samen.Schema.ComponentTest.Contract]
  end

  defmodule UpGood do
    use Ecto.Migration
    def up, do: Samen.Schema.ComponentTest.Good.up(__MODULE__, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.ComponentTest.Good.down(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 0)
  end

  defmodule UpOne do
    use Ecto.Migration
    def up, do: Samen.Schema.ComponentTest.Good.up(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 1)
    def down, do: Samen.Schema.ComponentTest.Good.down(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 0)
  end

  defmodule UpOneThenFail do
    use Ecto.Migration

    def up do
      Samen.Schema.ComponentTest.Good.up(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 1)
      execute("SELECT 1 / 0")
    end

    def down, do: :ok
  end

  defmodule UpFailing do
    use Ecto.Migration
    def up, do: Samen.Schema.ComponentTest.Failing.up(__MODULE__, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  defmodule DownWithOption do
    use Ecto.Migration
    def up, do: :ok
    def down, do: Samen.Schema.ComponentTest.Good.down(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 0, allow_data_loss: true)
  end

  defmodule UpContract do
    use Ecto.Migration
    def up, do: Samen.Schema.ComponentTest.WithContract.up(__MODULE__, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.ComponentTest.WithContract.down(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 1)
  end

  defmodule OutOfRange do
    use Ecto.Migration
    def up, do: Samen.Schema.ComponentTest.Good.up(__MODULE__, repo: Samen.SchemaScratch.Repo, version: 3)
    def down, do: :ok
  end

  defmodule NoDdlTransaction do
    use Ecto.Migration
    @disable_ddl_transaction true
    def up, do: Samen.Schema.ComponentTest.Good.up(__MODULE__, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("component")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp stamped, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'stub'")
  defp tables, do: Introspect.table_names(repo())

  test "tables/0 is every table the steps own" do
    assert Good.tables() == ["samen_schema_version", "sch_stub_one", "sch_stub_two"]
    assert Samen.Schema.tables() == Samen.Schema.V01.tables() ++ Samen.Schema.V09.tables() ++ Samen.Schema.V13.tables()
  end

  test "up runs every step and stamps the version; installed/1 reads it back" do
    assert Good.current_version() == 2
    assert Good.installed(repo()) == 0

    Scratch.migrate(repo(), [{@v1, UpGood}])

    assert [[2]] = stamped()
    assert Good.installed(repo()) == 2
    assert MapSet.subset?(MapSet.new(["sch_stub_one", "sch_stub_two"]), tables())
  end

  test "the stamp commits WITH the DDL: a failure after the component ran leaves no table and no stamp" do
    # the version table is committed up front, so a stamp written on ANOTHER connection (outside the migration's
    # transaction) would succeed and survive the rollback
    repo().query!(Version.create_sql())

    assert_raise Postgrex.Error, ~r/division by zero/, fn -> Scratch.migrate(repo(), [{@v1, UpOneThenFail}]) end

    assert [] = q("SELECT * FROM samen_schema_version")
    refute MapSet.member?(tables(), "sch_stub_one")

    # POSITIVE CONTROL: the same component without the failing command stamps and creates
    Scratch.migrate(repo(), [{@v2, UpOne}])
    assert [[1]] = stamped()
    assert MapSet.member?(tables(), "sch_stub_one")
  end

  test "a failing step rolls the whole run back (nothing from step one, no stamp)" do
    assert_raise RuntimeError, "step two failed", fn -> Scratch.migrate(repo(), [{@v1, UpFailing}]) end
    refute MapSet.member?(tables(), "sch_stub_one")
    refute MapSet.member?(tables(), "samen_schema_version")
  end

  test "a second run at an installed version changes nothing" do
    Scratch.migrate(repo(), [{@v1, UpGood}])
    [[stamp_time]] = q("SELECT sch_updated_at FROM samen_schema_version")
    schema = Scratch.everything()

    Scratch.migrate(repo(), [{@v2, UpOne}])

    assert [[^stamp_time]] = q("SELECT sch_updated_at FROM samen_schema_version")
    assert [[2]] = stamped()
    assert Scratch.everything() == schema
  end

  test "rolling back to version 0 runs every step's down" do
    Scratch.migrate(repo(), [{@v1, UpGood}])

    Scratch.migrate(repo(), [{@v1, UpGood}], :down)
    refute MapSet.member?(tables(), "sch_stub_one")
    refute MapSet.member?(tables(), "samen_schema_version")
  end

  test "allow_data_loss is not an option: consent is never written in the migration file" do
    Scratch.migrate(repo(), [{@v1, UpGood}])
    Scratch.migrate(repo(), [{@v2, DownWithOption}])

    assert_raise ArgumentError, ~r/no longer an option.*SAMEN_SCHEMA_ALLOW_DATA_LOSS/s, fn ->
      Scratch.migrate(repo(), [{@v2, DownWithOption}], :down)
    end

    assert MapSet.member?(tables(), "sch_stub_one")
  end

  test "an irreversible step is never rolled back: down names it and nothing changes" do
    Scratch.migrate(repo(), [{@v1, UpContract}])
    assert [[2]] = stamped()

    assert_raise Samen.Schema.Irreversible, ~r/ComponentTest\.Contract.*version 2.*contract/s, fn ->
      Scratch.migrate(repo(), [{@v1, UpContract}], :down)
    end

    assert [[2]] = stamped()
    assert MapSet.member?(tables(), "sch_stub_contract")
  end

  test "a version outside the component's range is refused" do
    assert_raise ArgumentError, ~r/version 3 is not between 0 and 2/, fn -> Scratch.migrate(repo(), [{@v1, OutOfRange}]) end
  end

  test "a delegate that disables the DDL transaction is refused (the stamp could not commit with the DDL)" do
    error =
      assert_raise RuntimeError, ~r/REFUSES to run under @disable_ddl_transaction true/, fn ->
        Scratch.migrate(repo(), [{@v1, NoDdlTransaction}])
      end

    # the message is about THIS call and its reason (the stamp), not the catalog helper's
    assert error.message =~ "Samen.Schema.up/2 and down/2"
    assert error.message =~ "version stamp"
    refute error.message =~ "catalog_sync"
    refute error.message =~ "catalog_parity"

    refute MapSet.member?(tables(), "sch_stub_one")
  end
end
