defmodule Samen.AI.ModelCallRetentionTest do
  @moduledoc """
  Plan O1 step 3 (ADR-052 amendment) — model-call rows are bounded by a retention window:
  `Samen.AI.Trace.install_retention_specs/1` registers a `:delete` spec on `ai_model_call`'s
  `inserted_at` in the regular `:retention_specs` registry the daily
  `Samen.Retention.SweepWorker` sweeps, started from a transient `Samen.Observability` child
  wherever `config :samen_core, :samen_ai_model_call_repo` names a repo.

  The window is `config :samen_core, Samen.AI.Trace, retention_days: n` (default 30); boot
  raises outside 1..365.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Samen.AI.{ModelCall, Trace}
  alias SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(TestRepo)

    prev_repo = Application.get_env(:samen_core, :samen_ai_model_call_repo)
    prev_specs = Application.get_env(:samen_core, :retention_specs)
    prev_cfg = Application.get_env(:samen_core, Samen.AI.Trace)
    Application.put_env(:samen_core, :samen_ai_model_call_repo, TestRepo)
    Application.delete_env(:samen_core, :retention_specs)
    Application.delete_env(:samen_core, Samen.AI.Trace)

    on_exit(fn ->
      restore(:samen_ai_model_call_repo, prev_repo)
      restore(:retention_specs, prev_specs)
      restore(Samen.AI.Trace, prev_cfg)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore(key, value), do: Application.put_env(:samen_core, key, value)

  defp insert!(org, age_days) do
    id = Ash.UUID.generate()

    TestRepo.query!(
      "INSERT INTO ai_model_call (sam_id, sam_org_id, sam_kind, sam_outcome, sam_latency_ms, sam_simulated, sam_inserted_at, sam_updated_at) " <>
        "VALUES ($1::text::uuid, $2::text::uuid, 'complete', 'ok', 5, true, now() - ($3::int * interval '1 day'), now())",
      [id, org, age_days]
    )

    id
  end

  defp ids(org) do
    ModelCall |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false) |> Enum.map(& &1.id)
  end


  test "RED: a model-call row past the window is swept; CONTROL: a fresher row stays" do
    org = Ash.UUID.generate()
    old = insert!(org, 31)
    fresh = insert!(org, 29)

    Trace.install_retention_specs()
    specs = Application.get_env(:samen_core, :retention_specs, [])
    assert Enum.any?(specs, &(Samen.Retention.Spec.normalize(&1).resource == ModelCall))

    assert %{swept: swept} = Samen.Retention.sweep(specs)
    assert swept >= 1
    assert ids(org) == [fresh]
    refute old in ids(org)
  end

  test "the window defaults to 30 days and follows config" do
    assert [%{ttl_seconds: ttl}] = Trace.retention_specs()
    assert ttl == 30 * 86_400

    Application.put_env(:samen_core, Samen.AI.Trace, retention_days: 7)
    assert [%{ttl_seconds: ttl}] = Trace.retention_specs()
    assert ttl == 7 * 86_400
  end

  test "RED: retention_days outside 1..365 refuses boot" do
    for bad <- [0, -1, 366, 1000, 30.5, "30", nil] do
      Application.put_env(:samen_core, Samen.AI.Trace, retention_days: bad)

      if bad == nil do
        # nil is "not set": the default applies.
        assert [%{ttl_seconds: _}] = Trace.retention_specs()
      else
        assert_raise ArgumentError, ~r/retention_days/, fn -> Samen.Observability.child_specs(:samen_core, replay: false) end
      end
    end

    # CONTROL: the bounds themselves boot.
    for ok <- [1, 365] do
      Application.put_env(:samen_core, Samen.AI.Trace, retention_days: ok)
      assert Samen.Observability.child_specs(:samen_core, replay: false) |> is_list()
    end
  end

  test "the boot child installs the spec wherever the store is mounted, and only then" do
    children = Samen.Observability.child_specs(:samen_core, replay: false)

    installers = for %{id: {Samen.Observability, :ai_model_call_retention, :samen_core}} = c <- children, do: c
    assert [_] = installers
    Enum.each(installers, &({:ok, _} = start_supervised(&1)))

    assert Enum.any?(
             Application.get_env(:samen_core, :retention_specs, []),
             &(Samen.Retention.Spec.normalize(&1).resource == ModelCall)
           )

    Application.delete_env(:samen_core, :samen_ai_model_call_repo)

    refute Enum.any?(
             Samen.Observability.child_specs(:samen_core, replay: false),
             &match?(%{id: {Samen.Observability, :ai_model_call_retention, _}}, &1)
           )
  end

  test "a host entry for the resource above the bound is refused; one inside it is kept" do
    Application.put_env(:samen_core, :retention_specs, [
      %{resource: ModelCall, ttl_seconds: 400 * 86_400, action: :delete}
    ])

    assert_raise ArgumentError, ~r/bounded/, fn -> Trace.install_retention_specs() end

    host = %{resource: ModelCall, ttl_seconds: 10 * 86_400, action: :delete}
    Application.put_env(:samen_core, :retention_specs, [host])
    Trace.install_retention_specs()
    assert Application.get_env(:samen_core, :retention_specs) == [host]
  end
end
