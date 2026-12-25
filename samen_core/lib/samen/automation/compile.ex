defmodule Samen.Automation.ActionStep do
  @moduledoc false
  # One Reactor step = one automation action (ADR-039 §5.1). Resolves the bounded
  # `kind` to its `Samen.Automation.Action` module and invokes `run/2`. A returned
  # `{:error, kind}` becomes a Reactor step error → whole-run compensation (undo of
  # completed steps in reverse) → the run finalizes `:failed`. An action **failure
  # never crashes the engine** — it is a value, not a raise. Even a raising action is
  # caught by Reactor and turned into a step error.
  #
  # ## The order of undo
  #
  # Reactor says when finished steps are undone; which one is next is decided here. Reactor starts with the step that ran
  # first. An action may build on what the one before it made, so the engine undoes the action that ran LAST first:
  # each finished action goes on a stack, and each undo Reactor asks for takes the top one. A run executes in one process
  # (`Samen.Automation.Recorder`), so the stack is the process's own; `with_undo_stack/1` gives every run an empty one.
  use Reactor.Step

  alias Samen.Automation.Action

  @finished :samen_automation_finished_actions

  @doc false
  def with_undo_stack(fun) do
    outer = Process.put(@finished, [])

    try do
      fun.()
    after
      if outer, do: Process.put(@finished, outer), else: Process.delete(@finished)
    end
  end

  @impl true
  def run(arguments, _context, _options) do
    with {:ok, outcome} <- run_action(arguments) do
      Process.put(@finished, [{outcome, arguments} | Process.get(@finished, [])])
      {:ok, outcome}
    end
  end

  defp run_action(arguments) do
    action = arguments[:action] || %{}
    ctx = arguments[:ctx]
    index = arguments[:index] || 0
    kind = action["kind"] || action[:kind]

    case Action.module_for(to_string(kind)) do
      nil ->
        {:error, %{index: index, kind: kind, status: :failed, error_kind: :unknown_action_kind}}

      module ->
        try do
          case Action.in_use?(module) && module.run(config(action), %{ctx | action_index: index}) do
            false ->
              {:error, %{index: index, kind: kind, status: :failed, error_kind: :suite_off}}

            {:ok, meta} ->
              {:ok, %{index: index, kind: kind, status: :succeeded, meta: bounded(meta)}}

            {:error, error_kind} ->
              {:error, %{index: index, kind: kind, status: :failed, error_kind: error_kind}}
          end
        rescue
          e ->
            {:error,
             %{index: index, kind: kind, status: :failed, error_kind: :raised,
               detail: Exception.message(e)}}
        end
    end
  end

  @impl true
  def undo(value, arguments, _context, _options) do
    case Process.get(@finished, []) do
      [{last_value, last_arguments} | earlier] ->
        Process.put(@finished, earlier)
        undo_action(last_value, last_arguments)

      [] ->
        undo_action(value, arguments)
    end
  end

  defp undo_action(value, arguments) do
    action = arguments[:action] || %{}
    ctx = arguments[:ctx]
    kind = action["kind"] || action[:kind]
    meta = Map.get(value || %{}, :meta, %{})

    case Action.module_for(to_string(kind)) do
      module when is_atom(module) and not is_nil(module) ->
        if function_exported?(module, :undo, 3) do
          case module.undo(config(action), meta, ctx) do
            {:error, _reason} -> compensation_failed(arguments, action, kind)
            _ok -> :ok
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Samen.Observability.Failure.report_write(:compile_undo, ctx_of(arguments), e)
      compensation_failed(arguments, arguments[:action] || %{}, nil)
  end

  # Reactor's `undo/4` contract: `{:error, reason}` is wrapped in an `UndoStepError`, stacked with the run's own
  # errors, the remaining steps are STILL undone, and the run returns the combined error. The reason is a BOUNDED
  # outcome (never the action's error, which may carry free text), so `Engine` stamps it into the Run's outcome:
  # the created record that was left behind is on the run, not only in a log line.
  defp compensation_failed(arguments, action, kind) do
    kind = kind || action["kind"] || action[:kind]

    {:error,
     %{
       index: arguments[:index] || 0,
       kind: kind && to_string(kind),
       status: :compensation_failed,
       error_kind: :write_failed
     }}
  end

  defp ctx_of(arguments), do: arguments[:ctx]

  # The action's own config keys, minus the routing key.
  defp config(action) do
    action
    |> Map.drop(["kind", :kind, "index", :index])
  end

  # Run outcome meta must stay bounded (ids/enums only — ADR-039 §5.1). Drop any
  # freeform/detail keys before they could land in a Run outcome (T42).
  defp bounded(meta) when is_map(meta), do: Map.drop(meta, [:detail, "detail"])
  defp bounded(_), do: %{}
end

