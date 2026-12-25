defmodule Samen.Replay.CatalogBehaviourTest do
  @moduledoc "Catalog text of the recorded visits and of the rows of custom objects, pinned to behaviour. Every RED step pairs with a CONTROL."
  use ExUnit.Case, async: false

  alias Samen.CustomObjects
  alias Samen.CustomObjects.Record
  alias Samen.FeatureFlags.Cache
  alias Samen.Replay
  alias Samen.Replay.{Capture, Frame, Monitor, Session}
  alias SamenCore.Support.ReplayView

  @repo SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(@repo)
    Cache.invalidate_all()

    on_exit(fn ->
      Cache.invalidate_all()
      Replay.erase_runtime_config()
      Capture.detach()
    end)

    %{org: Ash.UUID.generate()}
  end

  defp said(resource, name), do: Ash.Resource.Info.attribute(resource, name).description
  defp table_said(resource), do: Ash.Resource.Info.description(resource)
  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}

  defp start!(orgs, extra \\ []) do
    rule = %{"attribute" => "org_id", "op" => "in", "values" => orgs, "then" => "allow"}
    config = %{enabled: true, rollout_pct: 0, stage: :ga, variants: %{}, target_rules: [rule]}
    start_supervised!({Replay.Supervisor, [flag_opts: [loader: fn "samen.replay" -> {:ok, config} end]] ++ extra})
  end

  # a page of `org` that records: `renders` redraws, then `clicks` events
  defp visit(org, renders, clicks) do
    {pid, ref} =
      spawn_monitor(fn ->
        # the recorder of a page asks this first
        if Replay.decide(org, Replay.runtime_config()) == :on, do: Capture.open(%{org_id: org, view: ReplayView, principal: Ash.UUID.generate()})
        _ = :sys.get_state(Monitor)
        for n <- 1..renders//1, do: Capture.record(:render, %{assigns: %{n: n}})

        for _ <- 1..clicks//1 do
          :telemetry.execute([:phoenix, :live_view, :handle_event, :start], %{system_time: 0}, %{socket: %{view: ReplayView, assigns: %{}}, event: "sort", params: %{}})
        end
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    :ok = Monitor.flush()
  end

  defp visits(org), do: Ash.read!(Session, actor: actor(org, :member))

  test "every table and field of the recorded visits and of a custom record says what it holds" do
    {tables, []} = Samen.CatalogMeaning.introspect([Session, Frame, Record])
    assert length(tables) == 3
    assert Samen.CatalogMeaning.undescribed(tables) == []
  end

  test "a visit is stored only where recording is on and only if the person did something", %{org: org} do
    assert table_said(Session) =~ "in an organization that has recording switched on, and only if the person did something"
    assert said(Session, :interaction_count) =~ "A visit without any is not stored."
    off = Ash.UUID.generate()
    start!([org])

    # RED: nothing done; an organization without recording. CONTROL: one click where it is on
    visit(org, 1, 0)
    visit(off, 1, 1)
    assert visits(org) == []
    assert visits(off) == []
    visit(org, 1, 2)
    assert [%{interaction_count: 2, truncated: false, exit_reason: :normal}] = visits(org)
  end

  test "truncated: a visit at its limit stores no more steps and says so", %{org: org} do
    assert said(Session, :truncated) == "Whether recording stopped early because the visit reached the limit of steps or of size."
    start!([org], max_frames: 3)
    visit(org, 1, 1)
    assert [%{truncated: false}] = visits(org)
    visit(org, 1, 6)
    assert [cut] = Enum.filter(visits(org), & &1.truncated)
    # the clicks after the limit still count
    assert cut.interaction_count == 6
    assert cut.frame_count < 6
  end

  test "the steps of a visit are read by a member and written by no person", %{org: org} do
    for resource <- [Session, Frame], do: assert(table_said(resource) =~ "Reads need the member role in the actor's own organization.")
    start!([org])
    visit(org, 1, 1)
    [visit] = visits(org)

    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Session, actor: actor(org, :viewer))
    frames = Ash.read!(Frame, actor: actor(org, :member))
    assert length(frames) == visit.frame_count
    assert Enum.min(Enum.map(frames, & &1.seq)) == 1
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Frame, actor: actor(org, :viewer))

    attrs = %{org_id: org, session_id: visit.id, seq: 99, kind: :exit, at_ms: 0, payload: %{"reason" => "normal"}}
    assert {:error, %Ash.Error.Forbidden{}} = Frame |> Ash.Changeset.for_create(:record, attrs, actor: actor(org, :owner)) |> Ash.create()
    refute Enum.any?(Ash.Resource.Info.actions(Frame), &(&1.type == :update))
  end

  test "the time a visit is kept is 14 days, and at most 90" do
    assert table_said(Session) =~ "kept for 14 days unless the app sets another time up to 90"
    assert Replay.default_retention_days() == 14
    assert Replay.max_retention_days() == 90
  end

  test "a record of a custom object: undefined fields are refused, and an id in refs is not looked up", %{org: org} do
    assert said(Record, :attributes) =~ "A field that is not defined, a value of the wrong type or one that looks like personal data is refused."
    assert said(Record, :refs) =~ "Only ids and short codes are accepted, and nothing checks that the record exists."
    {:ok, _} = CustomObjects.define_object(%{org_id: org, object_key: "vaccine_lot"}, @repo)
    {:ok, _} = CustomObjects.define_object_field(%{org_id: org, object_key: "vaccine_lot", field_name: "doses", type: "integer"}, @repo)

    create = fn attrs -> Record |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: org, object_key: "vaccine_lot"}, attrs), actor: actor(org, :member)) |> Ash.create() end

    assert {:error, _} = create.(%{attributes: %{"color" => 3}})
    assert {:error, _} = create.(%{attributes: %{"doses" => "many"}})
    assert {:error, _} = create.(%{attributes: %{"doses" => 3}, refs: %{"owner" => "Ada Lovelace"}})
    assert {:ok, _} = create.(%{attributes: %{"doses" => 3}, refs: %{"owner" => Ash.UUID.generate()}})
  end
end
