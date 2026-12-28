defmodule Samen.Identity.AuditAccountOpened do
  @moduledoc false
  # `Identity.Org :open_account` change: the account's opening is audited in the SAME transaction that writes the org.
  #
  # The row is `identity.auth.account_opened` with the new organisation's id as subject and the operator who opened it
  # (`context.samen_operator_id`, the signed-in operator person's id, set by the console after its role check) as actor;
  # the detail names the plan. If the audit row cannot be written the action fails and the org is not created. A changeset
  # that carries no operator id is refused: an account opened with nobody on record is not opened.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _ctx) do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      case changeset.context do
        %{samen_operator_id: id} when is_binary(id) and id != "" -> changeset
        _ -> Ash.Changeset.add_error(changeset, field: :org_id, message: "an account is opened by an operator who is on record")
      end
    end)
    |> Ash.Changeset.after_action(fn changeset, org ->
      repo = AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)

      case Samen.Scopes.Identity.Audit.auth_event(repo,
             event: "account_opened",
             subject_id: org.id,
             actor_id: Map.get(changeset.context, :samen_operator_id),
             detail: "plan=#{org.plan}"
           ) do
        {:ok, _} -> {:ok, org}
        {:error, reason} -> {:error, reason}
      end
    end)
  end
end
