defmodule Samen.Automation.Notices do
  @moduledoc """
  Tells the admins of an organisation that a workflow of theirs needs them (ADR-039 §4.7, ADR-061 §6): the rate breaker
  stopped it, or its runs are held because its owner has left. One notification for each admin, with framework copy and the
  workflow's id, never its name or anything of a record.

  The admins are the active memberships of the resource named under `approver_membership:` (`Samen.AI.Agent.Approver`).
  When that is a function, it cannot be asked for a list, and the workflow's owner is told instead. A notice never fails
  what it is about: one that could not be sent is reported by name.
  """

  require Ash.Query

  @copy %{
    "workflow_rate_tripped" => "A workflow was stopped because it started too many runs in a minute. An admin can start it again.",
    "workflow_owner_left" => "Runs of a workflow are held because its owner is no longer an active member. An admin can take it over."
  }

  @doc "Tell the admins of the workflow's organisation. `event` is `workflow_rate_tripped` or `workflow_owner_left`."
  @spec tell_admins(struct(), String.t()) :: :ok
  def tell_admins(workflow, event) do
    for recipient <- recipients(workflow) do
      result =
        Samen.Notifications.Engine.emit(
          %{
            org_id: workflow.org_id,
            recipient_id: recipient,
            event_type: event,
            channel: :in_app,
            rendered_body: Map.fetch!(@copy, event),
            subject_ref: "samen:workflow:#{workflow.id}",
            metadata: %{"workflow_id" => to_string(workflow.id)}
          },
          opts()
        )

      with {:error, reason} when reason != :no_notification_module <- result,
           do: Samen.Observability.Failure.report_write(:automation_notice, workflow.org_id, reason)
    end

    :ok
  rescue
    e ->
      Samen.Observability.Failure.report_write(:automation_notice, workflow.org_id, e)
      :ok
  end

  defp recipients(workflow) do
    case Samen.AI.Agent.Approver.seam() do
      membership when is_atom(membership) and not is_nil(membership) ->
        membership
        |> Ash.Query.filter(org_id == ^workflow.org_id and role in [:owner, :admin] and status == "active")
        |> Ash.Query.ensure_selected([:user_id])
        # authz-scope: the admins of the workflow's own organisation
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.user_id)
        |> Enum.uniq()

      _function_or_none ->
        List.wrap(workflow.owner_id)
    end
  end

  defp opts do
    :samen_core
    |> Application.get_env(Samen.Notifications.Engine, [])
    |> Keyword.take([:notification_module, :preference_module, :repo, :broadcaster])
  end
end
