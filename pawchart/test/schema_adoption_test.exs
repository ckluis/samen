defmodule PawChart.SchemaAdoptionTest do
  @moduledoc """
  ADR-055 adoption proof for this host: the framework's kernel delegate (`Samen.Schema.up/2`, version 1), run against a
  scratch database built ONLY by this host's own copied migrations, adopts the kernel tables it has and
  creates the one it lacks (`aqb_query_ledger`: pawchart never had the query-budget ledger).
  Positive control: the delegate really stamps (the version row exists afterwards), and a kernel table altered by hand makes
  the same run raise, naming the difference, with nothing stamped.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.Introspect

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :pawchart, adapter: Ecto.Adapters.Postgres
  end

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :pawchart, repo: PawChart.SchemaAdoptionTest.ScratchRepo)
    def down, do: :ok
  end

  @migrations Path.expand("../priv/repo/migrations", __DIR__)

  setup do
    base = PawChart.Repo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_adopt_#{:rand.uniform(1_000_000)}"
    config = base |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 5) |> Keyword.put(:database, db)
    :ok = Samen.TestDb.reset!(config)
    previous_role = Application.fetch_env(:pawchart, :aud_event_app_role)
    Application.put_env(:pawchart, :aud_event_app_role, Keyword.fetch!(base, :username))

    on_exit(fn ->
      case previous_role do
        {:ok, value} -> Application.put_env(:pawchart, :aud_event_app_role, value)
        :error -> Application.delete_env(:pawchart, :aud_event_app_role)
      end
    end)

    on_exit(fn -> Samen.TestDb.drop!(config) end)
    start_supervised!({ScratchRepo, config})

    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, previous || false) end)
    Ecto.Migrator.run(ScratchRepo, @migrations, :up, to_exclusive: 20_261_201_100_000, log: false, migration_lock: false)
    :ok
  end

  defp everything do
    names = ScratchRepo |> Introspect.table_names() |> MapSet.to_list()
    Introspect.snapshot(ScratchRepo, names, app_role: Keyword.fetch!(PawChart.Repo.config(), :username))
  end

  defp adopt, do: Ecto.Migrator.run(ScratchRepo, [{20_300_901_000_000, Delegate}], :up, all: true, log: false, migration_lock: false)

  test "the delegate stamps version 1 and creates only the query ledger" do
    before = everything()
    adopt()

    assert [[1]] = ScratchRepo.query!("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'").rows
    after_ = Map.delete(everything(), "samen_schema_version")
    assert Map.keys(after_) -- Map.keys(before) == ["aqb_query_ledger"]
    assert Map.delete(after_, "aqb_query_ledger") == before
  end

  test "a hand-altered kernel table makes the delegate raise naming it, and nothing is stamped" do
    ScratchRepo.query!("ALTER TABLE whk_event ADD COLUMN whk_extra text")
    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "whk_event column whk_extra"
    refute MapSet.member?(Introspect.table_names(ScratchRepo), "samen_schema_version")
  end
end
