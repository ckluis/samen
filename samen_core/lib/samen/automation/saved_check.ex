defmodule Samen.Automation.SavedCheck do
  @moduledoc """
  An action is judged by its own module when it is saved (ADR-039 §5.1): its `kind` is registered and its
  `c:Samen.Automation.Action.validate/2` accepts its configuration, so a configuration that cannot run is refused while
  its author is looking at it.

  As a validation it judges the actions a save ADDS. An action that is already stored with the workflow is left alone,
  so a pause, a rename or the removal of another action never fails on it. `run/1` finds those: it lists every stored
  action a save would refuse today (`mix samen.automation.check`).

  A refusal names the action's position, its kind and the bounded reason, never a configured value: a webhook's address
  can be a credential.
  """
  use Ash.Resource.Validation

  alias Samen.Automation.{Action, Steps}

  @impl true
  def validate(changeset, _opts, _context) do
    # The list that mirrors saved steps is not judged: `Samen.Automation.Steps.Validate` judged the steps.
    if Ash.Changeset.changing_attribute?(changeset, :actions) and not is_map_key(changeset.context, :automation_list_of_steps) do
      resource_key = Ash.Changeset.get_attribute(changeset, :resource_key)
      stored = List.wrap(changeset.data.actions || [])

      changeset
      |> Ash.Changeset.get_attribute(:actions)
      |> refused(resource_key)
      |> Enum.reject(fn {_position, action, _reason} -> action in stored end)
      |> case do
        [] ->
          :ok

        [{position, action, reason} | _] ->
          {:error, field: :actions, message: "action #{position} (#{kind(action) || "no kind"}) is refused: #{reason}"}
      end
    else
      :ok
    end
  end

  @doc """
  Every stored workflow with an action a save would refuse, read across organisations and written to nothing.

  `{:ok, %{checked: n, refused: [%{id, org_id, position, kind, reason}]}}`, or `{:error, :no_automation_module}` when the
  app has no workflow resource configured. `opts` takes `:workflow_module`.
  """
  @spec run(keyword()) :: {:ok, %{checked: non_neg_integer(), refused: [map()]}} | {:error, :no_automation_module}
  def run(opts \\ []) do
    case Samen.Automation.workflow_module(opts) do
      nil ->
        {:error, :no_automation_module}

      workflow_module ->
        workflows = stored(workflow_module)
        {:ok, %{checked: length(workflows), refused: Enum.flat_map(workflows, &report/1)}}
    end
  end

  @doc "Every stored workflow of every organisation, with the fields that say what it does: for the operator's read-only checks."
  @spec stored(module()) :: [struct()]
  def stored(workflow_module) do
    workflow_module
    |> Ash.Query.select([:id, :org_id, :status, :actions, :conditions, :resource_key, :steps, :steps_from_digest])
    |> Ash.Query.sort(:id)
    # authz-scope: an operator check over every organisation; its callers return ids and reasons and write nothing
    |> Ash.read!(authorize?: false)
  end

  defp report(workflow) do
    for {position, action, reason} <- workflow |> actions() |> refused(workflow.resource_key) do
      %{id: workflow.id, org_id: workflow.org_id, position: position, kind: kind(action), reason: reason}
    end
  end

  # Every action the workflow runs, step after step.
  defp actions(workflow) do
    case Steps.of_workflow(workflow) do
      {:ok, steps} -> for %{"kind" => "actions", "config" => %{"actions" => actions}} <- steps, action <- actions, do: action
      {:error, _reason} -> workflow.actions
    end
  end

  @doc "`{position (from 1), action, reason}` of every action that a save would refuse."
  @spec refused([map()] | nil, String.t() | nil) :: [{pos_integer(), map(), atom()}]
  def refused(actions, resource_key) do
    actions
    |> List.wrap()
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {action, position} ->
      case judge(action, resource_key) do
        :ok -> []
        {:error, reason} -> [{position, action, reason}]
      end
    end)
  end

  defp judge(action, resource_key) do
    case Action.module_for(kind(action)) do
      nil ->
        {:error, :unknown_action_kind}

      module ->
        case module.validate(Map.drop(action, ["kind", :kind, "index", :index]), resource_key) do
          {:ok, _normalized} -> :ok
          {:error, reason} when is_atom(reason) -> {:error, reason}
          {:error, _reason} -> {:error, :invalid_config}
        end
    end
  end

  # Only a registered kind is repeated back; anything else is the author's text.
  defp kind(%{} = action) do
    case action["kind"] || action[:kind] do
      kind when is_atom(kind) and not is_nil(kind) -> known(Atom.to_string(kind))
      kind -> known(kind)
    end
  end

  defp kind(_not_an_action), do: nil

  defp known(kind), do: if(is_binary(kind) and Action.module_for(kind), do: kind)
end
