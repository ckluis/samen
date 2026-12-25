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

  A run starts at the first step. `to` is the key of a step, `"end"` or `"end_failed"`. The five kinds:

  | Kind | `config` | Outcomes |
  |---|---|---|
  | `actions` | `actions`: action configurations, run in order | `ok`, `failed` |
  | `condition` | `conditions`: condition maps, all must match | `true`, `false` |
  | `wait` | `mode` `for` with `minutes`, `until` with `attribute`, or `event` with `event` and `timeout_minutes` | `done`, and `timeout` for an event |
  | `person` | `role` or `user_id`, and `timeout_minutes` when it has a `timeout` | 1 to 6 choices, and at most one `timeout` |
  | `email` | `subject` and `text`, sent to the record as they are written | `sent`, `replied`, `refused`, `unknown` |

  The events a `wait` waits for are `updated`, `destroyed` and `replied`. An `email` step and a wait for `replied` belong to a workflow about
  the contacts of an Outreach mount (`Samen.Automation.Emails`).

  A choice of a `person` step with a `role` may have `"second_person" => true`: two persons take it (`Samen.Automation.Decide`).

  `Samen.Automation.Steps.Validate` says which lists are definitions. The workflow's `conditions` are not a step: they
  decide whether a run starts at all.

  ## Steps are what is stored; the list of actions mirrors them

  Every save writes both (`Samen.Automation.Steps.Save`), because the release before this one reads the list. One
  `actions` step is mirrored by its actions. Anything else has no such list: it is mirrored by the one action
  `mirror_of_steps/0`, of a kind that release does not know, so it ends such a run as failed and runs nothing.
  """

  alias Samen.Automation.{Action, Definition}
  alias Samen.Automation.Steps.Unfold

  @type step :: %{String.t() => term()}
  @type unknown_action :: %{position: pos_integer(), kind: String.t() | nil}

  @doc "The step kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: ["actions", "condition", "wait", "person", "email"]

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
    %{"actions" => actions} = Definition.flat(workflow)

    if is_list(actions) and Enum.all?(actions, &is_map/1),
      do: {:ok, %{steps: [only_step(actions)], unknown: unknown(actions)}},
      else: {:error, :invalid_actions}
  end

  @mirror_of_steps %{"kind" => "steps"}

  @doc "The action that stands in the list of actions for steps the list cannot say."
  @spec mirror_of_steps() :: map()
  def mirror_of_steps, do: @mirror_of_steps

  @doc "The list of actions that mirrors `steps` for the release before."
  @spec mirror([step()]) :: [map()]
  def mirror([%{"kind" => "actions", "config" => %{"actions" => actions}, "outcomes" => outcomes}]) do
    if Enum.sort(Enum.map(outcomes, &{&1["key"], &1["to"]})) == [{"failed", "end_failed"}, {"ok", "end"}], do: actions, else: [@mirror_of_steps]
  end

  def mirror(_steps), do: [@mirror_of_steps]

  @doc """
  The steps of a stored workflow as they are now.

    * The stored steps, while the list of actions is still their mirror, or holds the escalation they are unfolded from
      (`Samen.Automation.Steps.Unfold`). The conditions and the resource are the row's own either way, so a release that changed
      only those leaves the steps standing.
    * The step form of the list of actions, when there are no steps yet or the list was written after them.
    * `{:error, :two_versions}` when the list was changed and still stands for steps it does not hold: which of the two
      the author meant is not known.
  """
  @spec of_workflow(map()) :: {:ok, [step(), ...]} | {:error, :invalid_actions | :two_versions}
  def of_workflow(workflow) do
    %{"actions" => actions} = Definition.flat(workflow)

    case Map.get(workflow, :steps) do
      [_ | _] = steps ->
        cond do
          Definition.flat(%{actions: mirror(steps)})["actions"] == actions -> {:ok, steps}
          is_list(actions) and @mirror_of_steps in actions -> {:error, :two_versions}
          Unfold.of_list?(steps, actions) -> {:ok, steps}
          true -> flat_steps(workflow)
        end

      _none ->
        flat_steps(workflow)
    end
  end

  defp flat_steps(workflow), do: with({:ok, %{steps: steps}} <- from_flat(workflow), do: {:ok, steps})

  @doc "Whether the engine knows how to run these steps."
  @spec runnable?(term()) :: boolean()
  def runnable?([_ | _] = steps), do: Enum.all?(steps, &runs?/1)
  def runnable?(_none), do: false

  defp runs?(%{"kind" => "wait", "config" => %{"mode" => mode}}), do: mode in ["for", "until", "event"]
  defp runs?(%{"kind" => kind}), do: kind in ["actions", "condition", "person", "email"]
  defp runs?(_not_a_step), do: false

  @doc "Whether a run of these steps can wait. Such a workflow has one open run for each record, and a limit on its open runs."
  @spec can_wait?(term()) :: boolean()
  def can_wait?(steps) when is_list(steps), do: Enum.any?(steps, &(is_map(&1) and &1["kind"] in ["wait", "person", "email"]))
  def can_wait?(_none), do: false

  @doc "Whether a run of these steps sends emails of its own."
  @spec sends_email?(term()) :: boolean()
  def sends_email?(steps) when is_list(steps), do: Enum.any?(steps, &match?(%{"kind" => "email"}, &1))
  def sends_email?(_none), do: false

  @doc """
  Whether the release before this one knows every one of these steps. A run with a step it does not know stands still there: its steps are
  pinned under a name that release does not read (`pinned/1`), and its jobs are in a queue that release does not have (`queue/1`).
  """
  @spec known_before?(term()) :: boolean()
  def known_before?(steps) when is_list(steps), do: not Enum.any?(steps, &(match?(%{"kind" => "email"}, &1) or match?(%{"config" => %{"event" => "replied"}}, &1)))
  def known_before?(_none), do: true

  @doc "The queue of the jobs that run these steps."
  @spec queue(term()) :: :automation_steps | :automation_emails
  def queue(steps), do: if(known_before?(steps), do: :automation_steps, else: :automation_emails)

  @new_steps "steps_v3"

  @doc "The part of a pinned definition that holds the steps."
  @spec pinned([step()] | nil) :: map()
  def pinned(steps), do: if(known_before?(steps), do: %{"steps" => steps}, else: %{@new_steps => steps})

  @doc """
  The steps a run follows, from the definition it is pinned to (`Samen.Automation.Definition`): its `steps`, or the one
  step its list of actions is. `{:error, :invalid_definition}` when it holds neither.
  """
  @spec of_definition(map() | nil) :: {:ok, [step(), ...]} | {:error, :invalid_definition}
  def of_definition(%{@new_steps => steps} = definition) when not is_map_key(definition, "steps"), do: of_definition(%{"steps" => steps})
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
  def flat_digest(workflow), do: workflow |> Definition.flat() |> Definition.digest()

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
