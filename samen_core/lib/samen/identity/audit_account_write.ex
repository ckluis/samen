defmodule Samen.Identity.AuditAccountWrite do
  @moduledoc false
  # What the operator console writes on an account's `Identity.Org`: the audit row is written in the same transaction, with the account as
  # subject and the signed-in operator person (`context.samen_operator_id`) as actor. A write with nobody on record is refused, and so is one without
  # a reason of the list. A reason is a word, never a text somebody typed.
  use Ash.Resource.Change

  @reasons ~w(nonpayment abuse security requested agreement other)

  @doc "The reasons an operator chooses from."
  @spec reasons() :: [String.t()]
  def reasons, do: @reasons

  @impl true
  def change(changeset, opts, _ctx) do
    case changeset.context do
      %{samen_operator_id: id, samen_reason: reason} when is_binary(id) and id != "" and reason in @reasons ->
        Ash.Changeset.after_action(changeset, fn changeset, org ->
          repo = AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)
          plan = if opts[:event] == "account_plan_named", do: " plan=#{changeset.data.plan}->#{org.plan}", else: ""

          with {:ok, _} <- Samen.Scopes.Identity.Audit.auth_event(repo, event: opts[:event], subject_id: org.id, actor_id: id, detail: "reason=#{reason}" <> plan), do: {:ok, org}
        end)

      _ ->
        # text: the answer of the API; the page has a sentence of its own
        Ash.Changeset.add_error(changeset, field: :id, message: "an account is changed by an operator who is on record, for a reason of the list")
    end
  end
end
