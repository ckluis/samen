defmodule Samen.AI.TraceCostTest do
  @moduledoc """
  Plan O1 step 4 — the price config shape and the pure `Samen.AI.Trace.cost/2`.

  `config :samen_core, Samen.AI.Trace, prices: %{"model-id" => %{input_per_mtok:, cached_input_per_mtok:,
  output_per_mtok:}}` (each a non-negative `Decimal`, per million tokens). `cost/2` prices one call's three
  token buckets exactly (no floats): `{:ok, Decimal}`, or `:unpriced` for a model with no entry or no model
  at all. An unpriced call keeps its tokens; it never gets a made-up cost.

  The cost roll-up job and any UI are out of scope here.
  """
  use ExUnit.Case, async: false

  alias Samen.AI.Trace

  @prices %{
    "model-a" => %{
      input_per_mtok: Decimal.new("4"),
      cached_input_per_mtok: Decimal.new("0.4"),
      output_per_mtok: Decimal.new("20")
    },
    "model-b" => %{
      input_per_mtok: Decimal.new("0.10"),
      cached_input_per_mtok: Decimal.new("0.01"),
      output_per_mtok: Decimal.new("0.50")
    }
  }

  defp call(model, i, c, o), do: %{model: model, input_tokens: i, cached_input_tokens: c, output_tokens: o}

  test "prices the three token buckets exactly, per million tokens" do
    # 1,000,000 x $4 + 500,000 x $0.4 + 250,000 x $20 = 4 + 0.2 + 5 = 9.2
    assert {:ok, cost} = Trace.cost(call("model-a", 1_000_000, 500_000, 250_000), @prices)
    assert Decimal.equal?(cost, Decimal.new("9.2"))

    # No float rounding: 3 x $0.10 / 1e6 stays exact.
    assert {:ok, cost} = Trace.cost(call("model-b", 3, 0, 0), @prices)
    assert Decimal.equal?(cost, Decimal.new("0.0000003"))

    # CONTROL: each bucket contributes (a mutant that drops one changes the answer).
    assert {:ok, i} = Trace.cost(call("model-a", 1_000_000, 0, 0), @prices)
    assert {:ok, c} = Trace.cost(call("model-a", 0, 1_000_000, 0), @prices)
    assert {:ok, o} = Trace.cost(call("model-a", 0, 0, 1_000_000), @prices)
    assert [Decimal.new("4"), Decimal.new("0.4"), Decimal.new("20")] |> Enum.zip([i, c, o]) |> Enum.all?(fn {a, b} -> Decimal.equal?(a, b) end)
  end

  test "RED: a model with no price, or no model at all, is :unpriced — never a made-up cost" do
    assert Trace.cost(call("model-unknown", 1_000, 0, 1_000), @prices) == :unpriced
    assert Trace.cost(call(nil, 1_000, 0, 1_000), @prices) == :unpriced
    assert Trace.cost(call("model-a", 1_000, 0, 1_000), %{}) == :unpriced
    # CONTROL: the same tokens are priced when the model is.
    assert {:ok, _} = Trace.cost(call("model-a", 1_000, 0, 1_000), @prices)
  end

  test "a call that spent nothing costs zero, and a row-shaped map works too" do
    assert {:ok, zero} = Trace.cost(call("model-a", 0, 0, 0), @prices)
    assert Decimal.equal?(zero, 0)

    row = %{model: "model-a", input_tokens: 1_000_000, cached_input_tokens: 0, output_tokens: 0, extra: :ignored}
    assert {:ok, cost} = Trace.cost(row, @prices)
    assert Decimal.equal?(cost, 4)
  end

  test "cost/1 reads the configured prices; the configured shape is validated" do
    prev = Application.get_env(:samen_core, Samen.AI.Trace)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, Samen.AI.Trace, prev), else: Application.delete_env(:samen_core, Samen.AI.Trace) end)

    Application.put_env(:samen_core, Samen.AI.Trace, prices: @prices)
    assert {:ok, _} = Trace.cost(call("model-a", 1, 1, 1))
    assert Trace.cost(call("model-zzz", 1, 1, 1)) == :unpriced

    Application.delete_env(:samen_core, Samen.AI.Trace)
    assert Trace.cost(call("model-a", 1, 1, 1)) == :unpriced
  end

  test "RED: cost/2 never raises: an unrelated bad config value is ignored, a bad price config or a bad token count is a tagged error" do
    prev = Application.get_env(:samen_core, Samen.AI.Trace)
    on_exit(fn -> if prev, do: Application.put_env(:samen_core, Samen.AI.Trace, prev), else: Application.delete_env(:samen_core, Samen.AI.Trace) end)

    # A bad retention window is not cost's business: the (valid) prices still price the call.
    Application.put_env(:samen_core, Samen.AI.Trace, retention_days: 0, prices: @prices)
    assert_raise ArgumentError, ~r/retention_days/, fn -> Trace.config!() end
    assert {:ok, cost} = Trace.cost(call("model-a", 1_000_000, 0, 0))
    assert Decimal.equal?(cost, 4)

    # A bad price config is a tagged result, not a raise.
    for bad <- ["free", [{"m", 1}], %{"model-a" => %{input_per_mtok: 4}}, %{m: 1}] do
      Application.put_env(:samen_core, Samen.AI.Trace, prices: bad)
      assert Trace.cost(call("model-a", 1, 1, 1)) == {:error, :invalid_prices}
    end

    # The same for prices handed in, including a rate that is not a number the arithmetic can take.
    assert Trace.cost(call("model-a", 1, 1, 1), "free") == {:error, :invalid_prices}
    nan = %{"model-a" => %{@prices["model-a"] | input_per_mtok: Decimal.new("NaN")}}
    assert Trace.cost(call("model-a", 1, 1, 1), nan) == {:error, :invalid_prices}
    assert Trace.cost(call("model-a", 1, 1, 1), %{"model-a" => %{@prices["model-a"] | input_per_mtok: 4}}) == {:error, :invalid_prices}

    # A token count that is not a non-negative integer (a row with a nil count, say) is a tagged result.
    for bad <- [nil, -1, 1.5, "7"] do
      assert Trace.cost(call("model-a", bad, 0, 0), @prices) == {:error, :invalid_tokens}
      assert Trace.cost(call("model-a", 0, bad, 0), @prices) == {:error, :invalid_tokens}
      assert Trace.cost(call("model-a", 0, 0, bad), @prices) == {:error, :invalid_tokens}
    end

    assert Trace.cost(%{model: "model-a"}, @prices) == {:error, :invalid_tokens}
    assert Trace.cost("junk", @prices) == :unpriced

    # CONTROL: an unpriced model with a nil count is still just :unpriced, and a good call is priced.
    assert Trace.cost(call("model-zzz", nil, nil, nil), @prices) == :unpriced
    assert {:ok, _} = Trace.cost(call("model-a", 1, 1, 1), @prices)
  end

  test "RED: a malformed price entry refuses at config time" do
    bad = [
      %{"m" => %{input_per_mtok: 4, cached_input_per_mtok: Decimal.new(1), output_per_mtok: Decimal.new(1)}},
      %{"m" => %{input_per_mtok: Decimal.new(4), output_per_mtok: Decimal.new(1)}},
      %{"m" => %{input_per_mtok: Decimal.new(-1), cached_input_per_mtok: Decimal.new(1), output_per_mtok: Decimal.new(1)}},
      %{"m" => %{input_per_mtok: Decimal.new(4), cached_input_per_mtok: Decimal.new(1), output_per_mtok: Decimal.new(1), extra: 1}},
      %{"not a model id" => @prices["model-a"]},
      %{m: @prices["model-a"]},
      [{"m", @prices["model-a"]}],
      "free"
    ]

    for prices <- bad do
      assert_raise ArgumentError, ~r/prices/, fn -> Trace.config!(prices: prices) end
    end

    # CONTROL: the well-formed map passes, and so does no prices at all.
    assert %{prices: @prices} = Trace.config!(prices: @prices)
    assert %{prices: %{}} = Trace.config!([])
  end
end
