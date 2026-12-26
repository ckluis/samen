defmodule Samen.AI.Cost do
  @moduledoc """
  What the model calls of an organisation cost (ADR-043 §3.2c): the app's price table, applied to the token counts of the
  `ai_model_call` rows when they are read. Nothing is stored, and the framework ships no prices.

  ## The price table

      config :samen_core, Samen.AI.Trace,
        currency: "USD",
        prices: [
          %{provider: MyApp.ModelProvider, model: "model-id", from: ~D[2026-01-01],
            input: 3_000_000, cached_input: 300_000, output: 15_000_000, cache_write: 3_750_000}
        ]

  A rate is an integer: millionths of the currency per million tokens, so `3_000_000` is 3.00 per million tokens. Tokens times
  rate is a whole number of 10^-12 of the currency; amounts are integers in that unit until `format/2` writes one.

  `from` is the first day (UTC) a price holds. A call takes the entry of its provider and model with the latest `from` that is not
  after its day. A new price is a new entry, which leaves the cost of earlier days alone; editing or removing an entry changes the
  days it covered.

  `cache_write`, the rate of a token written to the provider's prompt cache, may be left out. Such a token is an input token, and without
  the rate it is priced as one.

  The map form `Samen.AI.Trace.cost/2` also reads (`%{"model-id" => %{input_per_mtok: Decimal, …}}`) holds for every provider and day.

  ## What is never shown as 0

  `rollup/2` counts apart, and leaves out of the amount: calls with no price, calls the provider reported no tokens for, and calls of a
  simulated provider. An amount with no priced call in it is `nil`.

  A call that does not say how many of its input tokens were written to the prompt cache (one recorded before the column was there, or one
  of a provider that does not report it) is priced as if none were. Where the price table has a rate for them, the roll-up counts those
  calls as `cache_write_unknown`, because the provider may have billed more for them than is shown.

  The roll-up reaches back as far as the rows do (`retention_days`), and a call made inside a database transaction has no row.
  """

  import Ecto.Query

  alias Samen.AI.{ModelCall, Trace}

  @entry_keys [:cached_input, :from, :input, :model, :output, :provider]
  @rates [:input, :cached_input, :output]
  @map_rates %{input: :input_per_mtok, cached_input: :cached_input_per_mtok, output: :output_per_mtok}
  @map_write :cache_write_per_mtok
  @default_days 30

  @typedoc "An amount in 10^-12 of the currency."
  @type amount :: non_neg_integer()
  @type tokens :: {integer(), integer(), integer()} | {integer(), integer(), integer(), integer()}
  @type table :: %{currency: String.t() | nil, prices: map()}

  @doc """
  The price table of `config` (default: `config :samen_core, Samen.AI.Trace`), or `{:error, reason}` with a sentence that says what is
  wrong with it. No prices at all is an empty table.
  """
  @spec table(term()) :: {:ok, table()} | {:error, String.t()}
  def table(config \\ Application.get_env(:samen_core, Trace, [])) do
    if Keyword.keyword?(config) do
      prices = Keyword.get(config, :prices, %{})
      currency = Keyword.get(config, :currency)

      with :ok <- check_currency(currency, prices),
           {:ok, entries} <- entries(prices),
           :ok <- check_unique(entries) do
        {:ok, %{currency: currency, prices: Enum.group_by(entries, &{&1.provider, &1.model})}}
      end
    else
      {:error, "the configuration is not a keyword list"}
    end
  end

  defp check_currency(nil, [_ | _]), do: {:error, "currency: is missing; name the currency of the prices, such as \"USD\""}
  defp check_currency(nil, _prices), do: :ok

  defp check_currency(currency, _prices) do
    if is_binary(currency) and currency =~ ~r/\A[A-Z]{3}\z/,
      do: :ok,
      else: {:error, "currency: #{inspect(currency)} is not a three-letter code such as \"USD\""}
  end

  defp entries(prices) when is_list(prices), do: collect(prices, &entry/1)
  defp entries(prices) when is_map(prices) and not is_struct(prices), do: collect(prices, &map_entry/1)
  defp entries(_other), do: {:error, "prices: must be a list of entries"}

  defp collect(prices, fun) do
    Enum.reduce_while(prices, {:ok, []}, fn price, {:ok, done} ->
      case fun.(price) do
        {:ok, entry} -> {:cont, {:ok, [entry | done]}}
        :error -> {:halt, {:error, "prices: #{inspect(price)} is not a price entry"}}
      end
    end)
  end

  defp entry(%{provider: provider, model: model, from: %Date{}} = entry) do
    provider = if is_atom(provider) and provider != nil, do: inspect(provider), else: provider

    if Enum.sort(Map.keys(entry) -- [:cache_write]) == @entry_keys and Trace.identifier?(provider) and Trace.model_identifier?(model) and
         Enum.all?(@rates, &rate?(entry[&1])) and rate?(Map.get(entry, :cache_write, 0)),
       do: {:ok, Map.merge(%{cache_write: nil}, %{entry | provider: provider})},
       else: :error
  end

  defp entry(_other), do: :error

  defp rate?(rate), do: is_integer(rate) and rate >= 0

  # The map form: a decimal per million tokens, for every provider (`nil`) and every day (`nil`).
  defp map_entry({model, %{} = rates}) do
    wanted = if Map.has_key?(rates, @map_write), do: Map.put(@map_rates, :cache_write, @map_write), else: @map_rates
    converted = Map.new(wanted, fn {rate, key} -> {rate, millionths(Map.get(rates, key))} end)

    if Trace.model_identifier?(model) and map_size(rates) == map_size(wanted) and Enum.all?(Map.values(converted), &rate?/1),
      do: {:ok, Map.merge(%{provider: nil, model: model, from: nil, cache_write: nil}, converted)},
      else: :error
  end

  defp map_entry(_other), do: :error

  defp millionths(%Decimal{coef: coef} = rate) when is_integer(coef) do
    scaled = Decimal.mult(rate, 1_000_000)
    if Decimal.integer?(scaled), do: Decimal.to_integer(scaled)
  end

  defp millionths(_other), do: nil

  defp check_unique(entries) do
    case entries -- Enum.uniq_by(entries, &{&1.provider, &1.model, &1.from}) do
      [] -> :ok
      [twice | _] -> {:error, "prices: two entries for #{inspect({twice.provider, twice.model, twice.from})}"}
    end
  end

  @doc """
  The cost of `tokens` (`{input, cached_input, output}`, or with a fourth number, how many of the input tokens were written to the prompt
  cache) used on `day` with this provider and model: `{:ok, amount}` in 10^-12 of the currency, or `:unpriced` when no entry held on that day.
  """
  @spec price(table(), String.t() | nil, String.t() | nil, Date.t(), tokens()) :: {:ok, amount()} | :unpriced
  def price(table, provider, model, %Date{} = day, tokens) do
    case held(table, provider, model, day) do
      nil -> :unpriced
      entry -> {:ok, amount(entry, tokens)}
    end
  end

  @doc "The most `tokens` can cost, whatever part of the input the provider writes to its cache; otherwise as `price/5`."
  @spec ceiling(table(), String.t() | nil, String.t() | nil, Date.t(), {integer(), integer(), integer()}) :: {:ok, amount()} | :unpriced
  def ceiling(table, provider, model, %Date{} = day, {input, cached_input, output}) do
    case held(table, provider, model, day) do
      nil -> :unpriced
      entry -> {:ok, max(amount(entry, {input, cached_input, output}), amount(entry, {input, cached_input, output, input}))}
    end
  end

  defp amount(entry, {input, cached_input, output}), do: amount(entry, {input, cached_input, output, 0})

  defp amount(entry, {input, cached_input, output, written}) do
    (input - written) * entry.input + written * (entry.cache_write || entry.input) + cached_input * entry.cached_input + output * entry.output
  end

  # The entry that held on `day`.
  defp held(%{prices: prices}, provider, model, day) do
    entries = Map.get(prices, {provider, model}, []) ++ Map.get(prices, {nil, model}, [])

    case Enum.filter(entries, &(is_nil(&1.from) or Date.compare(&1.from, day) != :gt)) do
      [] -> nil
      held -> Enum.max_by(held, &(&1.from && Date.to_gregorian_days(&1.from)))
    end
  end

  @doc """
  The calls and the cost of one organisation over the last `days:` UTC days, today included (default 30, never more than the rows are
  kept for): `total`, one line per agent definition (`agents`, a `nil` agent for calls outside one), one per day (`by_day`, newest
  first), and the provider and model of the calls with no price (`unpriced`).

  A line has `cost` (an amount, or `nil` when none of its calls is priced), `calls`, `priced`, `unpriced`, `uncounted` (no tokens
  reported), `simulated`, and the three token counts, which leave simulated calls out. `cache_write_input_tokens` is how many of the input
  tokens were written to the prompt cache, and `cache_write_unknown` how many priced calls do not say.

  `{:error, :not_recorded}`: the host stores no model calls. `{:error, :invalid_prices}`: the price table is not valid.
  `{:error, :unavailable}`: the rows could not be read.

  It answers for the `org_id` it is given and checks no actor: `Samen.AI.Agent.Health.costs/3` is the gated way in.
  """
  @spec rollup(String.t(), keyword()) :: {:ok, map()} | {:error, :not_recorded | :invalid_prices | :unavailable}
  def rollup(org_id, opts \\ []) when is_binary(org_id) do
    if Trace.store_configured?() do
      case table() do
        {:ok, table} -> read(org_id, table, opts)
        {:error, _why} -> {:error, :invalid_prices}
      end
    else
      {:error, :not_recorded}
    end
  end

  defp read(org_id, table, opts) do
    days = min(Keyword.get(opts, :days, @default_days), Trace.config!().retention_days)
    today = Keyword.get_lazy(opts, :today, &Date.utc_today/0)
    first = Date.add(today, 1 - days)
    groups = org_id |> groups(DateTime.new!(first, ~T[00:00:00])) |> Enum.map(&priced(&1, table))

    {:ok,
     %{
       currency: table.currency,
       days: days,
       from: first,
       to: today,
       total: line(groups),
       agents: groups |> lines(:agent) |> Enum.sort_by(&{is_nil(&1.agent), &1.agent}),
       by_day: groups |> lines(:day) |> Enum.sort_by(& &1.day, {:desc, Date}),
       unpriced: unpriced(groups)
     }}
  rescue
    e ->
      Samen.Observability.Failure.report(:ai_cost_rollup, org_id, e)
      {:error, :unavailable}
  end

  defp groups(org_id, since) do
    repo = AshPostgres.DataLayer.Info.repo(ModelCall, :read)

    from(m in ModelCall,
      where: m.org_id == ^org_id and m.inserted_at >= ^since,
      group_by: [m.provider, m.model, m.agent, m.simulated, selected_as(:day)],
      select: %{
        provider: m.provider,
        model: m.model,
        agent: m.agent,
        simulated?: m.simulated,
        day: selected_as(fragment("?::date", m.inserted_at), :day),
        calls: count(m.id),
        uncounted: filter(count(m.id), m.input_tokens + m.cached_input_tokens + m.output_tokens == 0),
        input_tokens: type(sum(m.input_tokens), :integer),
        cached_input_tokens: type(sum(m.cached_input_tokens), :integer),
        cache_write_input_tokens: type(coalesce(sum(m.cache_write_input_tokens), 0), :integer),
        cache_write_unknown: filter(count(m.id), is_nil(m.cache_write_input_tokens) and m.input_tokens > 0),
        output_tokens: type(sum(m.output_tokens), :integer)
      }
    )
    |> repo.all()
  end

  # A price changes only between days, so a whole group has one price.
  defp priced(%{simulated?: true} = group, _table) do
    none = Map.new([:uncounted, :priced, :unpriced, :input_tokens, :cached_input_tokens, :output_tokens, :cache_write_input_tokens, :cache_write_unknown], &{&1, 0})
    group |> Map.merge(none) |> Map.merge(%{cost: nil, simulated: group.calls})
  end

  defp priced(group, table) do
    counted = group.calls - group.uncounted
    entry = held(table, group.provider, group.model, group.day)
    # Whether a call says it matters only where the write has a price of its own.
    group = if entry && entry.cache_write, do: group, else: %{group | cache_write_unknown: 0}

    cond do
      entry == nil -> Map.merge(group, %{cost: nil, simulated: 0, priced: 0, unpriced: counted})
      counted == 0 -> Map.merge(group, %{cost: nil, simulated: 0, priced: 0, unpriced: 0})
      true -> Map.merge(group, %{cost: amount(entry, tokens(group)), simulated: 0, priced: counted, unpriced: 0})
    end
  end

  defp tokens(group), do: {group.input_tokens, group.cached_input_tokens, group.output_tokens, group.cache_write_input_tokens}

  defp lines(groups, key), do: groups |> Enum.group_by(&Map.fetch!(&1, key)) |> Enum.map(fn {value, own} -> own |> line() |> Map.put(key, value) end)

  defp line(groups) do
    counts =
      Map.new([:calls, :priced, :unpriced, :uncounted, :simulated, :input_tokens, :cached_input_tokens, :output_tokens, :cache_write_input_tokens, :cache_write_unknown], fn key ->
        {key, groups |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()}
      end)

    Map.put(counts, :cost, groups |> Enum.map(& &1.cost) |> Enum.reject(&is_nil/1) |> total())
  end

  defp total([]), do: nil
  defp total(costs), do: Enum.sum(costs)

  defp unpriced(groups) do
    groups
    |> Enum.filter(&(&1.unpriced > 0))
    |> Enum.group_by(&{&1.provider, &1.model}, & &1.unpriced)
    |> Enum.map(fn {{provider, model}, calls} -> %{provider: provider, model: model, calls: Enum.sum(calls)} end)
    |> Enum.sort_by(&{-&1.calls, &1.provider, &1.model})
  end

  @doc """
  An amount in words: four decimals and the currency (`"12.3400 USD"`), and `"less than 0.0001 USD"` for one that would read as 0.
  """
  @spec format(amount(), String.t() | nil) :: String.t()
  def format(amount, currency) when is_integer(amount) and amount >= 0 do
    number =
      if amount > 0 and amount < 100_000_000,
        do: "less than 0.0001",
        else: 1 |> Decimal.new(amount, -12) |> Decimal.round(4) |> Decimal.to_string(:normal)

    if currency, do: number <> " " <> currency, else: number
  end
end
