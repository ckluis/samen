defmodule Samen.Web.ReadsGroupedTest do
  @moduledoc """
  `Samen.Web.Reads.Grouped`: groups and totals in one SQL statement, over the rows the reader may see. And
  `Samen.Web.Reads.by_ids!/3`: the rows a page points at, by their ids.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Web.Mount
  alias Samen.Web.Reads
  alias Samen.Web.Reads.Grouped
  alias Samen.WebTest.Crowd

  @opportunity Samen.Scopes.Crm.Opportunity
  @person Samen.Scopes.Crm.Person

  setup do
    org = Ash.UUID.generate()
    %{org: org, scope: Mount.scope(build_mount(:crm), org)}
  end

  defp deal(org, attrs) do
    @opportunity
    |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: org, name: "deal", status: :open}, attrs), authorize?: false)
    |> Ash.create!()
  end

  defp usd(cents), do: Samen.Type.Money.from_cents(cents, :USD)

  test "one row per group, with a count, a sum, the first and the last, in the order asked", %{org: org, scope: scope} do
    deal(org, %{value: usd(100_00), close_date: ~D[2026-03-01]})
    deal(org, %{value: usd(50_50), close_date: ~D[2026-01-01]})
    deal(org, %{status: :won, value: usd(900_00), close_date: ~D[2026-02-01]})

    rows = fn sort ->
      Grouped.rows!(@opportunity, [:status], [n: :count, cents: {:sum, :value}, first: {:min, :close_date}, last: {:max, :close_date}],
        scope: scope, sort: sort)
    end

    open = %{status: :open, n: 2, cents: 150_50, first: ~D[2026-01-01], last: ~D[2026-03-01]}
    won = %{status: :won, n: 1, cents: 900_00, first: ~D[2026-02-01], last: ~D[2026-02-01]}

    assert rows.(cents: :desc) == [won, open]
    assert rows.(n: :desc) == [open, won]
    assert rows.(first: :asc) == [open, won]
  end

  test "no key gives one row of totals, also when there is nothing", %{org: org, scope: scope} do
    totals = fn -> Grouped.rows!(@opportunity, [], [n: :count, cents: {:sum, :value}, last: {:max, :close_date}], scope: scope) end
    assert totals.() == [%{n: 0, cents: 0, last: nil}]

    deal(org, %{value: usd(12_34), close_date: ~D[2026-01-01]})
    assert totals.() == [%{n: 1, cents: 12_34, last: ~D[2026-01-01]}]
  end

  test "the filter of the query holds, and only the rows of the reader's organisation are counted", %{org: org, scope: scope} do
    other = Ash.UUID.generate()
    deal(org, %{})
    deal(org, %{status: :lost})
    for _ <- 1..3, do: deal(other, %{})

    assert Grouped.rows!(@opportunity, [:status], [n: :count], scope: scope, sort: [status: :asc]) |> Enum.map(& &1.n) |> Enum.sum() == 2
    assert Grouped.rows!(Ash.Query.filter(@opportunity, status == :open), [], [n: :count], scope: scope) == [%{n: 1}]
    # the rows of the other organisation are there: its own reader counts them
    assert Grouped.rows!(@opportunity, [], [n: :count], scope: Mount.scope(build_mount(:crm), other)) == [%{n: 3}]
  end

  test "a month as a key", %{org: org, scope: scope} do
    now = DateTime.utc_now()
    for _ <- 1..2, do: deal(org, %{})
    month = Date.beginning_of_month(DateTime.to_date(now))

    assert Grouped.rows!(@opportunity, [{:month, {:month, :inserted_at}}, :status], [n: :count], scope: scope) == [%{month: month, status: :open, n: 2}]
  end

  test "the number of groups is bounded, and the empty group sorts last", %{org: org, scope: scope} do
    for day <- 1..4, do: deal(org, %{close_date: Date.new!(2026, 1, day)})
    deal(org, %{close_date: nil})

    days = fn opts -> Grouped.rows!(@opportunity, [:close_date], [n: :count], [scope: scope] ++ opts) |> Enum.map(& &1.close_date) end

    assert days.(sort: [close_date: :desc], limit: 2) == [~D[2026-01-04], ~D[2026-01-03]]
    assert List.last(days.(sort: [close_date: :desc])) == nil
    assert List.last(days.(sort: [close_date: :asc])) == nil
    assert length(days.(limit: :all)) == 5

    more = Grouped.max_groups() + 5
    Crowd.copies!(deal(org, %{close_date: ~D[2026-02-01]}), more, %{close_date: {:each, Enum.map(1..more, &Date.add(~D[2027-01-01], &1))}})
    for opts <- [[], [limit: more]], do: assert(length(days.(opts)) == Grouped.max_groups())
    assert length(days.(limit: :all)) == more + 6
  end

  test "how many different values there are over two queries together", %{org: org, scope: scope} do
    for {status, day} <- [open: 1, open: 2, won: 2, won: 3], do: deal(org, %{status: status, close_date: Date.new!(2026, 1, day)})
    deal(Ash.UUID.generate(), %{close_date: ~D[2026-01-09]})

    open = {Ash.Query.filter(@opportunity, status == :open), :close_date}
    won = {Ash.Query.filter(@opportunity, status == :won), :close_date}

    assert Grouped.distinct_count!([open], scope: scope) == 2
    assert Grouped.distinct_count!([open, won], scope: scope) == 3
  end

  test "a field kept in a vault is refused as a key and as a measure", %{scope: scope} do
    assert_raise Reads.MaskedGroupKeyError, fn -> Grouped.rows!(@person, [:full_name], [n: :count], scope: scope) end
    assert_raise Reads.MaskedMeasureError, fn -> Grouped.rows!(@person, [], [last: {:max, :full_name}], scope: scope) end
    assert_raise Reads.MaskedGroupKeyError, fn -> Grouped.distinct_count!([{@person, :full_name}], scope: scope) end
  end

  test "by_ids!/3 answers for exactly the ids asked, of the reader's organisation", %{org: org, scope: scope} do
    [first, second, _third] = for _ <- 1..3, do: deal(org, %{}).id
    foreign = deal(Ash.UUID.generate(), %{}).id

    found = Reads.by_ids!(@opportunity, [first, nil, second, first, foreign], scope: scope)
    assert Enum.sort(Map.keys(found)) == Enum.sort([first, second])
    assert found[first].id == first
    assert Reads.by_ids!(@opportunity, [nil], scope: scope) == %{}
  end

  test "by_ids!/3 and all!/2 answer for more rows than one read holds", %{org: org, scope: scope} do
    seed = deal(org, %{name: "seed"})
    ids = [seed.id | Crowd.copies!(seed, 402)]
    deal(Ash.UUID.generate(), %{})

    assert map_size(Reads.by_ids!(@opportunity, ids, scope: scope)) == 403
    all = @opportunity |> Ash.Query.sort(inserted_at: :desc) |> Reads.all!(scope: scope)
    assert all |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort(ids)
  end
end
