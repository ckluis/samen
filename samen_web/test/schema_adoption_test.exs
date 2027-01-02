defmodule Samen.Web.SchemaAdoptionTest do
  @moduledoc """
  ADR-055 adoption proof for this host: the framework's kernel delegate (`Samen.Schema.up/2`, version 1), run against a
  scratch database built ONLY by this host's own copied migrations, adopts the kernel tables the test host has
  (impersonation, suspension, webhook events, deliverability) and creates the ones it lacks (audit chain, query ledger, break glass).
  Positive control: the delegate really stamps (the version row exists afterwards), and a kernel table altered by hand makes
  the same run raise, naming the difference, with nothing stamped.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.Introspect

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :samen_web, adapter: Ecto.Adapters.Postgres
  end

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_web, repo: Samen.Web.SchemaAdoptionTest.ScratchRepo)
    def down, do: :ok
  end

  @migrations Path.expand("../priv/repo/migrations", __DIR__)

  # The host's migrations run once, before the tests and outside of their time limit: on a busy machine they alone took longer. Each test
  # gets a copy of that database.
  setup_all do
    base = Samen.WebTest.Repo.config()
    built = scratch(base)
    :ok = Samen.TestDb.reset!(built)
    on_exit(fn -> Samen.TestDb.drop!(built) end)
    previous_role = Application.fetch_env(:samen_web, :aud_event_app_role)
    Application.put_env(:samen_web, :aud_event_app_role, Keyword.fetch!(base, :username))

    on_exit(fn ->
      case previous_role do
        {:ok, value} -> Application.put_env(:samen_web, :aud_event_app_role, value)
        :error -> Application.delete_env(:samen_web, :aud_event_app_role)
      end
    end)

    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, previous || false) end)

    {:ok, repo} = ScratchRepo.start_link(built)
    # this host's OWN migrations only: the delegates of the framework's schema are left out, the first is the thing under test
    dir = Path.join(System.tmp_dir!(), "web_adopt_migrations_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for file <- File.ls!(@migrations), not String.ends_with?(file, ["_samen_kernel.exs", "_samen_suites.exs", "_record_suites.exs", "_sales_suites.exs", "_workflow_suites.exs", "_samen_schema_v9.exs", "_indexes_for_much_data.exs", "_earlier_engines_end.exs", "_language_of_a_person.exs", "_fingerprints_to_find_by.exs", "_time_zones.exs", "_account_actions.exs", "_tickets_newest_first.exs"]), do: File.cp!(Path.join(@migrations, file), Path.join(dir, file))
    Ecto.Migrator.run(ScratchRepo, dir, :up, all: true, log: false, migration_lock: false)
    Supervisor.stop(repo)
    %{base: base, built: built[:database]}
  end

  setup %{base: base, built: built} do
    config = scratch(base)
    :ok = Samen.TestDb.copy!(config, built)
    on_exit(fn -> Samen.TestDb.drop!(config) end)
    start_supervised!({ScratchRepo, config})
    :ok
  end

  defp scratch(base) do
    db = "#{Keyword.fetch!(base, :database)}_scratch_adopt_#{System.unique_integer([:positive])}"
    base |> Keyword.delete(:pool) |> Keyword.merge(pool_size: 5, database: db)
  end

  defp everything do
    names = ScratchRepo |> Introspect.table_names() |> MapSet.to_list()
    Introspect.snapshot(ScratchRepo, names, app_role: Keyword.fetch!(Samen.WebTest.Repo.config(), :username))
  end

  defp adopt, do: Ecto.Migrator.run(ScratchRepo, [{20_300_901_000_000, Delegate}], :up, all: true, log: false, migration_lock: false)

  test "the delegate stamps version 1 adopts what is there, creates what is missing" do
    before = everything()
    adopt()

    assert [[1]] = ScratchRepo.query!("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'").rows
    after_ = Map.delete(everything(), "samen_schema_version")
    adopted = ["imp_impersonation_session", "osp_operator_suspension", "whk_event", "dlv_email_event", "dlv_suppression"]
    created = ["aud_chain", "aqb_query_ledger", "brl_reveal_ledger", "brc_break_glass_anchor"]

    assert Enum.sort(Map.keys(after_) -- Map.keys(before)) == Enum.sort(created)
    assert Map.take(after_, adopted) == Map.take(before, adopted)
    assert Map.take(after_, Map.keys(before)) == before
  end

  test "a hand-altered kernel table makes the delegate raise naming it, and nothing is stamped" do
    ScratchRepo.query!("ALTER TABLE whk_event ADD COLUMN whk_extra text")
    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "whk_event column whk_extra"
    refute MapSet.member?(Introspect.table_names(ScratchRepo), "samen_schema_version")
  end
end
