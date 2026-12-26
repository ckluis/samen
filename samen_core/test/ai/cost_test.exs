defmodule Samen.AI.CostTest do
  @moduledoc """
  The price table (`Samen.AI.Cost.table/1`), the price of a call and the roll-up of one organisation (ADR-043 §3.2c): integers only, a
  price per provider, model and first day, and no amount made up for a call without a price or without a token count.
  """
  use ExUnit.Case, async: false

  alias Samen.AI.Agent.Health
  alias Samen.AI.{Cost, ModelCall, Trace}
  alias Samen.OperatorPlane.Actor
  alias SamenCore.TestRepo

  @entry %{provider: "Acme.Llm", model: "model-a", from: ~D[2026-01-01], input: 3_000_000, cached_input: 300_000, output: 15_000_000}
  @today ~D[2026-03-31]

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    before = for key <- [:samen_ai_model_call_repo, Trace], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :samen_ai_model_call_repo, TestRepo)

    on_exit(fn ->
      for {key, was} <- before do
        case was do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    configure([@entry])
    %{org: Ash.UUID.generate()}
  end

  defp configure(prices, rest \\ [currency: "USD"]), do: Application.put_env(:samen_core, Trace, [prices: prices] ++ rest)
  defp table!(prices), do: with({:ok, table} <- Cost.table(currency: "USD", prices: prices), do: table)

  defp call!(org, attrs) do
    {at, attrs} = Keyword.pop(attrs, :at, ~U[2026-03-31 10:00:00Z])

    row =
      Map.merge(
        %{org_id: org, kind: :complete, provider: "Acme.Llm", model: "model-a", input_tokens: 1_000, output_tokens: 100, latency_ms: 5, outcome: :ok, simulated: false},
        Map.new(attrs)
      )

    row = ModelCall |> Ash.Changeset.for_create(:record, row) |> Ash.create!(authorize?: false)
    TestRepo.query!("UPDATE ai_model_call SET sam_inserted_at = $1 WHERE sam_id = $2", [DateTime.to_naive(at), Ecto.UUID.dump!(row.id)])
    row
  end

  defp rollup!(org, opts \\ []) do
    assert {:ok, rollup} = Cost.rollup(org, Keyword.put_new(opts, :today, @today))
    rollup
  end

  describe "the price table" do
    test "tokens times rate is a whole amount, each kind of token at its own rate" do
      table = table!([@entry])
      day = ~D[2026-02-01]
      assert Cost.price(table, "Acme.Llm", "model-a", day, {1, 0, 0}) == {:ok, 3_000_000}
      assert Cost.price(table, "Acme.Llm", "model-a", day, {0, 1, 0}) == {:ok, 300_000}
      assert Cost.price(table, "Acme.Llm", "model-a", day, {0, 0, 1}) == {:ok, 15_000_000}
      assert Cost.price(table, "Acme.Llm", "model-a", day, {2, 3, 4}) == {:ok, 66_900_000}
    end

    test "a token written to the prompt cache has a rate of its own where the entry names one, and is an input token where it does not" do
      day = ~D[2026-02-01]
      own = table!([Map.put(@entry, :cache_write, 3_750_000)])
      assert Cost.price(own, "Acme.Llm", "model-a", day, {10, 1, 1, 4}) == {:ok, 6 * 3_000_000 + 4 * 3_750_000 + 300_000 + 15_000_000}
      assert Cost.price(own, "Acme.Llm", "model-a", day, {10, 1, 1}) == {:ok, 10 * 3_000_000 + 300_000 + 15_000_000}
      # a write that costs nothing is a rate too
      assert Cost.price(table!([Map.put(@entry, :cache_write, 0)]), "Acme.Llm", "model-a", day, {10, 0, 0, 4}) == {:ok, 18_000_000}
      # CONTROL: without the rate
      assert Cost.price(table!([@entry]), "Acme.Llm", "model-a", day, {10, 1, 1, 4}) == {:ok, 10 * 3_000_000 + 300_000 + 15_000_000}
    end

    test "the most a call can cost takes the dearer of the two rates for all of its input" do
      day = ~D[2026-02-01]
      dearer = table!([Map.put(@entry, :cache_write, 3_750_000)])
      cheaper = table!([Map.put(@entry, :cache_write, 1)])
      assert Cost.ceiling(dearer, "Acme.Llm", "model-a", day, {10, 1, 1}) == {:ok, 10 * 3_750_000 + 300_000 + 15_000_000}
      assert Cost.ceiling(cheaper, "Acme.Llm", "model-a", day, {10, 1, 1}) == {:ok, 10 * 3_000_000 + 300_000 + 15_000_000}
      assert Cost.ceiling(table!([@entry]), "Acme.Llm", "model-a", day, {10, 1, 1}) == {:ok, 10 * 3_000_000 + 300_000 + 15_000_000}
      assert Cost.ceiling(dearer, "Acme.Llm", "model-b", day, {10, 1, 1}) == :unpriced
    end

    test "a price holds from its first day, and a later price leaves the earlier days alone" do
      later = %{@entry | from: ~D[2026-02-10], input: 9_000_000}
      one = table!([@entry])

      for order <- [[@entry, later], [later, @entry]] do
        two = table!(order)

        for {day, rate} <- [{~D[2026-01-01], 3_000_000}, {~D[2026-02-09], 3_000_000}, {~D[2026-02-10], 9_000_000}, {~D[2027-01-01], 9_000_000}] do
          assert Cost.price(two, "Acme.Llm", "model-a", day, {1, 0, 0}) == {:ok, rate}
        end

        assert Cost.price(two, "Acme.Llm", "model-a", ~D[2026-02-09], {7, 7, 7}) == Cost.price(one, "Acme.Llm", "model-a", ~D[2026-02-09], {7, 7, 7})
      end

      assert Cost.price(one, "Acme.Llm", "model-a", ~D[2025-12-31], {1, 0, 0}) == :unpriced
    end

    test "a price is of one provider and one model" do
      table = table!([@entry, %{@entry | provider: Samen.AI.Provider.Fake, input: 1}])
      assert Cost.price(table, "Acme.Llm", "model-a", @today, {1, 0, 0}) == {:ok, 3_000_000}
      assert Cost.price(table, "Samen.AI.Provider.Fake", "model-a", @today, {1, 0, 0}) == {:ok, 1}
      assert Cost.price(table, "Other.Llm", "model-a", @today, {1, 0, 0}) == :unpriced
      assert Cost.price(table, "Acme.Llm", "model-b", @today, {1, 0, 0}) == :unpriced
      assert Cost.price(table, nil, nil, @today, {1, 0, 0}) == :unpriced
    end

    test "a price of 0 is a price" do
      assert Cost.price(table!([%{@entry | input: 0}]), "Acme.Llm", "model-a", @today, {5, 0, 0}) == {:ok, 0}
    end

    test "the map form holds for every provider and every day, at the same amounts" do
      table = table!(%{"model-a" => %{input_per_mtok: Decimal.new("3"), cached_input_per_mtok: Decimal.new("0.3"), output_per_mtok: Decimal.new("15.00")}})
      assert Cost.price(table, "Any.Provider", "model-a", ~D[1999-01-01], {2, 3, 4}) == {:ok, 66_900_000}
      assert Cost.price(table, "Any.Provider", "model-b", ~D[1999-01-01], {2, 3, 4}) == :unpriced
      assert {:ok, %{currency: nil}} = Cost.table(prices: %{})
    end

    test "a table that is not valid is refused when the app starts, and says why" do
      decimals = %{input_per_mtok: Decimal.new(1), cached_input_per_mtok: Decimal.new(1), output_per_mtok: Decimal.new(1)}

      bad = [
        [%{@entry | input: 3.0}],
        [%{@entry | cached_input: -1}],
        [%{@entry | output: nil}],
        [%{@entry | from: "2026-01-01"}],
        [%{@entry | model: "not a model id"}],
        [%{@entry | provider: "not a provider"}],
        [%{@entry | provider: 7}],
        [%{@entry | provider: nil}],
        [Map.delete(@entry, :cached_input)],
        [Map.put(@entry, :extra, 1)],
        [Map.put(@entry, :cache_write, nil)],
        [Map.put(@entry, :cache_write, -1)],
        %{"model-a" => Map.put(decimals, :cache_write_per_mtok, 1)},
        %{"model-a" => Map.put(decimals, :cache_write_per_mtok, Decimal.new(-1))},
        %{"model-a" => Map.put(decimals, :cache_write_per_mtok, nil)},
        [@entry, @entry],
        [:free],
        "free",
        %{"model-a" => %{decimals | output_per_mtok: Decimal.new("0.0000001")}},
        %{"model-a" => %{decimals | output_per_mtok: 1}}
      ]

      for prices <- bad do
        assert {:error, "prices: " <> _} = Cost.table(currency: "USD", prices: prices)
        assert_raise ArgumentError, ~r/prices/, fn -> Trace.config!(prices: prices, currency: "USD") end
      end

      for currency <- [nil, "usd", "USDX", :USD] do
        assert {:error, "currency: " <> _} = Cost.table(currency: currency, prices: [@entry])
        assert_raise ArgumentError, ~r/currency/, fn -> Trace.config!(prices: [@entry], currency: currency) end
      end

      assert {:error, _} = Cost.table("junk")
      # CONTROL
      assert %{prices: [@entry]} = Trace.config!(prices: [@entry], currency: "USD")
      assert %{prices: %{"model-a" => ^decimals}} = Trace.config!(prices: %{"model-a" => decimals}, currency: "USD")
      assert %{prices: [%{cache_write: 0}]} = Trace.config!(prices: [Map.put(@entry, :cache_write, 0)], currency: "USD")
      written = Map.put(decimals, :cache_write_per_mtok, Decimal.new(2))
      assert %{prices: %{"model-a" => ^written}} = Trace.config!(prices: %{"model-a" => written}, currency: "USD")
      assert {:ok, table} = Cost.table(prices: %{"model-a" => written})
      assert Cost.price(table, "Any.Llm", "model-a", ~D[2026-01-01], {3, 0, 0, 1}) == {:ok, 4_000_000}
    end
  end

  test "Trace.cost/2 prices one call from the same list" do
    call = %{provider: "Acme.Llm", model: "model-a", inserted_at: ~U[2026-01-01 00:00:00Z], input_tokens: 1_000_000, cached_input_tokens: 0, output_tokens: 1}
    assert {:ok, cost} = Trace.cost(call)
    assert Decimal.equal?(cost, Decimal.new("3.000015"))
    assert Trace.cost(%{call | inserted_at: ~U[2025-12-31 23:59:59Z]}) == :unpriced
    assert Trace.cost(%{call | provider: "Other.Llm"}) == :unpriced
    assert Trace.cost(Map.delete(call, :provider)) == :unpriced
    assert Trace.cost(%{call | input_tokens: nil}) == {:error, :invalid_tokens}
    assert Trace.cost(%{call | input_tokens: -1}) == {:error, :invalid_tokens}
    assert Trace.cost(%{call | input_tokens: nil, model: "model-b"}) == :unpriced
    assert Trace.cost(call, [:free]) == {:error, :invalid_prices}
  end

  test "Trace.cost/2 prices what a call wrote to the cache, from a list and from the map form, and refuses a count that cannot be one" do
    call = %{provider: "Acme.Llm", model: "model-a", inserted_at: ~U[2026-01-01 00:00:00Z], input_tokens: 1_000_000, cached_input_tokens: 0, output_tokens: 0}
    list = [Map.put(@entry, :cache_write, 4_000_000)]
    three = %{input_per_mtok: Decimal.new(3), cached_input_per_mtok: Decimal.new(1), output_per_mtok: Decimal.new(1)}
    map = %{"model-a" => Map.put(three, :cache_write_per_mtok, Decimal.new(4))}

    for prices <- [list, map] do
      for {written, cost} <- [{500_000, "3.5"}, {1_000_000, "4"}, {0, "3"}, {nil, "3"}] do
        assert {:ok, amount} = Trace.cost(Map.put(call, :cache_write_input_tokens, written), prices)
        assert {written, Decimal.equal?(amount, Decimal.new(cost))} == {written, true}
      end

      for wrong <- [1_000_001, -1, "5"], do: assert(Trace.cost(Map.put(call, :cache_write_input_tokens, wrong), prices) == {:error, :invalid_tokens})
    end

    # CONTROL: a price without the rate
    assert {:ok, amount} = Trace.cost(Map.put(call, :cache_write_input_tokens, 500_000), %{"model-a" => three})
    assert Decimal.equal?(amount, Decimal.new(3))
  end

  describe "the roll-up" do
    test "adds up an organisation, its agent definitions and its days", %{org: org} do
      call!(org, agent: "triage")
      call!(org, agent: "triage", at: ~U[2026-03-30 23:59:59Z], input_tokens: 0, cached_input_tokens: 10, output_tokens: 0)
      call!(org, agent: "writer", at: ~U[2026-03-31 00:00:00Z], input_tokens: 1, output_tokens: 0)
      call!(org, input_tokens: 2, output_tokens: 0)
      call!(Ash.UUID.generate(), agent: "triage")

      rollup = rollup!(org)
      assert %{currency: "USD", days: 30, from: ~D[2026-03-02], to: @today, unpriced: []} = rollup

      assert rollup.total == %{
               cost: 4_500_000_000 + 3_000_000 + 3_000_000 + 6_000_000,
               calls: 4,
               priced: 4,
               unpriced: 0,
               uncounted: 0,
               simulated: 0,
               input_tokens: 1_003,
               cached_input_tokens: 10,
               output_tokens: 100,
               cache_write_input_tokens: 0,
               cache_write_unknown: 0
             }

      assert [{"triage", 4_503_000_000, 2}, {"writer", 3_000_000, 1}, {nil, 6_000_000, 1}] = Enum.map(rollup.agents, &{&1.agent, &1.cost, &1.calls})
      assert [{@today, 4_509_000_000}, {~D[2026-03-30], 3_000_000}] = Enum.map(rollup.by_day, &{&1.day, &1.cost})
    end

    test "each day takes the price that held on it, and a price added later leaves the earlier days as they were", %{org: org} do
      call!(org, at: ~U[2026-03-10 12:00:00Z], input_tokens: 1, output_tokens: 0)
      call!(org, at: ~U[2026-03-20 12:00:00Z], input_tokens: 1, output_tokens: 0)
      assert Enum.map(rollup!(org).by_day, & &1.cost) == [3_000_000, 3_000_000]

      configure([@entry, %{@entry | from: ~D[2026-03-20], input: 5_000_000}])
      assert Enum.map(rollup!(org).by_day, & &1.cost) == [5_000_000, 3_000_000]
    end

    test "a call without a price is named and never costs 0", %{org: org} do
      call!(org, agent: "triage", model: "model-new")
      call!(org, agent: "triage", model: "model-new")
      call!(org, agent: "triage", model: nil, provider: nil)
      assert %{total: %{cost: nil, unpriced: 3, priced: 0, calls: 3}, agents: [%{cost: nil}], by_day: [%{cost: nil}]} = rollup = rollup!(org)
      assert rollup.unpriced == [%{provider: "Acme.Llm", model: "model-new", calls: 2}, %{provider: nil, model: nil, calls: 1}]

      call!(org, agent: "triage", input_tokens: 1, output_tokens: 0)
      assert %{total: %{cost: 3_000_000, unpriced: 3, priced: 1}} = rollup!(org)
    end

    test "a call without a token count, and a simulated call, are counted apart and never cost 0", %{org: org} do
      call!(org, input_tokens: 0, output_tokens: 0)
      assert %{cost: nil, uncounted: 1, priced: 0, unpriced: 0, simulated: 0} = rollup!(org).total

      call!(org, simulated: true)
      call!(org, simulated: true, input_tokens: 0, output_tokens: 0)
      assert %{cost: nil, uncounted: 1, simulated: 2, priced: 0, unpriced: 0, calls: 3, input_tokens: 0, output_tokens: 0} = rollup!(org).total

      call!(org, input_tokens: 0, output_tokens: 1)
      assert %{cost: 15_000_000, uncounted: 1, simulated: 2, priced: 1, output_tokens: 1} = rollup!(org).total

      call!(org, model: "model-new", input_tokens: 0, output_tokens: 0)
      assert %{total: %{uncounted: 2, unpriced: 0}, unpriced: []} = rollup!(org)
    end

    test "prices what was written to the cache at its own rate, and counts the calls that do not say it", %{org: org} do
      write = Map.put(@entry, :cache_write, 4_000_000)
      configure([write])
      call!(org, input_tokens: 10, cache_write_input_tokens: 4, output_tokens: 0)
      call!(org, input_tokens: 5, cache_write_input_tokens: 0, output_tokens: 0)
      assert %{cost: 49_000_000, input_tokens: 15, cache_write_input_tokens: 4, cache_write_unknown: 0} = rollup!(org).total

      # a row from before the column, on the same day and on another: priced as input, and counted
      call!(org, input_tokens: 1, output_tokens: 0)
      call!(org, input_tokens: 1, output_tokens: 0, at: ~U[2026-03-30 10:00:00Z])
      assert %{cost: 55_000_000, cache_write_unknown: 2} = rollup!(org).total
      assert Enum.map(rollup!(org).by_day, & &1.cache_write_unknown) == [1, 1]

      # one that has no input, no tokens at all, or is simulated cannot have cost more
      call!(org, input_tokens: 0, output_tokens: 1)
      call!(org, input_tokens: 0, output_tokens: 0)
      call!(org, input_tokens: 7, cache_write_input_tokens: 3, simulated: true)
      call!(org, input_tokens: 7, simulated: true)
      assert %{cache_write_unknown: 2, cache_write_input_tokens: 4} = rollup!(org).total

      # CONTROL: without a rate for it nothing is priced apart, so there is nothing to say
      configure([@entry])
      assert %{cost: 66_000_000, cache_write_unknown: 0, cache_write_input_tokens: 4} = rollup!(org).total
    end

    test "covers the last days, and no more than the rows are kept for", %{org: org} do
      call!(org, at: ~U[2026-03-02 00:00:00Z])
      call!(org, at: ~U[2026-03-01 23:59:59Z])
      assert %{days: 30, total: %{calls: 1}} = rollup!(org)
      assert %{days: 1, from: @today, total: %{calls: 0, cost: nil}, agents: [], by_day: []} = rollup!(org, days: 1)

      configure([@entry], currency: "USD", retention_days: 7)
      assert %{days: 7, from: ~D[2026-03-25]} = rollup!(org)
      assert %{days: 2} = rollup!(org, days: 2)
      configure([@entry], currency: "USD", retention_days: 90)
      assert %{days: 30} = rollup!(org)
      assert %{days: 31, total: %{calls: 2}} = rollup!(org, days: 31)
      assert {:ok, %{to: to}} = Cost.rollup(org)
      assert abs(Date.diff(to, Date.utc_today())) <= 1
    end

    test "not recorded, a price table that is not valid and a failed read are three answers, none of them empty", %{org: org} do
      assert {:ok, %{total: %{calls: 0}}} = Cost.rollup(org)

      configure([%{@entry | input: 3.0}])
      assert Cost.rollup(org) == {:error, :invalid_prices}
      configure([@entry])

      Application.delete_env(:samen_core, :samen_ai_model_call_repo)
      assert Cost.rollup(org) == {:error, :not_recorded}
      Application.put_env(:samen_core, :samen_ai_model_call_repo, TestRepo)

      ExUnit.CaptureLog.capture_log(fn ->
        TestRepo.query!("ALTER TABLE ai_model_call RENAME TO ai_model_call_gone")
        assert Cost.rollup(org) == {:error, :unavailable}
      end)
    end

    test "the operator's way in asks for an operator role first", %{org: org} do
      call!(org, at: DateTime.utc_now(:second))

      for role <- [:operator_admin, :operator_support, :operator_readonly] do
        assert {:ok, %{total: %{calls: 1}}} = Health.costs(Actor.new("op-1", role), org)
      end

      assert {:ok, %{days: 3}} = Health.costs(Actor.new("op-1", :operator_admin), org, days: 3)
      assert Health.costs(%{id: "u", role: :owner, org_id: org}, org) == {:error, :not_authorized}
      Application.delete_env(:samen_core, :samen_ai_model_call_repo)
      assert Health.costs(nil, org) == {:error, :not_authorized}
    end
  end

  test "an amount is written with four decimals and its currency, and a small one never reads as 0" do
    assert Cost.format(12_340_000_000_000, "USD") == "12.3400 USD"
    assert Cost.format(1_234_550_000_000, "EUR") == "1.2346 EUR"
    assert Cost.format(100_000_000, "USD") == "0.0001 USD"
    assert Cost.format(99_999_999, "USD") == "less than 0.0001 USD"
    assert Cost.format(0, nil) == "0.0000"
    # a cost is a whole amount, and never below 0
    for no_amount <- [-1, 1.5, nil], do: assert_raise(FunctionClauseError, fn -> Cost.format(no_amount, "USD") end)
  end
end
