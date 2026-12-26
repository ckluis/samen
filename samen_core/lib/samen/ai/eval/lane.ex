defmodule Samen.AI.Eval.Lane do
  @moduledoc """
  What holds for every model call while an eval runs (ADR-063 §4). `Samen.AI.Eval` opens the lane around its cases; it belongs to the
  process, and to the tasks that process starts. While it is open:

    * `Samen.AI.provider_for/2` answers the provider of the eval, whatever the feature or the app's configuration names, and `--model`
      replaces the model a feature asks for;
    * `Samen.AI.ToolSurface.resolve/2` lets an agent use a tool only when it is on `:ci_eval` as well as on the surface the agent runs on;
    * the chokepoint resolves protected fields masked: a reveal grant does not count;
    * an embedding is made by a simulated embedder or not at all;
    * a live call that could pass the cost cap is not sent;
    * each call is noted: who answered, the tokens, and a digest of what was sent, never the text.

  Each of these narrows what a call may do. Outside an eval every function here answers `nil`, `false` or its input.

  A process started with a bare `spawn` does not see the lane. A case in which the lane saw no call has no score, so such a feature cannot
  pass unseen, and `mix samen.ai.eval` takes the app's provider away for its whole VM unless the run is live.
  """

  alias Samen.AI.{Chokepoint, Completion, Cost}
  alias Samen.AI.Eval.Dataset

  @key {__MODULE__, :lane}
  # How a call ends because of what the model did. Any other error is a call that is missing.
  @model_ends [:refused, :truncated, :context_overflow, :unexpected_stop]
  @default_max_output 4096

  @doc "The errors that are an answer of the model, and so a failed case rather than a missing score."
  @spec model_ends() :: [atom()]
  def model_ends, do: @model_ends

  @doc false
  # `attrs`: `mode` (`:recorded | :stub | :live | :estimate`), `provider` (`{module, config}`), `model`, `cap` (an amount or nil), `prices`
  # (a `Samen.AI.Cost` table). Only `Samen.AI.Eval` opens a lane.
  @spec open(map(), (-> result)) :: result when result: term()
  def open(attrs, fun) when is_function(fun, 0) do
    {:ok, log} = Agent.start_link(fn -> %{calls: [], prompts: [], spent: 0, capped: false} end)
    Process.put(@key, Map.put(attrs, :log, log))

    try do
      fun.()
    after
      Process.delete(@key)
      Agent.stop(log)
    end
  end

  @doc "Whether this process runs in an eval."
  @spec open?() :: boolean()
  def open?, do: current() != nil

  @doc "The provider of the eval, or `nil` outside one."
  @spec provider() :: {module(), map()} | nil
  def provider, do: with(%{provider: provider} <- current(), do: provider)

  @doc "`opts` with the model of the eval, when it names one."
  @spec put_model(keyword()) :: keyword()
  def put_model(opts) do
    case current() do
      %{model: model} when is_binary(model) -> Keyword.put(opts, :model, model)
      _ -> opts
    end
  end

  @doc "Note the prompt a feature uses: its name, its version (`nil` for one that ships with the code) and a digest of its text."
  @spec note_prompt(String.t(), pos_integer() | nil, String.t()) :: :ok
  def note_prompt(name, version, body) do
    with %{log: log} <- current() do
      prompt = %{"name" => to_string(name), "version" => version, "digest" => Dataset.digest(body)}
      Agent.update(log, &%{&1 | prompts: Enum.uniq([prompt | &1.prompts])})
    end

    :ok
  end

  @doc false
  # The chokepoint's one dispatch. `fun` is the call; it runs unless the lane refuses it.
  def around(kind, provider, payload, config, fun) do
    case current() do
      nil -> fun.()
      lane when kind == :complete -> complete(lane, provider, payload, config, fun)
      _lane -> if Chokepoint.simulated_provider?(provider), do: fun.(), else: {:error, :eval_embeds_simulated_only}
    end
  end

  defp complete(lane, provider, payload, config, fun) do
    asked = asked_model(payload, config)
    most = estimate(payload, config)
    entry = %{key: key(payload, asked), sent: key(payload, nil), asked: asked, model: asked, schema: Dataset.digest(payload.grounding), provider: inspect(provider)}

    case reserve(lane, entry, most) do
      {:ok, reserved} ->
        result = fun.()
        note(lane, Map.merge(entry, answered(result, asked)), most, reserved)
        result

      {:error, reason} ->
        note(lane, Map.merge(entry, %{error: reason, tokens: {0, 0, 0}, answer: nil}), most, 0)
        {:error, reason}
    end
  end

  # The most this call can cost is set aside before it is sent, so calls at the same time cannot pass the cap together.
  defp reserve(%{mode: :live} = lane, entry, most) do
    case Cost.ceiling(lane.prices, entry.provider, entry.model, Date.utc_today(), most) do
      :unpriced -> {:error, :eval_model_has_no_price}
      {:ok, cost} -> Agent.get_and_update(lane.log, &set_aside(&1, cost, lane.cap))
    end
  end

  defp reserve(_lane, _entry, _most), do: {:ok, 0}

  # After one call that did not fit, no smaller one is sent either: the run cannot be complete any more.
  defp set_aside(%{capped: capped, spent: spent} = log, cost, cap) when capped or spent + cost > cap, do: {{:error, :eval_cost_cap}, %{log | capped: true}}
  defp set_aside(log, cost, _cap), do: {{:ok, cost}, %{log | spent: log.spent + cost}}

  defp note(lane, entry, most, reserved) do
    entry = if lane.mode == :estimate, do: %{entry | tokens: most}, else: entry
    cost = if entry.tokens == {0, 0, 0}, do: nil, else: with({:ok, cost} <- price(lane, entry, entry.tokens), do: cost, else: (:unpriced -> nil))
    # A call without a token count may have cost what was set aside for it.
    Agent.update(lane.log, &%{&1 | calls: [Map.put(entry, :cost, cost) | &1.calls], spent: &1.spent - reserved + (cost || reserved)})
  end

  defp price(lane, entry, tokens), do: Cost.price(lane.prices, entry.provider, entry.model, Map.get(entry, :day, Date.utc_today()), tokens)

  defp answered({:ok, %Completion{} = completion}, asked) do
    recorded = Map.take(completion.meta, [:eval_provider, :eval_day, :eval_schema])

    %{error: nil, tokens: tokens(completion.usage), model: completion.model || asked, answer: %{text: completion.text, tool_calls: completion.tool_calls}}
    |> replayed(recorded)
  end

  defp answered({:error, reason, usage}, _asked), do: %{error: reason, tokens: tokens(usage), answer: nil}
  defp answered({:error, reason}, _asked), do: %{error: reason, tokens: {0, 0, 0}, answer: nil}

  defp replayed(entry, %{eval_provider: provider, eval_day: day, eval_schema: schema}), do: Map.merge(entry, %{provider: provider, day: day, recorded_schema: schema})
  defp replayed(entry, _live), do: entry

  # With the part of the input that was written to the cache, where the provider says it.
  defp tokens(%{} = usage) do
    counts = {count(usage, :input_tokens), count(usage, :cached_input_tokens), count(usage, :output_tokens)}
    written = min(count(usage, :cache_write_input_tokens), elem(counts, 0))
    if written > 0, do: Tuple.insert_at(counts, 3, written), else: counts
  end

  defp tokens(_other), do: {0, 0, 0}
  defp count(usage, key), do: with(n when is_integer(n) and n >= 0 <- Map.get(usage, key), do: n, else: (_ -> 0))

  @doc false
  # The digest a recorded answer is found by: all that is sent, and the model asked. The catalogue text under `grounding` is left out: it
  # changes with every table, and whether it changed since the recording is reported beside the result.
  def key(payload, model) do
    Dataset.digest([payload.segments, payload.system, payload.turns, payload.tools, model])
  end

  defp asked_model(payload, config), do: with(%{model: model} when is_binary(model) <- payload.meta, do: model, else: (_ -> Map.get(config, :model)))

  # What a call can use, guessed high: two bytes a token (most text has three to four), and as much output as the adapter allows.
  defp estimate(payload, config) do
    sent = if payload.turns == [], do: payload.segments, else: payload.turns
    bytes = byte_size(Jason.encode!([payload.system, payload.tools, sent]))
    {div(bytes, 2) + 1, 0, Map.get(config, :max_tokens, @default_max_output)}
  end

  @doc false
  # What was noted since the last call of `take/0`, oldest first, and what the run has spent.
  def take do
    %{log: log} = current()
    noted = Agent.get_and_update(log, &{&1, %{&1 | calls: [], prompts: []}})
    %{noted | calls: Enum.reverse(noted.calls), prompts: Enum.reverse(noted.prompts)}
  end

  # The lane of this process, or of one that started it as a task.
  defp current do
    Process.get(@key) || Enum.find_value(Process.get(:"$callers", []) ++ Process.get(:"$ancestors", []), &of/1)
  end

  defp of(pid) when is_pid(pid) and node(pid) == node() do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary), {@key, lane} <- List.keyfind(dictionary, @key, 0), do: lane, else: (_ -> nil)
  end

  defp of(_other), do: nil
end
