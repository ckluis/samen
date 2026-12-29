defmodule Samen.Scopes.Support.AuditAccountNote do
  @moduledoc false
  # `Support.AccountNote :create`: the author is the operator person the console names (`context.samen_operator_id`), and the audit row
  # `identity.auth.account_note_added`, with the account as subject and never the text, is written in the transaction that writes the note. A note
  # nobody is on record for is refused.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    case changeset.context do
      %{samen_operator_id: id} when is_binary(id) and id != "" ->
        changeset
        |> Ash.Changeset.force_change_attribute(:author_id, id)
        |> Ash.Changeset.after_action(fn changeset, note ->
          repo = AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)

          with {:ok, _} <- Samen.Scopes.Identity.Audit.auth_event(repo, event: "auth.account_note_added", subject_id: note.account_org_id, actor_id: id, correlation_id: note.id),
               do: {:ok, note}
        end)

      _ ->
        # text: the answer of the API; the page has a sentence of its own
        Ash.Changeset.add_error(changeset, field: :author_id, message: "a note is written by an operator who is on record")
    end
  end
end
