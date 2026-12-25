defmodule Samen.Policy.OperatorAccountTarget do
  @moduledoc false
  # Create-time check for the operator's owner invitation (`Identity.Invitation :create_for_account`): the invitation's
  # organisation must be an account the acting operator's organisation opened and nobody has joined.
  #
  # The write is made as an actor of the ACCOUNT (a row is created only in the acting organisation) that carries the
  # operator person's id; the operator's own organisation travels in the context (`:samen_operator_org_id`, set by
  # `Samen.Identity.Invite.create_for_account/4` from the operator's scope). Facts, read from the database at the moment of
  # the write (never from the request):
  #
  #   1. the actor acts in the invited organisation and the organisation exists;
  #   2. it is FILED UNDER the operator's organisation (`Org.org_id == :samen_operator_org_id`): an organisation a person
  #      made by signing up is filed under none, so the operator cannot invite into it;
  #   3. it has NO membership of any status (active, suspended or removed): the operator's authority names the first owner
  #      of an account nobody has joined, and nothing more (a later owner is made by that account's own owner).
  #
  # `Samen.Identity.Invite.create_for_account/4` holds the account's advisory lock while this check runs and until the
  # invitation is committed, so two owner invitations of one account run one after the other, and each one revokes the
  # account's earlier live invitations (one live owner invitation per account).
  #
  # The `Org` and `Membership` resources are the siblings of the invitation resource in its namespace
  # (`Samen.Suite.Names.resource/2`), never modules named by the caller. Fail closed: a missing actor, organisation or
  # resource, or an organisation with any membership, is refused; a read that fails is the error itself.
  use Ash.Policy.SimpleCheck

  require Ash.Query

  alias Samen.Suite.Names

  @impl true
  def describe(_opts), do: "the invited organisation is an account filed under the operator's organisation that nobody has joined"

  @impl true
  def match?(actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    operator_org = changeset.context[:samen_operator_org_id]
    target = Ash.Changeset.get_attribute(changeset, :org_id)
    acting_in = if is_map(actor), do: Map.get(actor, :org_id)
    namespace = changeset.resource |> Module.split() |> Enum.drop(-1) |> Module.concat()
    org_mod = Names.resource(namespace, Org)
    membership_mod = Names.resource(namespace, Membership)

    if is_binary(operator_org) and is_binary(target) and to_string(acting_in) == target and
         Ash.Resource.Info.resource?(org_mod) and Ash.Resource.Info.resource?(membership_mod),
       do: verify(org_mod, membership_mod, operator_org, target),
       else: {:ok, false}
  end

  def match?(_actor, _context, _opts), do: {:ok, false}

  # `{:ok, true}` only for an account filed under the operator with no membership. A read that fails is the error
  # itself (the write is refused, and the failure is not turned into an answer).
  defp verify(org_mod, membership_mod, operator_org, target) do
    with {:ok, orgs} <-
           org_mod
           |> Ash.Query.filter(id == ^target)
           |> Ash.Query.ensure_selected([:id, :org_id])
           |> Ash.Query.limit(1)
           |> Ash.read(authorize?: false) do
      case orgs do
        [%{org_id: filed}] when not is_nil(filed) ->
          if to_string(filed) == operator_org, do: no_members(membership_mod, target), else: {:ok, false}

        _ ->
          {:ok, false}
      end
    end
  end

  defp no_members(membership_mod, org_id) do
    with {:ok, members} <-
           membership_mod
           |> Ash.Query.filter(org_id == ^org_id)
           |> Ash.Query.ensure_selected([:id])
           |> Ash.Query.limit(1)
           |> Ash.read(authorize?: false) do
      {:ok, members == []}
    end
  end
end
