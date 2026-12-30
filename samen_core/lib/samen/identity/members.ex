defmodule Samen.Identity.Members do
  @moduledoc """
  Changing the role of a person of an organisation, and removing a person from it.

  Who may do it is the rule every membership write follows (`Samen.Policy.RoleAtLeast` admin and
  `Samen.Policy.ManageRole`): an owner manages admins, members and viewers, an admin manages members and viewers. Nobody
  manages an owner, somebody of their own rank, or themselves, and nobody can give the role `owner`.

  ## One transaction

  Both changes run in one transaction under the organisation's advisory lock (the key `member.add` takes to give an
  owner). Under it the role of the person acting and the row being changed are read from the database again and locked:
  the scope the caller passes says WHO acts and in which organisation, never with which role. A page sends the role it
  showed (`:from`); when the row holds another role by then the answer is `:changed` and nothing is written. The audit
  row is written in the same transaction, so there is no change without one. An organisation that had an active owner
  still has one, or the change is rolled back (`:last_owner`).

  After the commit the pages the person has open are told to reconnect (`mods[:on_sessions_revoked]`,
  `Samen.Auth.SessionRevoke.notify_revoked/2`), which makes them ask for the role again. No session is ended: an account
  can belong to other organisations.

  ## Removal

  A removal keeps the person's user row and history. The membership gets the status `"removed"`, their API keys are
  revoked, and the open invitations for their address in this organisation are withdrawn. A removed person may be invited
  again: the invitation reactivates the same membership with the invited role, and the revoked keys stay revoked.

  `standing/1` is the one reading of the stored status: `"active"` is active, exactly `"removed"` is removed, and any
  other value (one this module does not know included) is `:suspended`, which gives no access and allows no invitation.

  Lock order of a removal: the organisation, the invitations of the address (`Samen.Identity.Invite.withdraw/4`), the
  credential's claim lock, the membership rows. An accepted invitation takes its row, then the claim lock, then writes
  the membership, so the two run one after the other.
  """

  use Gettext, backend: Samen.Gettext

  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.Auth.SessionRevoke
  alias Samen.Identity.Confirm
  alias Samen.Identity.Invite
  alias Samen.Identity.MembershipWrite
  alias Samen.RowSecurity
  alias Samen.Scope.Role
  alias Samen.Scopes.Identity.Audit
  alias Samen.Scopes.Identity.Notify

  @removed "removed"

  @typedoc """
  The resources a change needs. `:credential` and `:session` may be left out by a host that brings its own sign-in: there
  are no framework sessions to notify then, and a removal withdraws the invitations of the address the user row holds.
  """
  @type mods :: %{
          required(:membership) => module(),
          required(:user) => module(),
          required(:api_key) => module(),
          required(:invitation) => module(),
          required(:repo) => module(),
          optional(:credential) => module(),
          optional(:session) => module(),
          optional(:on_sessions_revoked) => ([String.t()] -> any())
        }

  @type refusal :: :forbidden | :not_found | :changed | :not_active | :invalid_role | :last_owner | term()

  @doc "The stored status of a membership that was removed."
  @spec removed() :: String.t()
  def removed, do: @removed

  @doc "What a stored membership status means: `:active`, `:removed`, or `:suspended` for every other value."
  @spec standing(term()) :: :active | :removed | :suspended
  def standing("active"), do: :active
  def standing(@removed), do: :removed
  def standing(_other), do: :suspended

  @doc """
  Give the member `membership_id` of `scope`'s organisation the role `to`. `from` is the role the caller showed. Only an
  active membership has a role to change (`{:error, :not_active}` otherwise). `{:ok, %{user_id:, from:, to:}}`.
  """
  @spec change_role(mods(), Samen.Scope.t(), String.t(), atom(), atom()) :: {:ok, map()} | {:error, refusal()}
  def change_role(mods, scope, membership_id, from, to) do
    if Role.valid?(to) and is_atom(to) do
      run(mods, scope, membership_id, from, fn ctx -> write_role(ctx, to) end)
    else
      {:error, :invalid_role}
    end
  end

  @doc """
  Remove the member `membership_id` from `scope`'s organisation. `from` is the role the caller showed.
  `{:ok, %{user_id:, from:, keys:, invitations:}}` with the number of keys revoked and invitations withdrawn.
  """
  @spec remove(mods(), Samen.Scope.t(), String.t(), atom()) :: {:ok, map()} | {:error, refusal()}
  def remove(mods, scope, membership_id, from), do: run(mods, scope, membership_id, from, &write_removal/1, removal?: true)

  @doc """
  Make a removed membership active again with `role`: what an accepted invitation and the server command do for a person
  who was removed. Call it inside the join's transaction, under the credential's claim lock.
  """
  @spec reactivate(map(), atom()) :: {:ok, map()} | {:error, term()}
  def reactivate(%{status: @removed} = membership, role) do
    membership
    |> MembershipWrite.by_members()
    |> Ash.Changeset.for_update(:update, %{role: role, status: "active"}, authorize?: false)
    |> Ash.Changeset.select([:id, :org_id, :role, :status, :user_id])
    |> Ash.update()
  end

  @doc false
  # What it means when the person `user_id` leaves `org_id`, for `Samen.Identity.AccountDelete`: `:leaves`, `:alone` when nobody else is a member,
  # `:last_owner` when others are and the person is the only active owner, `:no_member`.
  @spec leaving(map(), String.t(), String.t()) :: :leaves | :alone | :last_owner | :no_member
  def leaving(mods, org_id, user_id) do
    rows =
      mods.membership
      |> Ash.Query.filter(org_id == ^org_id and (is_nil(status) or status != ^@removed))
      |> Ash.Query.select([:id, :user_id, :role, :status])
      # authz-scope: who is a member of an organization the person who acts belongs to; only the answer leaves this function
      |> Ash.read!(authorize?: false)

    {own, others} = Enum.split_with(rows, &(&1.user_id == user_id))

    cond do
      own == [] -> :no_member
      others == [] -> :alone
      Enum.any?(others, &(&1.role == :owner and standing(&1.status) == :active)) -> :leaves
      Enum.any?(own, &(&1.role == :owner and standing(&1.status) == :active)) -> :last_owner
      # it had no active owner before either
      true -> :leaves
    end
  end

  @doc false
  # The person leaves by their own decision, inside the caller's transaction and under `lock_org/2`: what `remove/4` does, without its rule of
  # rank. The caller has asked `leaving/3` under the same lock.
  @spec leave(map(), String.t(), String.t()) :: :ok | {:error, term()}
  def leave(mods, org_id, user_id) do
    ctx = %{mods: mods, org_id: org_id, actor: %{id: user_id}, target: %{user_id: user_id}, removal?: true}

    with {:ok, person} <- person(ctx, user_id),
         {:ok, withdrawn} <- withdraw_invitations(ctx, person),
         rows = memberships_of(ctx),
         :ok <- each(rows, &(&1 |> MembershipWrite.by_members() |> Ash.Changeset.for_update(:update, %{status: @removed}, authorize?: false) |> Ash.update())),
         {:ok, keys} <- revoke_keys(ctx, Enum.map(rows, & &1.id), authorize?: false),
         {:ok, _audit} <-
           Audit.auth_event(mods.repo,
             event: "auth.member_left",
             subject_id: user_id,
             actor_id: user_id,
             correlation_id: org_id,
             detail: "keys=#{keys} invitations=#{withdrawn}"
           ) do
      :ok
    end
  end

  @doc false
  @spec lock_org(map(), String.t()) :: :ok
  def lock_org(mods, org_id) do
    {:ok, _} = mods.repo.query("SELECT pg_advisory_xact_lock(hashtextextended($1, 2))", [org_id])
    :ok
  end

  # -- the one transaction -----------------------------------------------------

  defp run(mods, scope, membership_id, from, write, opts \\ []) do
    with {:ok, actor} <- actor(scope),
         {:ok, id} <- cast(membership_id) do
      ctx = %{mods: mods, actor: actor, id: id, org_id: actor.org_id, from: from, removal?: opts[:removal?] == true}

      change = fn ->
        case in_transaction(ctx, write) do
          {:ok, done} -> done
          {:error, reason} -> mods.repo.rollback(reason)
        end
      end

      case RowSecurity.with_org(ctx.org_id, fn -> mods.repo.transaction(change) end) do
        {:ok, done} -> {:ok, finish(mods, ctx, done)}
        {:error, %Ash.Changeset{errors: errors}} -> {:error, refusal(Ash.Error.to_error_class(errors))}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  defp refusal(%Ash.Error.Forbidden{}), do: :forbidden
  defp refusal(reason), do: reason

  defp in_transaction(ctx, write) do
    lock_org(ctx.mods, ctx.org_id)
    hook(ctx.mods, :after_org_lock)
    had_owner? = active_owner?(ctx)

    with {:ok, _role, target} <- judge(ctx, nil),
         {:ok, person} <- person(ctx, target.user_id),
         {:ok, withdrawn} <- withdraw_invitations(ctx, person),
         :ok <- lock_claim(ctx, person),
         # what was read before the rows were locked is judged again on the locked rows
         {:ok, role, target} <- judge(ctx, "FOR NO KEY UPDATE"),
         :ok <- if(target.role == ctx.from, do: :ok, else: {:error, :changed}),
         acting = %Samen.Scope{actor: Map.put(ctx.actor, :role, role)},
         {:ok, done} <- write.(Map.merge(ctx, %{target: target, acting: acting, withdrawn: withdrawn})),
         :ok <- hook(ctx.mods, :before_owner_check),
         :ok <- if(had_owner? and not active_owner?(ctx), do: {:error, :last_owner}, else: :ok) do
      {:ok, Map.merge(done, %{user_id: target.user_id, from: target.role, credential_id: person.credential_id})}
    end
  end

  # TEST-ONLY seams (like `Confirm.lock_claim/2`'s): `mods[key]`, a zero-arity function, runs at that point.
  defp hook(mods, key) do
    case Map.get(mods, key) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :ok
    end

    :ok
  end

  # Who acts, with the role their membership holds now, and the row to change. The actor is judged first, so a person
  # without the role learns nothing about which ids exist.
  defp judge(ctx, lock) do
    if lock, do: lock_memberships(ctx, lock)

    with {:ok, role} <- actor_role(ctx),
         {:ok, target} <- target(ctx),
         :ok <- if(Role.may_manage?(role, target.role), do: :ok, else: {:error, :forbidden}) do
      {:ok, role, target}
    end
  end

  defp actor_role(ctx) do
    case OrgActor.active_membership(ctx.mods.membership, ctx.actor.id, ctx.org_id) do
      {:ok, %{role: role}} -> if Role.at_least?(role, :admin), do: {:ok, role}, else: {:error, :forbidden}
      :none -> {:error, :forbidden}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp target(ctx) do
    ctx.mods.membership
    |> Ash.Query.filter(id == ^ctx.id and org_id == ^ctx.org_id and (is_nil(status) or status != ^@removed))
    |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
    |> Ash.Query.limit(1)
    # authz-scope: the one membership the caller names, inside the organisation of the person acting (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [row] -> {:ok, row}
      [] -> {:error, :not_found}
    end
  end

  # The rows of the two people, in one order, so two changes never wait for each other in a circle.
  defp lock_memberships(ctx, lock) do
    {:ok, target} = target_user(ctx)

    ctx.mods.membership
    |> Ash.Query.filter(org_id == ^ctx.org_id and user_id in ^[ctx.actor.id, target])
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.select([:id])
    |> Ash.Query.lock(lock)
    # authz-scope: the memberships of the person acting and of the person named, in the acting organisation
    |> Ash.read!(authorize?: false)
  end

  defp target_user(ctx) do
    case target(ctx) do
      {:ok, %{user_id: id}} -> {:ok, id}
      {:error, _gone} -> {:ok, ctx.actor.id}
    end
  end

  defp active_owner?(ctx) do
    ctx.mods.membership
    |> Ash.Query.filter(org_id == ^ctx.org_id and role == :owner and status == "active")
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    # authz-scope: only the boolean leaves this function
    |> Ash.read!(authorize?: false)
    |> Kernel.!=([])
  end

  # -- the two writes ----------------------------------------------------------

  defp write_role(ctx, to) do
    %{target: target} = ctx

    cond do
      standing(target.status) != :active ->
        {:error, :not_active}

      target.role == to ->
        {:ok, %{to: to, unchanged?: true}}

      true ->
        with {:ok, _row} <- update(target, %{role: to}, ctx.acting),
             {:ok, _audit} <-
               Audit.role_changed(ctx.mods.repo,
                 actor_id: ctx.actor.id,
                 subject_id: target.user_id,
                 correlation_id: ctx.org_id,
                 detail: "role=#{target.role}->#{to}"
               ) do
          {:ok, %{to: to}}
        end
    end
  end

  # Every membership row the person holds here goes (a database may hold more than one from before the one-row rule), each
  # through the governed update, so a row above the actor refuses the whole removal.
  defp write_removal(ctx) do
    rows = memberships_of(ctx)

    with :ok <- each(rows, &update(&1, %{status: @removed}, ctx.acting)),
         {:ok, keys} <- revoke_keys(ctx, Enum.map(rows, & &1.id), scope: ctx.acting),
         {:ok, _audit} <-
           Audit.auth_event(ctx.mods.repo,
             event: "auth.member_removed",
             subject_id: ctx.target.user_id,
             actor_id: ctx.actor.id,
             correlation_id: ctx.org_id,
             detail: "role=#{ctx.target.role} keys=#{keys} invitations=#{ctx.withdrawn}"
           ) do
      {:ok, %{keys: keys, invitations: ctx.withdrawn}}
    end
  end

  defp memberships_of(ctx) do
    ctx.mods.membership
    |> Ash.Query.filter(org_id == ^ctx.org_id and user_id == ^ctx.target.user_id and (is_nil(status) or status != ^@removed))
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
    # authz-scope: the memberships of the one person being removed, in the acting organisation
    |> Ash.read!(authorize?: false)
  end

  defp revoke_keys(ctx, membership_ids, as) do
    keys =
      ctx.mods.api_key
      |> Ash.Query.filter(org_id == ^ctx.org_id and membership_id in ^membership_ids and is_nil(revoked_at))
      |> Ash.Query.sort(id: :asc)
      # authz-scope: the live keys of the one person being removed, in the acting organisation
      |> Ash.read!(authorize?: false)

    with :ok <-
           each(keys, fn key ->
             key |> Ash.Changeset.for_update(:revoke, %{}, as) |> Ash.update(as)
           end) do
      {:ok, length(keys)}
    end
  end

  defp update(row, attrs, scope), do: row |> MembershipWrite.by_members() |> Ash.Changeset.for_update(:update, attrs, scope: scope) |> Ash.update(scope: scope)

  defp each(rows, fun) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fun.(row) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # -- the person behind the membership ----------------------------------------

  defp person(%{mods: mods} = ctx, user_id) do
    select = if has?(mods, :credential), do: [:id, :org_id, :emails, :credential_id], else: [:id, :org_id, :emails]

    mods.user
    |> Ash.Query.filter(id == ^user_id and org_id == ^ctx.org_id)
    |> Ash.Query.ensure_selected(select)
    |> Ash.Query.limit(1)
    # authz-scope: the user row of the membership being changed, in the acting organisation (<=1 row)
    |> Ash.read!(authorize?: false)
    |> case do
      [user] -> {:ok, %{user: user, credential_id: credential_id(mods, user)}}
      [] -> {:ok, %{user: nil, credential_id: nil}}
    end
  end

  defp credential_id(mods, user) do
    with true <- has?(mods, :credential), id when is_binary(id) <- Map.get(user, :credential_id), do: id, else: (_ -> nil)
  end

  defp has?(mods, key), do: not is_nil(Map.get(mods, key))

  defp withdraw_invitations(%{removal?: false}, _person), do: {:ok, 0}

  defp withdraw_invitations(ctx, person),
    do: Invite.withdraw(ctx.mods, ctx.org_id, address_indexes(ctx, person), actor_id: ctx.actor.id, detail: "by=member_removal")

  # The blind index an invitation of this person carries: the credential's own, or, for a person without a framework
  # credential, those of the addresses the user row holds.
  defp address_indexes(%{mods: mods}, %{credential_id: id}) when is_binary(id) do
    mods.credential
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:id, :email_bidx])
    # authz-scope: the credential of the person being removed, keyed on its id (<=1 row)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.email_bidx)
    |> Enum.filter(&is_binary/1)
  end

  defp address_indexes(_ctx, %{user: nil}), do: []
  defp address_indexes(ctx, %{user: user}), do: Invite.address_indexes(ctx.mods, user)

  defp lock_claim(%{removal?: true, mods: mods}, %{credential_id: id}) when is_binary(id) do
    with {:ok, _credential} <- Confirm.lock_claim(mods, id), do: :ok
  end

  defp lock_claim(_ctx, _person), do: :ok

  # -- after the commit --------------------------------------------------------

  defp finish(_mods, _ctx, %{unchanged?: true} = done), do: Map.take(done, [:user_id, :from, :to])

  defp finish(mods, ctx, done) do
    # the change is committed: what follows is told, never undone
    try do
      if is_binary(done.credential_id) and has?(mods, :session),
        do: SessionRevoke.notify_revoked(mods, SessionRevoke.live_token_digests(mods.session, done.credential_id))

      # a removed person can no longer open this organisation's notices, so only a role change writes one
      unless ctx.removal?,
        do: Notify.security_notice(ctx.org_id, done.user_id, "role_changed", fn -> gettext("Your role in this organisation is now %{role}.", role: done.to) end)
    rescue
      e -> Samen.Observability.Failure.report_write(:member_change_notice, nil, e)
    end

    Map.delete(done, :credential_id)
  end

  # -- input -------------------------------------------------------------------

  # An operator (an impersonation session included) reads an organisation and changes nobody in it.
  defp actor(%Samen.Scope{actor: %{kind: :operator}}), do: {:error, :forbidden}
  defp actor(%Samen.Scope{actor: %{plane: :operator}}), do: {:error, :forbidden}
  defp actor(%Samen.Scope{actor: %{id: id, org_id: org_id} = actor}) when is_binary(id) and is_binary(org_id), do: {:ok, actor}
  defp actor(_scope), do: {:error, :forbidden}

  defp cast(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end
end
