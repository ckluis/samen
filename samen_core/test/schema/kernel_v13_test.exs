defmodule Samen.Schema.KernelV13Test do
  @moduledoc """
  Step V13 of the `samen` schema (ADR-055), against a scratch database: the table of the fingerprints a record is found by. An app
  with a resource that says `lookup` needs it; what it builds equals the committed snapshot; the way back drops it, with rows in it too.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, V13}
  alias Samen.SchemaScratch, as: Scratch
  alias SamenCore.Support.CrmScopeFixture

  @version 13
  @before 20_301_301_000_000
  @step 20_301_302_000_000
  @step_again 20_301_303_000_000

  defmodule Before do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 12, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  for name <- [Step, StepAgain] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Migration
      def up, do: Samen.Schema.up(__MODULE__, version: 13, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 12, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  alias __MODULE__.{Step, StepAgain}

  setup_all do
    Scratch.start_all!("v13")
    :ok
  end

  setup do
    domains = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, domains) end)
    Application.put_env(:samen_core, :host_domains, [CrmScopeFixture])
    Scratch.reset!()
    Scratch.migrate(repo(), [{@before, Before}])
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp to_step, do: Scratch.migrate(repo(), [{@before, Before}, {@step, Step}])
  defp again(direction \\ :up), do: Scratch.migrate(repo(), [{@step_again, StepAgain}], direction)
  defp groups, do: q("SELECT sch_groups FROM samen_schema_version WHERE sch_component = 'samen'") |> hd() |> hd()

  test "an app whose contacts are found by address needs it: without it the app does not start, and is told the step of the guide" do
    assert Samen.Schema.current_version() == @version
    assert {:error, {:behind, %{have: 12, need: @version}} = reason} = Status.check(repo())
    assert Status.describe(reason) =~ "step D101"
    assert [%{group: :lookup_fingerprints, action: :create}] = Enum.filter(Status.dry_run(repo(), app_role: Scratch.role()).groups, &(&1.group == :lookup_fingerprints))
    to_step()
    assert {:ok, %{have: @version}} = Status.check(repo())

    # CONTROL: an app without such a resource does not
    Application.put_env(:samen_core, :host_domains, [])
    assert Samen.Schema.current_version() < @version
    Scratch.reset!()
    Scratch.migrate(repo(), [{@before, Before}])
    assert V13.pending_groups(repo(), "samen") == []
    Application.put_env(:samen_core, :host_domains, [CrmScopeFixture])
    assert [lookup_fingerprints: _] = V13.pending_groups(repo(), "samen")
  end

  test "what it builds equals the committed snapshot (priv/samen/schema/v13.json)" do
    to_step()
    built = Introspect.snapshot(repo(), V13.tables(), app_role: Scratch.role())
    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1", do: File.write!(Path.expand("../../priv/samen/schema/v13.json", __DIR__), Snapshot.encode(built))
    assert built == Snapshot.load!(@version)
    assert built["pii_lookup"]["indexes"]["pii_lookup_fingerprints_index"] =~ "USING gin (fingerprints)"
  end

  test "a second run changes nothing, and the way back drops it with its rows" do
    before = Scratch.everything()
    to_step()
    assert groups()["lookup_fingerprints"] == "created"
    q("INSERT INTO pii_lookup (subject_id, field, org_id, fingerprints) VALUES (gen_random_uuid(), 'emails', gen_random_uuid(), '{F}')")
    built = Scratch.everything()
    again()
    assert Scratch.everything() == built
    again(:down)
    assert Scratch.everything() == before
    refute Map.has_key?(groups(), "lookup_fingerprints")
    assert Samen.Schema.installed(repo()) == 12
  end

  test "a table that is there already is taken over when it is the same, stays on the way back, and is refused when it differs" do
    to_step()
    q("UPDATE samen_schema_version SET sch_version = 12, sch_groups = sch_groups - 'lookup_fingerprints'")
    again()
    assert groups()["lookup_fingerprints"] == "adopted"
    again(:down)
    assert "pii_lookup" in Introspect.table_names(repo())
    q("ALTER TABLE pii_lookup ADD COLUMN address TEXT")
    assert_raise Samen.Schema.AdoptionError, ~r/address/, fn -> again() end
  end
end
