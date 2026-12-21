defmodule Samen.Policy.OperatorAccountTarget do
  @moduledoc """
  Create-time check for the operator's owner invitation (`Identity.Invitation :create_for_account`): the invitation's
  organisation must be an account the acting operator's organisation opened and nobody has joined yet.

  The write is made as an actor of the ACCOUNT (a row is created only in the acting organisation) that carries the
  operator person's id; the operator's own organisation travels in the context (`:samen_operator_org_id`, set by
  `Samen.Identity.Invite.create_for_account/4` from the operator's scope). Facts, read from the database at the moment of
  the write (never from the request):

    1. the actor acts in the invited organisation and the organisation exists;
    2. it is FILED UNDER the operator's organisation (`Org.org_id == :samen_operator_org_id`): an organisation a person
       made by signing up is filed under none, so the operator cannot invite into it;
    3. it has no ACTIVE membership: the operator's authority names the first owner of an account that has none, and
       nothing more (a later owner is made by that account's own owner).

  The resources are named by the changeset's context (`:samen_account_mods`, `%{org: module, membership: module}`),
  set by `Samen.Identity.Invite.create_for_account/4` next to `:samen_operator_write`. Fail closed: a missing actor,
  organisation or module, a read that fails, or an organisation with a member is refused.
  """
  use Ash.Policy.SimpleCheck

  require Ash.Query

  @impl true
  def describe(_opts), do: "the invited organisation is an account filed under the operator's organisation that has no member yet"

  @impl true
  def match?(actor, %{changeset: %Ash.Changeset{context: %{samen_account_mods: %{org: org_mod, membership: membership_mod}}} = changeset}, _opts)
      when is_atom(org_mod) and is_atom(membership_mod) do
    actor_org = changeset.context[:samen_operator_org_id]
    target = Ash.Changeset.get_attribute(changeset, :org_id)
    acting_in = if is_map(actor), do: Map.get(actor, :org_id)

    with true <- is_binary(actor_org) and is_binary(target) and to_string(acting_in) == target,
         {:ok, org} <- Ash.get(org_mod, target, authorize?: false),
         true <- not is_nil(org.org_id) and to_string(org.org_id) == to_string(actor_org),
         {:ok, active} <- active_members(membership_mod, target) do
      {:ok, active == []}
    else
      _ -> {:ok, false}
    end
  end

  def match?(_actor, _context, _opts), do: {:ok, false}

  defp active_members(membership_mod, org_id) do
    membership_mod
    |> Ash.Query.filter(org_id == ^org_id and status == "active")
    |> Ash.Query.ensure_selected([:id])
    |> Ash.Query.limit(1)
    # authz-scope: a bare existence probe of the one account the check is about, keyed on its id (<=1 row)
    |> Ash.read(authorize?: false)
  end
end
