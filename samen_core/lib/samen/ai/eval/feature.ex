defmodule Samen.AI.Eval.Feature do
  @moduledoc """
  What a dataset can name under `feature` (ADR-063 §2), a closed list:

    * a verb of `Samen.AI.Verbs`: `summarize`, `extract`, `classify`, `generate`, `recommend`, `analyze`;
    * a name the app lists, for a module with this behaviour or for an agent (`use Samen.AI.Agent`):

          config :samen_core, Samen.AI.Eval,
            features: %{"support.reply" => MyApp.Evals.SupportReply, "freight.triage" => MyApp.TriageAgent}

  `run/3` gets the scope, the input of the case and `params:`, `prompt:` (the prompt the run names, or nil), and answers the text of the
  feature. It calls the same function of the app a person's click calls. It runs once for each case, so it must not send or change anything.
  """

  alias Samen.AI.Agent.Turn
  alias Samen.AI.Eval.Lane
  alias Samen.AI.{ToolSurface, Verbs}

  require Ash.Query

  @type t :: {:verb, atom()} | {:own, module()} | {:agent, module()}

  @callback run(Samen.Scope.t(), input :: String.t(), opts :: keyword()) :: {:ok, String.t() | Samen.AI.Completion.t()} | {:error, term()}

  @doc "The feature of a name, or a sentence."
  @spec resolve(String.t()) :: {:ok, t()} | {:error, String.t()}
  def resolve(name) do
    case {Enum.find(Verbs.verbs(), &(to_string(&1) == name)), Map.get(own(), name)} do
      {nil, nil} -> {:error, "this app has no AI feature named #{name}; it has #{Enum.join(names(), ", ")}"}
      {nil, module} -> of_module(name, module)
      {verb, _own} -> {:ok, {:verb, verb}}
    end
  end

  defp own, do: :samen_core |> Application.get_env(Samen.AI.Eval, []) |> Keyword.get(:features, %{})
  defp names, do: Enum.map(Verbs.verbs(), &to_string/1) ++ Enum.sort(Map.keys(own()))

  defp of_module(name, module) do
    cond do
      not Code.ensure_loaded?(module) -> {:error, "the module of the feature #{name} does not exist"}
      function_exported?(module, :definition, 0) -> agent(name, module)
      function_exported?(module, :run, 3) -> {:ok, {:own, module}}
      true -> {:error, "the module of the feature #{name} has no run/3 and is no agent"}
    end
  end

  # An agent with a tool that is not for evals is refused before a case runs, and by the name of the tool.
  defp agent(name, module) do
    case Enum.reject(module.definition().tools, &ToolSurface.on_surface?(:ci_eval, &1)) do
      [] -> {:ok, {:agent, module}}
      [tool | _] -> {:error, "the agent #{name} has the tool #{tool}, which is not for evals (its tool_surfaces/0 does not name :ci_eval)"}
    end
  end

  @doc false
  # `{:ok, %{text:, tools:}}`, `{:failed, reason}` when the model did not answer the task, `{:error, reason}` when no answer is known.
  def run({:verb, verb}, scope, one, opts), do: verb |> Verbs.run(scope, one["input"], prompt(opts) ++ [params: params(one)]) |> output(nil)
  def run({:own, module}, scope, one, opts), do: scope |> module.run(one["input"], params: params(one), prompt: opts[:prompt]) |> output(nil)

  def run({:agent, module}, scope, one, _opts) do
    definition = module.definition()
    Lane.note_prompt(definition.name, nil, definition.goal_prompt)

    case Samen.AI.Agent.run(module, scope, one["input"], origin: "eval") do
      {:ok, %{answer: answer, run: run}} -> output({:ok, answer}, tools(run))
      {:error, reason, _run} -> output({:error, reason}, nil)
      {:error, reason} -> output({:error, reason}, nil)
    end
  end

  defp params(one), do: Map.get(one, "params", %{})
  defp prompt(opts), do: if(opts[:prompt], do: [prompt: opts[:prompt]], else: [])

  defp output({:ok, %{text: text}}, tools) when is_binary(text), do: {:ok, %{text: text, tools: tools}}
  defp output({:ok, text}, tools) when is_binary(text), do: {:ok, %{text: text, tools: tools}}
  defp output({:ok, _other}, _tools), do: {:error, :no_text}
  defp output({:error, reason}, _tools) when reason in [:budget_exhausted, :context_exhausted], do: {:failed, reason}
  defp output({:error, reason}, _tools), do: if(reason in Lane.model_ends(), do: {:failed, reason}, else: {:error, reason})

  defp tools(run) do
    Turn
    |> Ash.Query.filter(run_id == ^run.id and not is_nil(tool_kind) and is_nil(error_kind))
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.tool_kind)
    |> Enum.uniq()
  end
end
