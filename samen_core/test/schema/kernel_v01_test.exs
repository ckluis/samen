defmodule Samen.Schema.KernelV01Test do
  @moduledoc """
  Kernel step V01 of the framework `samen` schema (ADR-055), run for real through `Ecto.Migrator` against a scratch
  database that holds only the catalog tables:

    * it creates every kernel table and stamps version 1 (the positive control for the adoption tests);
    * what it builds equals the committed snapshot `priv/samen/schema/v01.json` (adoption compares against that file),
      and the snapshot carries the guarantees, not only column names;
    * a second run changes nothing; rolling back drops the tables and needs `allow_data_loss`.

  The stamp-in-the-same-transaction, failing-step and irreversible-step guarantees are in `Samen.Schema.ComponentTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, V01}
  alias Samen.SchemaScratch, as: Scratch

  @v1 20_300_102_000_000
  @v2 20_300_103_000_000

  defmodule Delegate do
    use Ecto.Migration

    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)

    def down,
      do: Samen.Schema.down(__MODULE__, version: 0, allow_data_loss: true, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule DownWithoutConsent do
    use Ecto.Migration

    def up, do: :ok
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule NoRole do
    use Ecto.Migration

    def up, do: Samen.Schema.up(__MODULE__, version: 1, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("v01")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp tables, do: Introspect.table_names(repo())
  defp apply_v1, do: Scratch.migrate(repo(), [{@v1, Delegate}])

  test "creates every kernel table, stamps version 1, and writes catalog rows for the catalogued ones" do
    refute Enum.any?(V01.tables(), &MapSet.member?(tables(), &1))
    apply_v1()

    assert Enum.all?(V01.tables(), &MapSet.member?(tables(), &1))
    assert [[1]] = q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")
    assert [[release]] = q("SELECT sch_release FROM samen_schema_version")
    assert release == to_string(Application.spec(:samen_core, :vsn))
    assert Samen.Schema.installed(repo()) == 1
    assert Samen.Schema.current_version() == 1
    assert [["aqb_query_ledger"], ["aud_chain"], ["dlv_email_event"], ["dlv_suppression"], ["whk_event"]] = q("SELECT tam_table_name FROM tam_table ORDER BY 1")
  end

  test "what V01 builds equals the committed snapshot (priv/samen/schema/v01.json)" do
    apply_v1()
    built = Introspect.snapshot(repo(), V01.tables(), app_role: Scratch.role())

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      File.write!(Path.expand("../../priv/samen/schema/v01.json", __DIR__), Snapshot.encode(built))
    end

    assert Enum.sort(Map.keys(built)) == Enum.sort(V01.tables())
    assert built == Snapshot.load!(1)
    # the snapshot carries the guarantees adoption defends, not only column names
    assert %{"aud_chain_append_only_tg" => _} = built["aud_chain"]["triggers"]
    assert %{"osp_one_active_per_operator" => _} = built["osp_operator_suspension"]["indexes"]
    refute ["$app_role", "UPDATE"] in built["aud_chain"]["grants"]
    assert ["$app_role", "SELECT"] in built["aud_chain"]["grants"]
    assert ["$app_role", "UPDATE"] in built["whk_event"]["grants"]
  end

  test "a second run at the installed version changes nothing" do
    apply_v1()
    [[stamp_time]] = q("SELECT sch_updated_at FROM samen_schema_version")
    schema = Scratch.everything()

    Scratch.migrate(repo(), [{@v2, Delegate}])

    assert [[^stamp_time]] = q("SELECT sch_updated_at FROM samen_schema_version")
    assert Scratch.everything() == schema
  end

  test "rolling back drops the kernel tables, and only with allow_data_loss" do
    apply_v1()
    Scratch.migrate(repo(), [{@v2, DownWithoutConsent}])

    assert_raise ArgumentError, ~r/allow_data_loss: true/, fn -> Scratch.migrate(repo(), [{@v2, DownWithoutConsent}], :down) end
    assert MapSet.member?(tables(), "aud_chain")

    Scratch.migrate(repo(), [{@v1, Delegate}], :down)
    refute Enum.any?(V01.tables(), &MapSet.member?(tables(), &1))
  end

  test "a delegate without otp_app/repo cannot name the audit chain's role: it refuses and creates nothing" do
    assert_raise ArgumentError, ~r/needs the app's Postgres role.*otp_app/s, fn -> Scratch.migrate(repo(), [{@v1, NoRole}]) end
    refute Enum.any?(V01.tables(), &MapSet.member?(tables(), &1))
  end
end
