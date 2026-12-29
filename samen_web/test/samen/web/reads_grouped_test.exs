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

  test "how many rows have a time that is no earlier", %{org: org, scope: scope} do
    for day <- [~D[2026-01-01], ~D[2026-01-02], ~D[2026-01-03], nil], do: deal(org, %{close_date: day})
    assert Grouped.rows!(@opportunity, [], [n: :count, late: {:since, :close_date, ~D[2026-01-02]}], scope: scope) == [%{n: 4, late: 2}]
  end

  test "a month as a key", %{org: org, scope: scope} do
    now = DateTime.utc_now()
    for _ <- 1..2, do: deal(org, %{})
    month = Date.beginning_of_month(DateTime.to_date(now))

    assert Grouped.rows!(@opportunity, [{:month, {:month, :inserted_at}}, :status], [n: :count], scope: scope) == [%{month: month, status: :open, n: 2}]
  end

  test "a field under another name, and the text a map has under a key; a computed key does not take the name of its field", %{org: org, scope: scope} do
    Crowd.copies!(deal(org, %{}), 3, %{custom: {:each, for(place <- ["north", "north", "south"], do: %{"place" => place})}})
    rows = fn key -> Grouped.rows!(@opportunity, [key], [n: :count], scope: scope, sort: [n: :desc, place: :asc]) end

    assert rows.({:place, {:text_in, :custom, "place"}}) == [%{place: "north", n: 2}, %{place: "south", n: 1}, %{place: nil, n: 1}]
    assert rows.({:place, :status}) == [%{place: :open, n: 4}]

    for key <- [{:custom, {:text_in, :custom, "place"}}, {:inserted_at, {:month, :inserted_at}}],
        do: assert_raise(FunctionClauseError, fn -> Grouped.rows!(@opportunity, [key], [n: :count], scope: scope) end)
  end

  test "one key alone, or one measure, is no list of them, and a limit is at least one group", %{org: org, scope: scope} do
    for day <- 1..2, do: deal(org, %{close_date: Date.new!(2026, 1, day)})
    for args <- [[:status, [n: :count]], [[:status], {:n, :count}]],
        do: assert_raise(FunctionClauseError, fn -> apply(Grouped, :rows!, [@opportunity | args] ++ [[scope: scope]]) end)

    first = fn limit -> Grouped.rows!(@opportunity, [:close_date], [n: :count], scope: scope, sort: [close_date: :asc], limit: limit) end
    assert first.(1) == [%{close_date: ~D[2026-01-01], n: 1}]
    assert_raise FunctionClauseError, fn -> first.(0) end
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

  test "the share of each group and the total of all of them", %{org: org, scope: scope} do
    assert Grouped.shares!(@opportunity, :status, :count, scope: scope) == {0, []}
    for {status, day, cents} <- [{:open, 1, 100_00}, {:open, nil, 50_00}, {:won, 2, 900_00}, {:lost, 3, 1_00}], do: deal(org, %{status: status, value: usd(cents), close_date: day && Date.new!(2026, 1, day)})
    deal(Ash.UUID.generate(), %{})

    {total, [%{group: :won, measure: won}]} = Grouped.shares!(@opportunity, :status, {:money, :value}, scope: scope, only: [:won, :on_hold])
    assert Money.equal?(total, usd(1_051_00)) and Money.equal?(won, usd(900_00))
    assert Grouped.shares!(@opportunity, :status, :count, scope: scope, only: []) == {4, []}

    first = %{group: ~D[2026-01-01], measure: 1}
    assert Grouped.shares!(@opportunity, :close_date, :count, scope: scope, limit: 1) == {4, [first]}
    assert Grouped.shares!(@opportunity, :close_date, :count, scope: scope, only: [nil, ~D[2026-01-01]]) == {4, [first, %{group: nil, measure: 1}]}
  end

  test "the share of each group in a sum of whole numbers" do
    %{org_id: org, billing: %{customer: customer}} = Samen.WebTest.Seeds.seed_all()
    scope = Mount.scope(build_mount(:crm), org)
    before = Grouped.rows!(Samen.WebTest.Billing.Invoice, [], [cents: {:sum, :amount_due_cents}], scope: scope) |> hd() |> Map.fetch!(:cents)

    for {status, cents} <- [open: 5, open: 6, void: 7] do
      attrs = %{org_id: org, customer_id: customer.id, status: status, amount_due_cents: cents, currency: "USD"}
      Samen.WebTest.Billing.Invoice |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!()
    end

    assert {total, [%{group: :void, measure: 7}]} = Grouped.shares!(Samen.WebTest.Billing.Invoice, :status, {:sum, :amount_due_cents}, scope: scope, only: [:void])
    assert total == before + 18
  end

  test "amounts of two currencies have no total", %{org: org, scope: scope} do
    deal(org, %{status: :open, value: usd(100_00)})
    deal(org, %{status: :won, value: Samen.Type.Money.from_cents(100_00, :EUR)})
    assert_raise ArgumentError, ~r/amounts in EUR and USD/, fn -> Grouped.shares!(@opportunity, :status, {:money, :value}, scope: scope) end
    assert_raise ArgumentError, ~r/amounts in EUR and USD/, fn -> Grouped.rows!(@opportunity, [], [sum: {:money, :value}], scope: scope) end
    assert [%{sum: %Money{}}, %{sum: %Money{}}] = Grouped.rows!(@opportunity, [:status], [sum: {:money, :value}], scope: scope)
  end

  test "a value that two rows of one query have counts once", %{org: org, scope: scope} do
    for day <- [1, 2, 2], do: deal(org, %{close_date: Date.new!(2026, 1, day)})
    assert Grouped.distinct_count!([{@opportunity, :close_date}], scope: scope) == 2
  end

  test "a field kept in a vault is refused as a key and as a measure", %{scope: scope} do
    assert_raise Reads.MaskedGroupKeyError, fn -> Grouped.rows!(@person, [:full_name], [n: :count], scope: scope) end
    assert_raise Reads.MaskedMeasureError, fn -> Grouped.rows!(@person, [], [last: {:max, :full_name}], scope: scope) end
    assert_raise Reads.MaskedGroupKeyError, fn -> Grouped.shares!(@person, :full_name, :count, scope: scope) end
    assert_raise Reads.MaskedMeasureError, fn -> Grouped.shares!(@person, :job_title, {:sum, :full_name}, scope: scope) end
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
