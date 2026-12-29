defmodule Samen.Scopes.Support.AuditFeedbackStatus do
  @moduledoc false
  # `Support.Feedback :set_status`: the audit row `identity.auth.feedback_status`, with the organization as subject and the operator person the
  # console names (`context.samen_operator_id`), in the transaction that writes the status. Without that person nothing is written.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    case changeset.context do
      %{samen_operator_id: id} when is_binary(id) and id != "" ->
        Ash.Changeset.after_action(changeset, fn changeset, feedback ->
          repo = AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)

          with {:ok, _} <-
                 Samen.Scopes.Identity.Audit.auth_event(repo,
                   event: "auth.feedback_status",
                   subject_id: changeset.data.org_id,
                   actor_id: id,
                   correlation_id: feedback.id,
                   detail: "status=#{feedback.status}"
                 ),
               do: {:ok, feedback}
        end)

      _ ->
        # text: the answer of the API; the page has a sentence of its own
        Ash.Changeset.add_error(changeset, field: :status, message: "a status is set by an operator who is on record")
    end
  end
end
