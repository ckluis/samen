defmodule Samen.Identity.MembershipWrite do
  @moduledoc false
  # `Identity.Membership` `:update` and `:destroy`, whoever calls them.
  #
  # The policies judge the role in the caller's scope against the row as it was before the transaction. In the transaction both rows are
  # locked, in the order `Samen.Identity.Members` takes them, and judged again: the person acting has the role their own membership holds
  # now, and none when it is not active or was deleted. An actor that is no person of the organization (a service of the host) keeps the role
  # of its scope.
  #
  # A change of the role or the status and a deletion write an audit row in the same transaction. A person who is deleted from the
  # organization or gets the status `removed` also loses the open invitations for their address, and one who gets that status the keys of the
  # membership, which stay revoked when the person comes back. `Members` and an accepted invitation do all of this themselves and say so
  # (`by_members/1`).
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Identity.{Invite, Members}
  alias Samen.Scope.Role
  alias Samen.Scopes.Identity.Audit

  @doc "The write is audited by its caller, which withdraws the invitations too."
  @spec by_members(struct()) :: Ash.Changeset.t()
  def by_members(row), do: row |> Ash.Changeset.new() |> Ash.Changeset.set_context(%{samen_members: true})

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      with [seen] <- rows(changeset, [changeset.data.id], nil),
           {:ok, withdrawn} <- withdraw(changeset, seen),
           rows = lock(changeset, seen),
           [stored] <- Enum.filter(rows, &(&1.id == seen.id)),
           :ok <- judge(changeset, stored, rows) do
        Ash.Changeset.after_action(changeset, fn changeset, record ->
          with {:ok, keys} <- revoke_keys(changeset, stored), {:ok, _} <- audit(changeset, stored, withdrawn, keys), do: {:ok, record}
        end)
      else
        # the row is gone: the action itself answers that
        [] -> changeset
        {:error, reason} -> Ash.Changeset.add_error(changeset, reason)
      end
    end)
  end

  defp judge(changeset, stored, rows) do
    if private(changeset)[:authorize?] do
      role = role_now(changeset, stored.org_id, Enum.filter(rows, &(&1.user_id == uuid(acting(changeset)[:id]))))
      to = if changeset.action_type == :update and Ash.Changeset.changing_attribute?(changeset, :role), do: Ash.Changeset.get_attribute(changeset, :role)

      if Role.may_manage?(role, stored.role) and (is_nil(to) or Role.may_manage?(role, to)),
        do: :ok,
        else: {:error, Ash.Error.Forbidden.exception([])}
    else
      :ok
    end
  end

  defp role_now(changeset, org_id, []) do
    actor = acting(changeset)
    if person_of?(changeset, uuid(actor[:id]), org_id), do: nil, else: actor[:role]
  end

  defp role_now(_changeset, _org_id, own) do
    case Enum.filter(own, &(Members.standing(&1.status) == :active)) do
      [] -> nil
      active -> Samen.Auth.OrgActor.lowest(active).role
    end
  end

  # A person of the organization has a user row there, which outlives the membership.
  defp person_of?(_changeset, nil, _org_id), do: false

  defp person_of?(changeset, id, org_id) do
    user = beside(changeset, :User)
    # authz-scope: whether the person acting is one of the organization of the row; only the boolean leaves this function
    Code.ensure_loaded?(user) and user |> Ash.Query.filter(id == ^id and org_id == ^org_id) |> Ash.exists?(authorize?: false)
  end

  defp revoke_keys(changeset, stored) do
    key = beside(changeset, :ApiKey)
    removed? = changeset.action_type == :update and Ash.Changeset.get_attribute(changeset, :status) == Members.removed() and stored.status != Members.removed()

    if removed? and not by_members?(changeset) and Code.ensure_loaded?(key) do
      key
      |> Ash.Query.filter(org_id == ^stored.org_id and membership_id == ^stored.id and is_nil(revoked_at))
      |> Ash.Query.sort(id: :asc)
      # authz-scope: the live keys of the one membership that ends, in its organization
      |> Ash.read!(authorize?: false)
      |> Enum.reduce_while({:ok, 0}, fn key, {:ok, revoked} ->
        # authz-scope: as above; who may end the membership was judged on the locked rows
        case key |> Ash.Changeset.for_update(:revoke, %{}, authorize?: false) |> Ash.update() do
          {:ok, _key} -> {:cont, {:ok, revoked + 1}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      {:ok, 0}
    end
  end

  defp audit(changeset, stored, withdrawn, keys) do
    now = fn name -> if changeset.action_type == :update, do: Ash.Changeset.get_attribute(changeset, name), else: nil end
    who = [actor_id: acting(changeset)[:id], subject_id: stored.user_id, correlation_id: stored.org_id]
    repo = repo(changeset)

    cond do
      by_members?(changeset) ->
        {:ok, nil}

      changeset.action_type == :destroy ->
        Audit.auth_event(repo, [event: "auth.membership_deleted", detail: "role=#{stored.role} invitations=#{withdrawn}"] ++ who)

      true ->
        with {:ok, _} <- if(now.(:role) == stored.role, do: {:ok, nil}, else: Audit.role_changed(repo, [detail: "role=#{stored.role}->#{now.(:role)}"] ++ who)) do
          if now.(:status) == stored.status,
            do: {:ok, nil},
            else:
              Audit.auth_event(
                repo,
                [event: "auth.membership_status", detail: "status=#{Members.standing(stored.status)}->#{Members.standing(now.(:status))} invitations=#{withdrawn}#{if(keys > 0, do: " keys=#{keys}")}"] ++ who
              )
        end
    end
  end

  # Before the rows are locked: an accepted invitation takes its row first and the membership after it.
  defp withdraw(changeset, seen) do
    [user, invitation] = for name <- [:User, :Invitation], do: beside(changeset, name)
    removed? = changeset.action_type == :destroy or Ash.Changeset.get_attribute(changeset, :status) == Members.removed()

    if removed? and not by_members?(changeset) and Enum.all?([user, invitation], &Code.ensure_loaded?/1) do
      mods = %{user: user, invitation: invitation, repo: repo(changeset)}

      indexes =
        user
        |> Ash.Query.filter(id == ^seen.user_id and org_id == ^seen.org_id)
        |> Ash.Query.ensure_selected([:id, :org_id, :emails])
        # authz-scope: the user row of the membership that ends, in its organization (<=1 row)
        |> Ash.read!(authorize?: false)
        |> Enum.flat_map(&Invite.address_indexes(mods, &1))

      Invite.withdraw(mods, seen.org_id, indexes, actor_id: acting(changeset)[:id], detail: "by=membership_write")
    else
      {:ok, 0}
    end
  end

  defp lock(changeset, seen) do
    people = Enum.filter([seen.user_id, uuid(acting(changeset)[:id])], & &1)

    ids =
      changeset.resource
      |> Ash.Query.filter(org_id == ^seen.org_id and user_id in ^people)
      |> Ash.Query.select([:id])
      # authz-scope: the memberships of the person acting and of the person of the row, in the organization of the row
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.id)

    rows(changeset, ids, "FOR NO KEY UPDATE")
  end

  defp rows(changeset, ids, lock) do
    changeset.resource
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
    |> then(&if(lock, do: Ash.Query.lock(&1, lock), else: &1))
    # authz-scope: rows the write names or was just asked about, keyed on their ids
    |> Ash.read!(authorize?: false)
  end

  # the resource of the same Identity
  defp beside(changeset, name), do: changeset.resource |> Module.split() |> List.replace_at(-1, name) |> Module.concat()
  defp by_members?(changeset), do: changeset.context[:samen_members] == true
  defp repo(changeset), do: AshPostgres.DataLayer.Info.repo(changeset.resource, :mutate)
  defp private(changeset), do: changeset.context[:private] || %{}
  defp acting(changeset), do: with(%{} = actor <- private(changeset)[:actor], do: Map.take(actor, [:id, :role]), else: (_ -> %{}))
  defp uuid(id), do: with({:ok, uuid} <- Ecto.UUID.cast(id), do: uuid, else: (_ -> nil))
end
