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

  ## A list of actions

  A workflow of one step may be given as `actions`, a list, when it is created or changed. It is stored as the one step it is
  (`from_actions/1`); the list itself is not stored.
  """

  @type step :: %{String.t() => term()}

  @doc "The step kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: ["actions", "condition", "wait", "person", "email"]

  @doc "The two places an outcome can lead to that are no step."
  @spec ends() :: [String.t()]
  def ends, do: ["end", "end_failed"]

  @doc """
  The step that a list of actions is: `s1` with these actions, in the same order, that ends the run as succeeded or as failed.
  `{:error, :invalid_actions}` when it is no list of maps.
  """
  @spec from_actions(term()) :: {:ok, step()} | {:error, :invalid_actions}
  def from_actions(actions) do
    actions = Samen.Automation.Definition.normalize(actions)
    if is_list(actions) and Enum.all?(actions, &is_map/1), do: {:ok, only_step(actions)}, else: {:error, :invalid_actions}
  end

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

  @doc "The queue of the jobs that run these steps: those that send emails have one of their own."
  @spec queue(term()) :: :automation_steps | :automation_emails
  def queue(steps), do: if(sends_email?(steps), do: :automation_emails, else: :automation_steps)

  @doc """
  The steps a run follows, from the definition it is pinned to (`Samen.Automation.Definition`): its `steps`.
  `{:error, :invalid_definition}` when it holds none.

  A run of an earlier release keeps the definition it had. There the steps can be under the name `steps_v3`, or the definition is
  a list of `actions`, which is read as the one step it is.
  """
  @spec of_definition(map() | nil) :: {:ok, [step(), ...]} | {:error, :invalid_definition}
  def of_definition(%{"steps_v3" => steps} = definition) when not is_map_key(definition, "steps"), do: of_definition(%{"steps" => steps})
  def of_definition(%{"steps" => [_ | _] = steps}), do: if(Enum.all?(steps, &is_map/1), do: {:ok, steps}, else: {:error, :invalid_definition})
  def of_definition(%{"steps" => steps}) when not is_nil(steps), do: {:error, :invalid_definition}

  def of_definition(%{"actions" => actions}) when is_list(actions) do
    if Enum.all?(actions, &is_map/1), do: {:ok, [only_step(actions)]}, else: {:error, :invalid_definition}
  end

  def of_definition(_definition), do: {:error, :invalid_definition}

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
end
