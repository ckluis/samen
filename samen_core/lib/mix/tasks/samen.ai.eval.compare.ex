defmodule Mix.Tasks.Samen.Ai.Eval.Compare do
  @shortdoc "Compares two results of mix samen.ai.eval."

  @moduledoc """
  Says what changed between two results that `mix samen.ai.eval --out` wrote: which cases got worse and better, the scores, the costs, and
  whether the model, the prompt or something else differs (`Samen.AI.Eval.compare/2`).

      mix samen.ai.eval.compare before.json after.json
      mix samen.ai.eval.compare before.json after.json --no-worse

  With `--no-worse` it ends with status 1 when a case that passed before does not pass now. It always does so when the two cannot be compared:
  other cases, another feature, a run that is incomplete, or a stub.
  """

  use Mix.Task

  alias Samen.AI.Cost
  alias Samen.AI.Eval

  @impl Mix.Task
  def run(argv) do
    {opts, files} = Samen.Gen.Args.parse!("samen.ai.eval.compare", argv, [no_worse: :boolean], fn _ -> true end)

    with [old, new] <- files,
         {:ok, change} <- Eval.compare(read!(old), read!(new)) do
      report(change, opts)
    else
      {:error, why} -> stop!(why)
      _not_two -> stop!("name two results")
    end
  end

  defp report(change, opts) do
    {before, now} = change.score
    say("score #{before} -> #{now}")
    with {%{"amount" => old, "currency" => was}, %{"amount" => new, "currency" => is}} <- change.cost, do: say("cost #{Cost.format(old, was)} -> #{Cost.format(new, is)}")
    say("differs: #{if change.differs == [], do: "nothing that was recorded", else: Enum.map_join(change.differs, ", ", &differs/1)}")
    for id <- change.worse, do: say("  worse   #{id}")
    for id <- change.better, do: say("  better  #{id}")
    if opts[:no_worse] && change.worse != [], do: stop!("#{length(change.worse)} cases passed before and do not pass now")
  end

  defp differs("provider"), do: "the provider"
  defp differs("models"), do: "the model"
  defp differs("prompts"), do: "the prompt"
  defp differs("sent"), do: "what was sent"

  defp read!(path) do
    with {:ok, text} <- File.read(path), {:ok, result} <- Jason.decode(text) do
      result
    else
      _ -> stop!("#{path} is not a result of an eval")
    end
  end

  defp say(line), do: Mix.shell().info(line)
  @spec stop!(String.t()) :: no_return()
  defp stop!(why), do: Mix.raise("mix samen.ai.eval.compare: #{why}")
end
