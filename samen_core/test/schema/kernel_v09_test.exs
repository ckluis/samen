defmodule Samen.Schema.KernelV09Test do
  @moduledoc """
  Step V09 of the `samen` schema (ADR-055), against a scratch database: the list of stopped addresses. An app with a scope that
  writes to people needs it; what it builds equals the committed snapshot; the way back drops what it made, and keeps a list with entries.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, V09}
  alias Samen.SchemaScratch, as: Scratch

  @version 9
  @before 20_300_901_000_000
  @step 20_300_902_000_000
  @step_again 20_300_903_000_000

  defmodule Before do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 8, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Migration
      def up, do: Samen.Schema.up(__MODULE__, version: 9, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 8, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  alias __MODULE__.{Step, StepAgain}

  setup_all do
    Scratch.start_all!("v09")
    :ok
  end

  setup do
    Scratch.reset!()
    Scratch.migrate(repo(), [{@before, Before}])
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp to_step, do: Scratch.migrate(repo(), [{@before, Before}, {@step, Step}])
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp groups, do: q("SELECT sch_groups FROM samen_schema_version WHERE sch_component = 'samen'") |> hd() |> hd()
  defp stop!, do: q("INSERT INTO dlv_stopped_address (dlv_org_id, dlv_person_id, dlv_fingerprint) VALUES (gen_random_uuid(), gen_random_uuid(), 'F')")

  test "an app with a scope that writes to people needs it: without it the app does not start, and is told the step of the guide" do
    domains = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, domains) end)

    # CONTROL: the version of an app that writes to nobody is that of its suites
    Application.put_env(:samen_core, :host_domains, [])
    assert Samen.Schema.current_version() == 1
    assert {:ok, %{have: 8, need: 1}} = Status.check(repo())

    Application.put_env(:samen_core, :host_domains, [SamenCore.Support.SuppressionFixture])
    assert Samen.Schema.current_version() == @version
    assert {:error, {:behind, %{have: 8, need: @version}} = reason} = Status.check(repo())
    assert Status.describe(reason) =~ "step D98"
    to_step()
    assert {:ok, %{have: @version, need: @version}} = Status.check(repo())
  end

  test "what it builds equals the committed snapshot (priv/samen/schema/v09.json), with its catalog rows" do
    to_step()
    built = Introspect.snapshot(repo(), V09.tables(), app_role: Scratch.role())

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      File.write!(Path.expand("../../priv/samen/schema/v09.json", __DIR__), Snapshot.encode(built))
    end

    assert built == Snapshot.load!(9)
    indexes = built["dlv_stopped_address"]["indexes"]
    assert indexes["dlv_stopped_address_org_fingerprint_person_index"] =~ "CREATE UNIQUE INDEX"
    assert indexes["dlv_stopped_address_missing_index"] =~ ~r/CREATE UNIQUE INDEX .* WHERE \(dlv_fingerprint IS NULL\)/

    columns = built["dlv_stopped_address"]["columns"] |> Map.keys() |> Enum.sort()
    assert q("SELECT fld_column_name FROM fld_field WHERE fld_table_name = 'dlv_stopped_address' ORDER BY 1") == Enum.map(columns, &[&1])
    assert q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'dlv_stopped_address'") == [["Samen.Delivery.StoppedAddress"]]
  end

  test "a second run changes nothing, and the way back drops what it made" do
    before = Scratch.everything()
    recorded = groups()
    to_step()
    assert groups() == Map.put(recorded, "stopped_addresses", "created")
    built = Scratch.everything()
    Scratch.migrate(repo(), [{@step_again, StepAgain}])
    assert Scratch.everything() == built

    Scratch.migrate(repo(), [{@step_again, StepAgain}], :down)
    assert Scratch.everything() == before
    assert groups() == recorded
    assert q("SELECT count(*) FROM fld_field WHERE fld_table_name = 'dlv_stopped_address'") == [[0]]
    assert Samen.Schema.installed(repo()) == 8
  end

  test "the way back keeps a list with entries, and the way forward again goes on with it" do
    to_step()
    stop!()
    back()
    assert Samen.Schema.installed(repo()) == 8
    refute Map.has_key?(groups(), "stopped_addresses")
    to_step()
    assert groups()["stopped_addresses"] == "adopted"
    assert q("SELECT dlv_fingerprint FROM dlv_stopped_address") == [["F"]]
  end

  test "a table that is there already is taken over when it is the same, stays on the way back, and is refused when it differs" do
    to_step()
    # as a host that made the table itself
    q("UPDATE samen_schema_version SET sch_version = 8, sch_groups = sch_groups - 'stopped_addresses'")
    Scratch.migrate(repo(), [{@step_again, StepAgain}])
    assert groups()["stopped_addresses"] == "adopted"
    Scratch.migrate(repo(), [{@step_again, StepAgain}], :down)
    assert "dlv_stopped_address" in Introspect.table_names(repo())

    q("ALTER TABLE dlv_stopped_address ADD COLUMN dlv_address TEXT")
    assert_raise Samen.Schema.AdoptionError, ~r/dlv_address/, fn -> Scratch.migrate(repo(), [{@step_again, StepAgain}]) end
  end
end
