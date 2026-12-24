defmodule Samen.Policy.OwnerInOrg do
  @moduledoc """
  A write change for a plain `owner_id`: the owner is the person who writes, or somebody with an active membership in the
  organization of the record.

      change(Samen.Policy.OwnerInOrg)

  It looks only at a write that sets the field, so a record whose owner has left can still be edited. Who is a member comes from
  `Samen.Identity.ActiveMember`, which also answers who owns a workflow and who may take a decision; an app that has not set it is
  asked for the `Identity.Membership` of its own identity scope. Where neither exists, or the lookup fails, nobody can say who the
  owner is, and only the person who writes is accepted.
  """
  use Ash.Resource.Change

  alias Samen.Identity.ActiveMember
  alias Samen.Policy.StoredRow
  alias Samen.Suite.Names

  @impl true
  def change(changeset, _opts, context) do
    actor = context.actor

    Ash.Changeset.before_action(changeset, fn changeset ->
      owner_id = Ash.Changeset.get_attribute(changeset, :owner_id)

      if is_nil(owner_id) or not Ash.Changeset.changing_attribute?(changeset, :owner_id) do
        changeset
      else
        check(changeset, to_string(owner_id), StoredRow.value(changeset, :org_id), actor)
      end
    end)
  end

  defp check(changeset, owner_id, org_id, actor) do
    if writes_for_self?(actor, owner_id, org_id) do
      changeset
    else
      case member(changeset.resource, owner_id, org_id) do
        :ok -> changeset
        :none -> refuse(changeset, "is not an active member of this organisation")
        :unknown -> refuse(changeset, "could not be checked: the app names no membership resource (config :samen_core, Samen.Identity.ActiveMember, membership: ...)")
      end
    end
  end

  defp writes_for_self?(%{id: id, org_id: actor_org}, owner_id, org_id) when is_binary(id) and is_binary(org_id),
    do: id == owner_id and actor_org == org_id

  defp writes_for_self?(_actor, _owner_id, _org_id), do: false

  defp member(_resource, _owner_id, org_id) when not is_binary(org_id), do: :unknown

  defp member(resource, owner_id, org_id) do
    if ActiveMember.seam() do
      case ActiveMember.resolve(owner_id, org_id) do
        {:ok, _scope} -> :ok
        {:error, :not_authorized} -> :none
        {:error, _reason} -> :unknown
      end
    else
      with {:ok, membership} <- membership(resource), do: active(membership, owner_id, org_id)
    end
  end

  defp active(membership, owner_id, org_id) do
    case Samen.Auth.OrgActor.active_membership(membership, owner_id, org_id) do
      {:ok, _row} -> :ok
      :none -> :none
      {:error, reason} ->
        Samen.Observability.Failure.report(:owner_in_org_membership, org_id, reason)
        :unknown
    end
  end

  # the membership of the app the record belongs to (its module minus the last two parts), or of the suite it lists
  defp membership(resource) do
    name = (resource |> Module.split() |> Enum.drop(-2)) ++ ["Identity", "Membership"]

    with :error <- Names.resolve(Enum.join(name, ".")), :error <- Names.resolve_key("Identity", "Membership") do
      :unknown
    else
      {:ok, module} -> if Code.ensure_loaded?(module) and Spark.Dsl.is?(module, Ash.Resource), do: {:ok, module}, else: :unknown
    end
  end

  defp refuse(changeset, message), do: Ash.Changeset.add_error(changeset, field: :owner_id, message: message)
end
