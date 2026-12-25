defmodule Mix.Tasks.Samen.Ai.Eval do
  @shortdoc "Runs a dataset through an AI feature and holds the score against its bar."

  @moduledoc """
  Runs a dataset through an AI feature of the app (`Samen.AI.Eval`, ADR-063) and ends with status 1 unless the run meets the bar of the dataset.

      mix samen.ai.eval priv/ai_evals/triage.json

  Without another flag the answers are the recorded ones in `priv/ai_evals/triage.answers.json`: no call leaves the machine and no key is
  needed, so it can run in CI. A case without a recorded answer has no score, and then the run is incomplete, which never meets a bar.

  ## A live run

      mix samen.ai.eval priv/ai_evals/triage.json --live
      mix samen.ai.eval priv/ai_evals/triage.json --live --max-cost 0.50 --record

  The first line only prints what the run may cost. The second asks the provider of the app and stores the answers. The run stops before a call
  that could pass `--max-cost`. It needs a provider with a key (`config :samen_core, Samen.AI, provider:`) and a price for the model
  (`config :samen_core, Samen.AI.Trace, prices:`).

  ## Options

    * `--model ID`: the model to ask instead of the one the feature or the app names.
    * `--prompt NAME` or `--prompt NAME@VERSION`: a prompt the organisation wrote, instead of the one the feature uses.
    * `--org ID --user ID`: act as this member, with the role they have. An agent, a prompt and a stored dataset need both.
    * `--dataset NAME` or `--dataset NAME@VERSION`: a dataset stored in the organisation (`Samen.AI.EvalDataset`) instead of a file. It has no
      file to stand beside, so `--answers` is needed unless the run is live without `--record`.
    * `--answers FILE`: where the recorded answers are.
    * `--stub`: answers from `config :samen_core, Samen.AI.Eval, stub: {module, config}`. It says whether the feature runs, not how good it is.
    * `--out FILE`: write the result as JSON, for `mix samen.ai.eval.compare`. It holds no input and no answer.
    * `--show-output`: print the answers of the cases that did not pass.
  """

  use Mix.Task

  alias Samen.AI.{Cost, EvalDataset}
  alias Samen.AI.Eval
  alias Samen.AI.Eval.{Dataset, Recorded}

  @switches [
    live: :boolean,
    max_cost: :string,
    record: :boolean,
    stub: :boolean,
    model: :string,
    prompt: :string,
    org: :string,
    user: :string,
    dataset: :string,
    answers: :string,
    out: :string,
    show_output: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, files} = Samen.Gen.Args.parse!("samen.ai.eval", argv, @switches, fn _ -> true end)
    check!(opts, files)
    max_cost = max_cost!(opts[:max_cost])
    Mix.Task.run("app.start")
    # A process the feature starts on its own does not see the lane of the eval: without a provider it cannot call one either.
    unless opts[:live], do: Application.put_env(:samen_core, Samen.AI, Keyword.drop(Application.get_env(:samen_core, Samen.AI, []), [:provider]))

    scope = scope!(opts)
    dataset = dataset!(opts, files, scope)
    answers = opts[:answers] || (files != [] && String.replace_suffix(hd(files), ".json", "") <> ".answers.json")
    run_opts = [model: opts[:model], prompt: reference(opts[:prompt])] ++ source!(opts, answers, max_cost)

    case Eval.run(dataset, scope, run_opts) do
      {:ok, done} -> finish(done, opts, answers)
      {:error, {:max_cost_needed, estimate}} -> estimate(estimate)
      {:error, why} when is_binary(why) -> stop!(why)
      {:error, reason} -> stop!("the eval could not run (#{inspect(reason)})")
    end
  end

  defp check!(opts, files) do
    cond do
      length(files) + length(Keyword.get_values(opts, :dataset)) != 1 -> stop!("name one dataset: a file, or --dataset NAME")
      opts[:live] && opts[:stub] -> stop!("--live and --stub exclude each other")
      !opts[:live] && (opts[:max_cost] || opts[:record]) -> stop!("--max-cost and --record are for a run with --live")
      opts[:record] && !opts[:max_cost] -> stop!("--record needs --max-cost: a run that sends nothing has nothing to record")
      (opts[:org] == nil) != (opts[:user] == nil) -> stop!("--org and --user go together")
      (opts[:dataset] || opts[:prompt]) && !opts[:org] -> stop!("--dataset and --prompt need --org and --user")
      opts[:dataset] && !opts[:answers] && !opts[:stub] && (!opts[:live] || opts[:record]) -> stop!("a stored dataset needs --answers FILE")
      true -> :ok
    end
  end

  # An amount such as 0.50, in 10^-12 of the currency.
  defp max_cost!(nil), do: nil

  defp max_cost!(text) do
    with {amount, ""} <- Decimal.parse(text), true <- Decimal.positive?(amount) and not Decimal.inf?(amount) and not Decimal.nan?(amount) do
      amount |> Decimal.mult(1_000_000_000_000) |> Decimal.round(0, :down) |> Decimal.to_integer()
    else
      _ -> stop!("--max-cost must be an amount above 0, such as 0.50")
    end
  end

  # Somebody without an organisation has no prompts, no records and no agent runs.
  defp scope!(opts) do
    if opts[:org] do
      case Samen.Identity.ActiveMember.resolve(opts[:user], opts[:org]) do
        {:ok, scope} -> scope
        {:error, _reason} -> stop!("--user is not an active member of --org")
      end
    else
      %Samen.Scope{actor: %{id: "eval", org_id: nil, role: :member, plane: :tenant}}
    end
  end

  defp dataset!(opts, files, scope) do
    result =
      case files do
        [file] ->
          Dataset.read(file)

        [] ->
          {name, version} = with name when is_binary(name) <- reference(opts[:dataset]), do: {name, :latest}
          with({:error, reason} <- EvalDataset.fetch(scope, name, version), do: {:error, if(reason == :not_found, do: "the organisation has no such dataset", else: "the dataset cannot be read")})
      end

    case result do
      {:ok, dataset} -> dataset
      {:error, why} -> stop!(why)
    end
  end

  defp reference(nil), do: nil

  defp reference(text) do
    case String.split(text, "@") do
      [name] ->
        name

      [name, version] ->
        case Integer.parse(version) do
          {version, ""} when version > 0 -> {name, version}
          _ -> stop!("#{text}: a version is a number, as in name@2")
        end

      _ ->
        stop!("#{text} is not a name or name@version")
    end
  end

  defp source!(opts, answers, max_cost) do
    cond do
      opts[:live] -> [live: true, max_cost: max_cost, record: opts[:record], add_to: if(opts[:record] && File.exists?(answers), do: file!(answers))]
      opts[:stub] -> [stub: Application.get_env(:samen_core, Eval, [])[:stub] || stop!("config :samen_core, Samen.AI.Eval, stub: names no provider")]
      true -> [recording: file!(answers)]
    end
  end

  defp file!(path) do
    case Recorded.read(path) do
      {:ok, file} -> file
      {:error, why} -> stop!(why)
    end
  end

  defp estimate(%{cost: cost, currency: currency, calls: calls}) do
    say("Nothing was sent. The run may cost up to about #{Cost.format(cost, currency)}#{if calls, do: " for #{calls} calls", else: ", if every agent run uses its whole budget"}.")
    say("Run it with --max-cost AMOUNT. It stops before a call that could pass the amount.")
  end

  defp finish(%{result: result, outputs: outputs, recording: recording}, opts, answers) do
    %{"dataset" => dataset} = result
    say("#{dataset["name"]} version #{dataset["version"]} (#{short(dataset["digest"])}) through #{result["feature"]}")
    say("#{mode(result["mode"])}: #{result["provider"]}, #{Enum.join(result["models"], ", ")}")
    for prompt <- result["prompts"], do: say("prompt #{prompt["name"]}#{if prompt["version"], do: " version #{prompt["version"]}"} (#{short(prompt["digest"])})")

    for one <- result["cases"] do
      scores = Enum.map_join(one["scores"], ", ", &"#{&1["scorer"]} #{&1["score"] || "no score"}")
      say("  #{String.pad_trailing(one["status"], 9)} #{one["id"]}  #{Enum.join(Enum.reject([one["reason"], scores], &(&1 in [nil, ""])), "; ")}")
      if opts[:show_output] && one["status"] != "passed" && outputs[one["id"]], do: say("            #{outputs[one["id"]]}")
    end

    with %{"amount" => amount, "currency" => currency} <- result["cost"], do: say("#{result["calls"]} calls, #{Cost.format(amount, currency)}")
    if result["schema_changed"], do: say("The tables of the app changed since the answers were recorded. A provider that is sent the catalogue would now be sent another one.")
    if result["not_recorded"] > 0, do: say("#{result["not_recorded"]} answers were not recorded: they failed, or look like personal data.")
    if recording, do: write!(answers, recording)
    if opts[:out], do: write!(opts[:out], result)

    case result["status"] do
      "passed" -> say("PASSED: #{result["score"]} of the cases, the bar is #{result["bar"]}")
      "failed" -> stop!("FAILED: #{result["score"]} of the cases passed, the bar is #{result["bar"]}")
      "incomplete" -> stop!("INCOMPLETE: a case has no score, so the run meets no bar")
    end
  end

  defp mode("recorded"), do: "Recorded answers"
  defp mode("stub"), do: "SIMULATED answers"
  defp mode("live"), do: "Live answers"

  defp write!(path, content) do
    File.write!(path, Jason.encode!(sorted(content), pretty: true) <> "\n")
    say("Wrote #{path}")
  end

  # The files are kept in a repository: the same content is the same text.
  defp sorted(%{} = map), do: map |> Enum.sort() |> Enum.map(fn {key, value} -> {key, sorted(value)} end) |> Jason.OrderedObject.new()
  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(leaf), do: leaf

  defp short(digest), do: String.slice(digest, 0, 12)
  defp say(line), do: Mix.shell().info(line)
  @spec stop!(String.t()) :: no_return()
  defp stop!(why), do: Mix.raise("mix samen.ai.eval: #{why}")
end
