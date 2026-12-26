defmodule Samen.AI.Eval do
  @moduledoc """
  Evals of an app's AI features (ADR-063): does the feature still answer well enough after its prompt, its model or the code changed?

  `run/3` sends each case of a dataset (`Samen.AI.Eval.Dataset`) through a feature (`Samen.AI.Eval.Feature`), scores the answers
  (`Samen.AI.Eval.Scorer`) and holds the share of passed cases against the bar of the dataset. `mix samen.ai.eval` is the same for CI.

  ## Who answers

    * `recording: file` (`Samen.AI.Eval.Recorded.read/1`): the stored answers of an earlier live run. No call leaves the machine.
    * `stub: {module, config}`: a provider that declares itself simulated. It says whether the feature runs, not whether it is good.
    * `live: true, max_cost: amount`: the provider of the app. Without `max_cost` nothing is sent and the answer is
      `{:error, {:max_cost_needed, estimate}}`. The amount is in 10^-12 of the currency (`Samen.AI.Cost`). A run stops before the call that
      could pass it. A provider without a key, a simulated one, and a model without a price are refused.

  The feature runs through the chokepoint with its masks and scrubs, in the scope the caller gives, in the lane of `Samen.AI.Eval.Lane`.

  ## A missing score is never a pass

  A case whose call failed, that has no recorded answer, that made no call the lane saw, or whose scorer gave no number is `"unscored"`, and
  one such case makes the run `"incomplete"`: it has no score and meets no bar. A model that refused, stopped short or used up its budget did
  answer, badly: that case has failed.

  ## The result

  `{:ok, %{result:, outputs:, recording:}}`. `result` is a map that can be written as JSON and holds no input and no answer. It names the
  dataset with version and digest, the feature, the provider, the models that answered, the prompts with version and digest, the mode, the
  score of each case, the tokens and the cost. `outputs` has the answers by case, for a person who looks into a failure. `recording` is the
  content of the file of answers, after a live run with `record: true`.
  """

  alias Samen.AI.{Chokepoint, Cost}
  alias Samen.AI.Agent.Breaker
  alias Samen.AI.Eval.{Dataset, Feature, Lane, Recorded, Scorer}

  @format 1

  @typedoc "What a live run may cost, guessed high: `calls` is nil for an agent, whose turns are not known before."
  @type estimate :: %{cost: Cost.amount(), currency: String.t() | nil, calls: pos_integer() | nil}

  @doc "Run `dataset` in `scope`. See the module documentation for the options; `model:` and `prompt:` replace the model and the prompt."
  @spec run(Dataset.t(), Samen.Scope.t(), keyword()) :: {:ok, %{result: map(), outputs: map(), recording: map() | nil}} | {:error, term()}
  def run(%Dataset{} = dataset, %Samen.Scope{} = scope, opts \\ []) do
    with :ok <- if(opts[:model] == nil or Samen.AI.Trace.model_identifier?(opts[:model]), do: :ok, else: {:error, "the model is not a model id"}),
         {:ok, feature} <- Feature.resolve(dataset.feature),
         :ok <- scorers(dataset),
         :ok <- fits(feature, dataset, scope, opts),
         {:ok, lane} <- lane(feature, dataset, scope, opts),
         :ok <- runs_left(feature, dataset, scope) do
      Lane.open(lane, fn -> run_cases(dataset, feature, scope, lane, opts) end)
    end
  end

  # The file was read under another configuration, perhaps: a scorer it names must exist now.
  defp scorers(dataset) do
    Enum.find_value(dataset.cases, :ok, fn one ->
      Enum.find_value(one["expect"], fn expectation -> with({:error, why} <- Scorer.check(expectation), do: {:error, "case #{one["id"]}: #{why}"}, else: (:ok -> nil)) end)
    end)
  end

  defp fits({:agent, _module}, dataset, scope, opts) do
    cond do
      opts[:prompt] != nil -> {:error, "an agent has its prompt in its definition; prompt: is for verbs and own features"}
      Enum.any?(dataset.cases, &(Map.get(&1, "params", %{}) != %{})) -> {:error, "an agent takes no params; write them into the input"}
      Samen.AI.scope_org_id(scope) == nil -> {:error, "an agent runs for a member of an organisation; name both"}
      true -> :ok
    end
  end

  defp fits(_feature, _dataset, scope, opts) do
    if opts[:prompt] != nil and Samen.AI.scope_org_id(scope) == nil, do: {:error, "a prompt belongs to an organisation; name one"}, else: :ok
  end

  # Every agent case is a run that counts towards the runs per hour. Reaching the limit would stop the agent for everybody.
  defp runs_left({:agent, _module}, dataset, scope) do
    case scope |> Samen.AI.scope_org_id() |> Breaker.runs_left() do
      {:ok, left} when left > length(dataset.cases) -> :ok
      {:ok, left} -> {:error, "the dataset needs #{length(dataset.cases)} agent runs and the organisation has #{max(left - 1, 0)} left in this hour"}
      {:error, :unavailable} -> {:error, "the agent runs of the last hour cannot be counted"}
    end
  end

  defp runs_left(_feature, _dataset, _scope), do: :ok

  # --- who answers ------------------------------------------------------------------------------

  defp lane(feature, dataset, scope, opts) do
    lane = %{model: opts[:model], prices: prices(), cap: opts[:max_cost]}

    case {opts[:live] == true, opts[:stub], opts[:recording]} do
      {true, nil, nil} -> live(lane, feature, dataset, scope, opts)
      {false, {module, %{}} = stub, nil} -> if Chokepoint.simulated_provider?(module), do: {:ok, Map.merge(lane, %{mode: :stub, provider: stub})}, else: {:error, "#{inspect(module)} is not a simulated provider"}
      {false, nil, %{} = file} -> {:ok, Map.merge(lane, %{mode: :recorded, provider: Recorded.provider(file)})}
      _none_or_several -> {:error, "name one of recording:, stub: and live: true"}
    end
  end

  defp live(lane, feature, dataset, scope, opts) do
    with {:ok, provider} <- live_provider(),
         {:ok, table} <- Cost.table() do
      lane = Map.merge(lane, %{mode: :live, provider: provider, prices: table})

      if is_integer(lane.cap) and lane.cap > 0 do
        {:ok, lane}
      else
        with {:ok, estimate} <- estimate(lane, feature, dataset, scope, opts), do: {:error, {:max_cost_needed, estimate}}
      end
    end
  end

  defp live_provider do
    case Application.get_env(:samen_core, Samen.AI, [])[:provider] do
      {module, %{} = config} ->
        cond do
          Chokepoint.simulated_provider?(module) -> {:error, "#{inspect(module)} is a simulated provider; a live run needs a real one"}
          not key?(module, config) -> {:error, "the provider #{inspect(module)} has no key"}
          true -> {:ok, {module, config}}
        end

      _none ->
        {:error, Samen.AI.configuration_hint()}
    end
  end

  # An adapter that says itself whether it is configured is asked; for another one a key that is there must not be blank.
  defp key?(module, config) do
    if function_exported?(module, :configured?, 1), do: module.configured?(config), else: not match?(%{api_key: key} when key in [nil, ""], config)
  end

  defp prices, do: with({:ok, table} <- Cost.table(), do: table, else: (_ -> %{currency: nil, prices: %{}}))

  # --- the estimate -----------------------------------------------------------------------------

  defp estimate(lane, {:agent, module}, dataset, _scope, _opts) do
    {provider, config} = lane.provider
    model = lane.model || Map.get(module.definition(), :model) || config[:model]

    with {:ok, budgets} <- Samen.AI.Agent.budgets(module),
         {:ok, cost} <- priced(lane, inspect(provider), model, {budgets[:max_input_tokens], budgets[:max_cached_input_tokens], budgets[:max_output_tokens]}) do
      {:ok, %{cost: cost * length(dataset.cases), currency: lane.prices.currency, calls: nil}}
    end
  end

  # The features run once against a provider that sends nothing, which measures what they would send.
  defp estimate(lane, feature, dataset, scope, opts) do
    {provider, config} = lane.provider
    measuring = %{lane | mode: :estimate, provider: {Samen.AI.Eval.Measure, Map.take(config, [:model, :max_tokens])}}

    calls =
      Lane.open(measuring, fn ->
        for one <- dataset.cases, do: guarded(fn -> Feature.run(feature, scope, one, opts) end)
        Lane.take().calls
      end)

    costs = for call <- calls, do: priced(lane, inspect(provider), call.asked, call.tokens)

    case Enum.find(costs, &match?({:error, _}, &1)) do
      nil when costs == [] -> {:error, "the feature made no model call"}
      nil -> {:ok, %{cost: costs |> Enum.map(&elem(&1, 1)) |> Enum.sum(), currency: lane.prices.currency, calls: length(costs)}}
      error -> error
    end
  end

  defp priced(lane, provider, model, tokens) do
    case Cost.ceiling(lane.prices, provider, model, Date.utc_today(), tokens) do
      {:ok, cost} -> {:ok, cost}
      :unpriced -> {:error, "the model #{model || "(none named; use --model)"} of #{provider} has no price in config :samen_core, Samen.AI.Trace, so its cost cannot be bounded"}
    end
  end

  # --- the cases --------------------------------------------------------------------------------

  defp run_cases(dataset, feature, scope, lane, opts) do
    done = Enum.map(dataset.cases, &run_case(&1, feature, scope, opts))
    calls = Enum.flat_map(done, & &1.calls)

    with {:ok, recording, left_out} <- recording(lane, calls, opts) do
      {:ok, %{result: result(dataset, lane, done, calls, left_out), outputs: Map.new(done, &{&1.id, &1.text}), recording: recording}}
    end
  end

  defp run_case(one, feature, scope, opts) do
    answer = guarded(fn -> Feature.run(feature, scope, one, opts) end)
    %{calls: calls, prompts: prompts} = Lane.take()
    missing = Enum.find_value(calls, &(&1.error not in [nil | Lane.model_ends()] && &1.error))

    {status, reason, scores} =
      cond do
        missing != nil -> {"unscored", missing, []}
        calls == [] -> {"unscored", :no_model_call_seen, []}
        true -> scored(answer, one["expect"])
      end

    text = with {:ok, %{text: text}} <- answer, do: text, else: (_ -> nil)
    %{id: one["id"], calls: calls, prompts: prompts, text: text, case: %{"id" => one["id"], "status" => status, "reason" => reason && kind(reason), "scores" => scores}}
  end

  defp guarded(fun) do
    fun.()
  rescue
    e ->
      Samen.Observability.Failure.report(:ai_eval_case, nil, e)
      {:error, :feature_failed}
  end

  defp scored({:failed, reason}, _expect), do: {"failed", reason, []}
  defp scored({:error, reason}, _expect), do: {"unscored", reason, []}

  defp scored({:ok, output}, expect) do
    scores = Enum.map(expect, &{&1, Scorer.score(output, &1)})
    rows = for {expectation, score} <- scores, do: %{"scorer" => expectation["scorer"], "score" => with({:ok, score} <- score, do: score, else: (_ -> nil))}

    cond do
      missing = Enum.find_value(scores, fn {_, score} -> with({:error, reason} <- score, do: reason, else: (_ -> nil)) end) -> {"unscored", missing, rows}
      Enum.all?(scores, fn {expectation, {:ok, score}} -> score >= Map.get(expectation, "min", 1) end) -> {"passed", nil, rows}
      true -> {"failed", nil, rows}
    end
  end

  # A reason is named, never quoted: an error may hold what was sent.
  defp kind(reason) when is_atom(reason), do: to_string(reason)
  defp kind(_other), do: "error"

  defp recording(%{mode: :live} = lane, calls, opts) do
    if opts[:record], do: Recorded.add(opts[:add_to], lane.provider, calls), else: {:ok, nil, 0}
  end

  defp recording(_lane, _calls, _opts), do: {:ok, nil, 0}

  defp result(dataset, lane, done, calls, left_out) do
    cases = Enum.map(done, & &1.case)
    count = fn status -> Enum.count(cases, &(&1["status"] == status)) end
    score = if count.("unscored") == 0, do: Float.round(count.("passed") / length(cases), 4)

    %{
      "format" => @format,
      "status" => if(score == nil, do: "incomplete", else: if(count.("passed") / length(cases) >= dataset.bar, do: "passed", else: "failed")),
      "score" => score,
      "bar" => dataset.bar,
      "dataset" => %{"name" => dataset.name, "version" => dataset.version, "digest" => dataset.digest},
      "feature" => dataset.feature,
      "mode" => to_string(lane.mode),
      "provider" => provider_name(lane),
      "models" => names(calls, & &1.model),
      "prompts" => done |> Enum.flat_map(& &1.prompts) |> Enum.uniq() |> Enum.sort_by(&{&1["name"], &1["version"]}),
      # What was sent, all calls together: two runs with the same digest asked the same questions, whatever the model.
      "sent" => calls |> Enum.map(& &1.sent) |> Dataset.digest(),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "cases" => cases,
      "calls" => length(calls),
      "tokens" => for({name, at} <- [{"input", 0}, {"cached_input", 1}, {"output", 2}], into: %{}, do: {name, calls |> Enum.map(&elem(&1.tokens, at)) |> Enum.sum()}),
      "cost" => cost(lane, calls),
      "not_recorded" => left_out,
      "schema_changed" => Enum.any?(calls, &(Map.get(&1, :recorded_schema, &1.schema) != &1.schema))
    }
  end

  defp provider_name(%{provider: {Recorded, %{provider: name}}}), do: name
  defp provider_name(%{provider: {module, _config}}), do: inspect(module)

  defp names(calls, fun), do: calls |> Enum.map(fun) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

  # No amount when a call has none, rather than one that is too low. A stub costs nothing and says nothing.
  defp cost(%{mode: :stub}, _calls), do: nil

  defp cost(lane, calls) do
    costs = Enum.map(calls, & &1.cost)
    if costs != [] and Enum.all?(costs), do: %{"amount" => Enum.sum(costs), "currency" => lane.prices.currency}
  end

  # --- comparison -------------------------------------------------------------------------------

  @doc """
  What changed from one result to another: the cases that got worse and better, the scores, the costs, and `differs`, the names of what was
  not the same (`provider`, `models`, `prompts`, `sent`). Two results compare only when both are complete, neither is of a stub, and
  the feature and the digest of the dataset are the same; otherwise `{:error, sentence}`.
  """
  @spec compare(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def compare(old, new) do
    cond do
      not (result?(old) and result?(new)) -> {:error, "one of the two is not a result of an eval"}
      old["feature"] != new["feature"] -> {:error, "the results are of two features, #{old["feature"]} and #{new["feature"]}"}
      old["dataset"]["digest"] != new["dataset"]["digest"] -> {:error, "the results are of two datasets, #{label(old)} and #{label(new)}, with different cases"}
      "stub" in [old["mode"], new["mode"]] -> {:error, "a run with a stub says nothing about a model"}
      "incomplete" in [old["status"], new["status"]] -> {:error, "a run is incomplete: it has cases without a score"}
      true -> {:ok, difference(old, new)}
    end
  end

  defp result?(%{"format" => @format, "feature" => _, "dataset" => %{"digest" => _}, "mode" => _, "status" => _, "cases" => cases}), do: is_list(cases)
  defp result?(_other), do: false
  defp label(result), do: "#{result["dataset"]["name"]} #{result["dataset"]["version"]}"

  defp difference(old, new) do
    passed = fn result -> for %{"status" => "passed", "id" => id} <- result["cases"], do: id end

    %{
      worse: passed.(old) -- passed.(new),
      better: passed.(new) -- passed.(old),
      score: {old["score"], new["score"]},
      cost: {old["cost"], new["cost"]},
      differs: Enum.filter(~w(provider models prompts sent), &(old[&1] != new[&1]))
    }
  end
end