defmodule Samen.Automation.Compile do
  @moduledoc false
  # Workflow → runtime `Reactor` (ADR-039 §3.3, §5; ADR-037 §5.7 Reactor ADOPT). The
  # execution layer is a runtime-built reactor — no hand-built DAG executor. Each action
  # config becomes one `Samen.Automation.ActionStep`, chained sequentially (step *i*
  # depends on step *i-1*'s result), so ordering + reverse-order compensation are the
  # reactor's job. T39 ships this with the single `notify` action; T40 adds the other
  # seven — the compile path never changes, they just register more `kind`s.
  #
  # `run/2` returns `{:ok, outcomes}` where `outcomes` is the ordered per-action outcome
  # list (bounded — `%{index, kind, status, duration_ms, ...}`), or `{:error, reason}`
  # when an action failed (completed steps are compensated first; `reason` is whatever
  # shape Reactor's own step-error propagation produces — callers must not assume a
  # fixed shape, see `Samen.Automation.Engine`'s defensive extraction).
  #
  # `Samen.Automation.Recorder` (ADR-039 §8.1) is attached as a Reactor middleware on
  # every built reactor — it stamps each action step's `duration_ms` onto its outcome
  # without any action module knowing a log exists (T42).

  alias Reactor.Argument
  alias Samen.Automation.{ActionStep, Condition, Context}

  @doc """
  Build + run the reactor for a workflow's actions against a fire-time context.

  `actions` is the raw jsonb action list (validated at write time); `ctx` is a
  `Samen.Automation.Context`. An empty action list succeeds vacuously.
  """
  @spec run([map()] | nil, Context.t()) ::
          {:ok, [map()]} | {:error, term()}
  def run(actions, %Context{} = ctx) do
    actions = normalize(actions)

    if actions == [] do
      {:ok, []}
    else
      case build(actions, ctx) do
        {:ok, reactor} ->
          case ActionStep.with_undo_stack(fn -> Reactor.run(reactor, %{}, %{}, async?: false) end) do
            {:ok, outcomes} -> {:ok, List.wrap(outcomes)}
            {:error, reason} -> {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Raw jsonb → a list of action maps that at least carry a bounded string kind.
  defp normalize(nil), do: []

  defp normalize(actions) when is_list(actions) do
    actions
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn a ->
      kind = a["kind"] || a[:kind]
      Map.put(a, "kind", to_string(kind))
    end)
    |> Enum.reject(fn a -> a["kind"] in [nil, ""] end)
  end

  defp normalize(_), do: []

  defp build(actions, ctx) do
    reactor =
      case Reactor.Builder.add_middleware(Reactor.Builder.new(), Samen.Automation.Recorder) do
        {:ok, r} -> r
        {:error, _reason} -> Reactor.Builder.new()
      end

    result =
      actions
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, reactor, nil}, fn {action, i}, {:ok, r, prev} ->
        name = :"action_#{i}"

        args = [
          Argument.from_value(:action, Map.put(action, "index", i)),
          Argument.from_value(:index, i),
          Argument.from_value(:ctx, ctx)
        ]

        args = if prev, do: [Argument.from_result(:_prev, prev) | args], else: args

        case Reactor.Builder.add_step(r, name, Samen.Automation.ActionStep, args, async?: false) do
          {:ok, r} -> {:cont, {:ok, r, name}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, r, last} <- result,
         {:ok, r} <- collect_return(r, actions, last) do
      {:ok, r}
    end
  end

  # Return the ordered outcome list. We add a terminal aggregation step that depends
  # on every action step so the reactor's return is the full outcome list in order.
  defp collect_return(reactor, actions, _last) do
    names = for {_a, i} <- Enum.with_index(actions), do: :"action_#{i}"

    args = for n <- names, do: Argument.from_result(n, n)

    with {:ok, reactor} <-
           Reactor.Builder.add_step(reactor, :_outcomes, Samen.Automation.CollectStep, args,
             async?: false
           ),
         {:ok, reactor} <- Reactor.Builder.return(reactor, :_outcomes) do
      {:ok, reactor}
    end
  end

  # Unused helper kept for symmetry with the Condition gate (callers pre-gate).
  @doc false
  def valid_conditions?(conditions), do: Condition.valid?(conditions)
end

defmodule Samen.Automation.CollectStep do
  @moduledoc false
  # Terminal Reactor step that aggregates the per-action outcomes into the ordered
  # list the run records (ADR-039 §5.1 outcome shape). Every action step feeds in as a
  # named argument (`action_0`, `action_1`, …); this step sorts them by index.
  use Reactor.Step

  @impl true
  def run(arguments, _context, _options) do
    outcomes =
      arguments
      |> Enum.filter(fn {k, _v} ->
        k |> Atom.to_string() |> String.starts_with?("action_")
      end)
      |> Enum.map(fn {_k, v} -> v end)
      |> Enum.sort_by(& &1[:index])

    {:ok, outcomes}
  end
end
