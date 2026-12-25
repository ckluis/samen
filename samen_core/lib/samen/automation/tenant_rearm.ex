defmodule Samen.Automation.TenantRearm do
  @moduledoc false
  # The body of the Workflow's `:rearm` action (ADR-039 §4.7): an admin of the organisation starts a workflow again that the
  # rate breaker stopped. One that the operator of the app stopped is refused; only the operator starts it.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, context) do
    if changeset.data.disabled_reason == :rate_tripped do
      changeset
      |> Ash.Changeset.filter(Ash.Expr.expr(disabled_reason == :rate_tripped))
      |> Ash.Changeset.force_change_attributes(%{disabled_by_operator_at: nil, disabled_reason: nil})
      |> Ash.Changeset.after_action(fn _changeset, workflow -> audited(workflow, context.actor) end)
    else
      Ash.Changeset.add_error(changeset, field: :disabled_reason, message: "this workflow was not stopped for starting too many runs")
    end
  end

  defp audited(workflow, actor) do
    entry = %{event_type: "system", subject_id: workflow.id, actor_id: actor && actor[:id], correlation_id: actor && actor[:org_id], detail: "automation.workflow.rearm"}

    repo = Samen.Automation.repo()
    with {:ok, _entry} <- if(repo, do: Samen.AuditEvent.insert(repo, entry), else: {:ok, nil}), do: {:ok, workflow}
  end
end
