defmodule Samen.Web.GroupedReadsCostTest do
  @moduledoc "Boards, calendars, charts and the list of campaigns count all their groups in one statement, however many groups there are."
  use Samen.WebTest.DataCase, async: false

  alias Samen.Scopes.Crm.Opportunity
  alias Samen.Web.Marketing.Reads, as: MarketingReads
  alias Samen.Web.{Mount, Reads}
  alias Samen.WebTest.{Crowd, Seeds}

  setup do
    org = Ash.UUID.generate()
    %{org: org, scope: Mount.scope(build_mount(:crm), org)}
  end

  defp deal(org, attrs) do
    Opportunity |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: org, name: "deal", status: :open}, attrs), authorize?: false) |> Ash.create!()
  end

  defp usd(cents), do: Samen.Type.Money.from_cents(cents, :USD)

  test "a calendar counts its days in one statement and reads the days that have something", %{org: org, scope: scope} do
    for {day, n} <- [{3, 4}, {17, 1}], _ <- 1..n, do: deal(org, %{close_date: Date.new!(2026, 5, day)})
    {board, statements} = Crowd.statements(fn -> Reads.calendar_by_day!(Opportunity, :close_date, scope: scope, month: ~D[2026-05-01], per_group_limit: 2) end)

    assert length(statements) == 3
    assert length(board.groups) == 31
    assert %{count: 4, has_more: true, rows: [_, _]} = Enum.at(board.groups, 2)
    assert %{count: 1, has_more: false, rows: [_]} = Enum.at(board.groups, 16)
    assert %{count: 0, has_more: false, rows: [], next_cursor: nil} = Enum.at(board.groups, 0)
  end

  test "a board counts the rows without a value, and the states a caller writes as text", %{org: org, scope: scope} do
    deal(org, %{close_date: nil})
    deal(org, %{close_date: ~D[2026-05-03], status: :won})
    days = Reads.group_by!(Opportunity, :close_date, scope: scope, groups: [nil, ~D[2026-05-03], ~D[2026-05-04]])
    assert Enum.map(days.groups, & &1.count) == [1, 1, 0]
    states = Reads.group_by!(Opportunity, :status, scope: scope, groups: ["won", :open, "lost"])
    assert Enum.map(states.groups, &{&1.key, &1.count, length(&1.rows)}) == [{"won", 1, 1}, {:open, 1, 1}, {"lost", 0, 0}]
  end

  test "a chart reads its total and its slices in two statements, in the values of a sum of each", %{org: org, scope: scope} do
    for {status, cents} <- [open: 100_00, open: 50_50, won: 900_00], do: deal(org, %{status: status, value: usd(cents)})
    groups = [:open, :won, :lost]
    chart = fn measure -> Crowd.statements(fn -> Reads.aggregate_by!(Opportunity, :status, scope: scope, groups: groups, measure: measure) end) end

    assert {counts, [_, _]} = chart.(:count)
    assert Enum.map(counts.points, &{&1.key, &1.value}) == [open: 2, won: 1, lost: 0]

    assert {sums, [_, _]} = chart.({:sum, :value})
    assert Enum.map(sums.points, & &1.value) == [150_50, 900_00, 0] and sums.total == 1_050_50
    assert Money.equal?(hd(sums.points).raw, usd(150_50))
  end

  test "the list of campaigns counts the sends of all it shows in one statement" do
    %{org_id: org, marketing: %{campaign: %{id: id}, active_subscriber: person, suppressed_subscriber: other}} = Seeds.seed_all()
    mount = build_mount(:marketing)
    campaign = Ash.get!(Mount.resource(mount, Campaign), id, authorize?: false)
    attrs = %{org_id: org, campaign_id: id, subscriber_id: person.id}
    send = mount |> Mount.resource(Send) |> Ash.Changeset.for_create(:create_checked, attrs, authorize?: false) |> Ash.create!()
    scope = Mount.scope(mount, org)

    list = fn -> Crowd.statements(fn -> MarketingReads.campaigns_page(mount, scope, %Samen.Web.ListState{page_size: 50}) end) end
    {_page, before} = list.()
    ids = Crowd.copies!(campaign, 20)
    # a campaign has one send to a person
    Crowd.copies!(send, 3, %{campaign_id: {:each, [hd(ids), hd(ids), List.last(ids)]}, subscriber_id: {:each, [person.id, other.id, person.id]}, provider_message_id: nil})

    {page, statements} = list.()
    assert length(statements) == length(before)
    counts = Map.new(page.items, &{&1.id, &1.send_count})
    assert {counts[hd(ids)], counts[Enum.at(ids, 5)], counts[List.last(ids)]} == {2, 0, 1}
  end
end
