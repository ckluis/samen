defmodule Samen.Automation.Steps do
  @moduledoc """
  The step form of a workflow (ADR-061 §2): an ordered list of steps, each with the outcomes it can have and where each
  outcome leads.

      %{
        "key" => "s1",
        "kind" => "actions",
        "title" => "Tell the owner",
        "config" => %{"actions" => [%{"kind" => "notify", "recipient" => "owner"}]},
        "outcomes" => [%{"key" => "ok", "label" => nil, "to" => "end"}, %{"key" => "failed", "label" => nil, "to" => "end_failed"}]
      }

  A run starts at the first step. `to` is the key of a step, `"end"` or `"end_failed"`. The four kinds:

  | Kind | `config` | Outcomes |
  |---|---|---|
  | `actions` | `actions`: action configurations, run in order | `ok`, `failed` |
  | `condition` | `conditions`: condition maps, all must match | `true`, `false` |
  | `wait` | `mode` `for` with `minutes`, `until` with `attribute`, or `event` with `event` and `timeout_minutes` | `done`, and `timeout` for an event |
  | `person` | `role` or `user_id`, and `timeout_minutes` when it has a `timeout` | 1 to 6 choices, and at most one `timeout` |

  `Samen.Automation.Steps.Validate` says which lists are definitions. The workflow's `conditions` are not a step: they
  decide whether a run starts at all.

  The engine executes a workflow's `actions` (ADR-061 §5): no action of the Workflow resource accepts steps yet.
  """

  alias Samen.Automation.{Action, Definition}

  @type step :: %{String.t() => term()}
  @type unknown_action :: %{position: pos_integer(), kind: String.t() | nil}

  @doc "The step kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: ["actions", "condition", "wait", "person"]

  @doc "The two places an outcome can lead to that are no step."
  @spec ends() :: [String.t()]
  def ends, do: ["end", "end_failed"]

  @doc """
  The step form of a workflow that has a list of actions: one step `s1` with these actions, in the same order, that ends
  the run as succeeded or as failed.

  Nothing is dropped or changed. An action of a kind this app does not register is kept and named in `unknown`, with its
  position (from 1). `{:error, :invalid_actions}` when the stored value is no list of maps, so it cannot be kept in this form.
  """
  @spec from_flat(map()) :: {:ok, %{steps: [step()], unknown: [unknown_action()]}} | {:error, :invalid_actions}
  def from_flat(workflow) do
    %{"actions" => actions} = Definition.snapshot(workflow)

    if is_list(actions) and Enum.all?(actions, &is_map/1),
      do: {:ok, %{steps: [only_step(actions)], unknown: unknown(actions)}},
      else: {:error, :invalid_actions}
  end

  @doc """
  The steps a run follows, from the definition it is pinned to (`Samen.Automation.Definition`): its `steps`, or the one
  step its list of actions is. `{:error, :invalid_definition}` when it holds neither.
  """
  @spec of_definition(map() | nil) :: {:ok, [step(), ...]} | {:error, :invalid_definition}
  def of_definition(%{"steps" => [_ | _] = steps}), do: if(Enum.all?(steps, &is_map/1), do: {:ok, steps}, else: {:error, :invalid_definition})
  def of_definition(%{"steps" => steps}) when not is_nil(steps), do: {:error, :invalid_definition}

  def of_definition(%{"actions" => actions}) when is_list(actions) do
    if Enum.all?(actions, &is_map/1), do: {:ok, [only_step(actions)]}, else: {:error, :invalid_definition}
  end

  def of_definition(_definition), do: {:error, :invalid_definition}

  @doc """
  The digest of the flat fields a conversion read (`steps_from_digest`). When a workflow's own digest differs from the
  stored one, its flat fields were written after the conversion, and they are the newer ones.
  """
  @spec flat_digest(map()) :: String.t()
  def flat_digest(workflow), do: workflow |> Definition.snapshot() |> Definition.digest()

  defp only_step(actions) do
    %{
      "key" => "s1",
      "kind" => "actions",
      "title" => nil,
      "config" => %{"actions" => actions},
      "outcomes" => [
        %{"key" => "ok", "label" => nil, "to" => "end"},
        %{"key" => "failed", "label" => nil, "to" => "end_failed"}
      ]
    }
  end

  defp unknown(actions) do
    for {action, position} <- Enum.with_index(actions, 1), is_nil(Action.module_for(action["kind"])) do
      %{position: position, kind: if(is_binary(action["kind"]), do: action["kind"])}
    end
  end
end
