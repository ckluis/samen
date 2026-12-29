defmodule Samen.Automation.ReleaseResumed do
  @moduledoc false
  # In a suspended organization nobody is an active member, so a run whose time comes is held: its owner may do nothing. When the operator lifts the
  # suspension the held runs go on, in the same transaction. A run of a workflow that is stopped, or whose owner has left, stays held.
  #
  # The workflows are locked first. The engine holds a run under the same lock and asks for the owner again there, so no run is held after the release that
  # was meant for it.
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.Runs
  alias Samen.Identity.ActiveMember

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, org ->
      workflows = if Samen.Suites.on?(:automation), do: Automation.workflow_module()
      with :ok <- if(workflows, do: release(workflows, org.id), else: :ok), do: {:ok, org}
    end)
  end

  defp release(workflows, org_id) do
    workflows
    |> Ash.Query.filter(org_id == ^org_id and status == :active and is_nil(disabled_by_operator_at))
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.ensure_selected([:org_id, :owner_id])
    |> Ash.Query.lock(:for_update)
    # authz-scope: the workflows of the one organization whose suspension the operator lifts
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, found} -> found |> Enum.filter(&owned?/1) |> each()
      {:error, reason} -> {:error, reason}
    end
  end

  defp owned?(%{owner_id: nil}), do: false
  defp owned?(workflow), do: match?({:ok, _scope}, ActiveMember.resolve(to_string(workflow.owner_id), to_string(workflow.org_id)))

  defp each(workflows) do
    Enum.reduce_while(workflows, :ok, fn workflow, :ok ->
      case Runs.release_all(workflow) do
        {:ok, _released} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
