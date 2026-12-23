defmodule Samen.Web.MembersCoreTest do
  @moduledoc """
  `Samen.Identity.Members` over the samen_web test host's identity scope: who may change the role of a person of an
  organisation or remove one, what a removal ends (keys, invitations, the pages the person has open), what it keeps (the
  person, their other organisations, their sessions), how a removed person comes back, and what two changes at once do.
  Every refusal is paired with the same call by somebody who may make it.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.Auth.SessionCreate
  alias Samen.Identity.AccountCreate
  alias Samen.Identity.Invite
  alias Samen.Identity.Members
  alias Samen.Notifications.Engine
  alias Samen.WebTest.Operator, as: Op
  alias Samen.WebTest.Primitives.{Notification, NotificationPreference}
  alias Samen.WebTest.SpineAccounts

  setup do
    prev = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    prev_engine = Application.get_env(:samen_core, Engine)
    Application.put_env(:samen_core, Engine,
      notification_module: Notification,
      preference_module: NotificationPreference,
      repo: Repo,
      broadcaster: Samen.Notifications.LogBroadcaster
    )

    on_exit(fn ->
      if prev, do: Application.put_env(:samen_core, :delivery_env, prev), else: Application.delete_env(:samen_core, :delivery_env)
      if prev_engine, do: Application.put_env(:samen_core, Engine, prev_engine), else: Application.delete_env(:samen_core, Engine)
    end)
  end

  defp mods do
    test = self()

    %{
      org: Op.Org,
      membership: Op.Membership,
      user: Op.User,
      api_key: Op.ApiKey,
      invitation: Op.Invitation,
      credential: Op.Credential,
      auth_token: Op.AuthToken,
      user_identity: Op.UserIdentity,
      session: Op.Session,
      repo: Repo,
      on_sessions_revoked: fn digests -> send(test, {:disconnect, digests}) end
    }
  end

  defp scope(account, org_id, role \\ :owner),
    do: %Samen.Scope{actor: %{id: SpineAccounts.user_id(account, org_id), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}}

  defp membership(user_id, org_id) do
    [row] =
      Op.Membership
      |> Ash.Query.filter(user_id == ^user_id and org_id == ^org_id)
      |> Ash.Query.ensure_selected([:id, :role, :status, :org_id, :user_id])
      |> Ash.read!(authorize?: false)

    row
  end

  defp with_role!(host, role) do
    account = SpineAccounts.accept_into!(host, if(role == :owner, do: :admin, else: role))
    user_id = SpineAccounts.user_id(account, host.org.id)

    if role == :owner do
      membership(user_id, host.org.id)
      |> Ash.Changeset.for_update(:update, %{role: :owner}, authorize?: false)
      |> Ash.update!()
    end

    Map.merge(account, %{user_id: user_id, membership_id: membership(user_id, host.org.id).id})
  end

  defp set!(membership_id, attrs) do
    Op.Membership |> Ash.get!(membership_id, authorize?: false) |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()
  end

  defp store_status!(membership_id, status) do
    table = AshPostgres.DataLayer.Info.table(Op.Membership)
    [status_col, id_col] = for name <- [:status, :id], do: Ash.Resource.Info.attribute(Op.Membership, name).source
    Repo.query!("UPDATE #{table} SET #{status_col} = $1 WHERE #{id_col} = $2", [status, Ecto.UUID.dump!(membership_id)])
  end

  defp key!(person, org_id, role) do
    Op.ApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org_id, plane: :tenant, scopes: %{"all" => ["read"]}, minter_role: role, membership_id: person.membership_id},
      authorize?: false
    )
    |> Ash.Changeset.force_change_attribute(:token_digest, "digest-#{System.unique_integer([:positive])}")
    |> Ash.create!()
  end

  defp key_live?(key), do: is_nil(Ash.get!(Op.ApiKey, key.id, authorize?: false).revoked_at)

  defp details(subject_id), do: Samen.AuditEvent.for_subject(Repo, subject_id) |> Enum.map(& &1.detail)

  defp invite_status(id), do: (Op.Invitation |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:status]) |> Ash.read_one!(authorize?: false)).status

  describe "who may manage whom" do
    test "the whole table: an owner manages admin, member and viewer; an admin member and viewer; nobody else anybody" do
      host = SpineAccounts.register!()
      org = host.org.id
      actors = %{owner: host, admin: with_role!(host, :admin), member: with_role!(host, :member), viewer: with_role!(host, :viewer)}
      allowed = %{owner: [:admin, :member, :viewer], admin: [:member, :viewer], member: [], viewer: []}

      for {actor_role, actor} <- actors, target_role <- [:owner, :admin, :member, :viewer] do
        target = with_role!(host, target_role)
        to = if target_role == :viewer, do: :member, else: :viewer
        change = Members.change_role(mods(), scope(actor, org, actor_role), target.membership_id, target_role, to)
        may? = target_role in allowed[actor_role]

        if may? do
          assert {:ok, %{from: ^target_role, to: ^to}} = change
          assert membership(target.user_id, org).role == to
          assert {:ok, %{}} = Members.remove(mods(), scope(actor, org, actor_role), target.membership_id, to)
          assert membership(target.user_id, org).status == "removed"
        else
          assert {:error, :forbidden} = change
          assert {:error, :forbidden} = Members.remove(mods(), scope(actor, org, actor_role), target.membership_id, target_role)
          assert %{role: ^target_role, status: "active"} = membership(target.user_id, org)
        end
      end
    end

    test "the role given is below the actor's too: an admin makes no admin, nobody makes an owner" do
      host = SpineAccounts.register!()
      org = host.org.id
      admin = with_role!(host, :admin)
      target = with_role!(host, :member)

      assert {:error, :forbidden} = Members.change_role(mods(), scope(admin, org, :admin), target.membership_id, :member, :admin)
      assert {:error, :forbidden} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :owner)
      assert {:error, :invalid_role} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :superuser)
      assert membership(target.user_id, org).role == :member

      assert {:ok, _} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :admin)
      assert membership(target.user_id, org).role == :admin
    end

    test "nobody changes or removes themselves" do
      host = SpineAccounts.register!()
      org = host.org.id
      admin = with_role!(host, :admin)
      own = membership(SpineAccounts.user_id(host, org), org).id

      assert {:error, :forbidden} = Members.remove(mods(), scope(host, org), own, :owner)
      assert {:error, :forbidden} = Members.change_role(mods(), scope(admin, org, :admin), admin.membership_id, :admin, :viewer)
      # the same admin row, by somebody above it
      assert {:ok, _} = Members.change_role(mods(), scope(host, org), admin.membership_id, :admin, :viewer)
    end

    test "the role in the caller's scope is not believed: the stored one decides" do
      host = SpineAccounts.register!()
      org = host.org.id
      member = with_role!(host, :member)
      target = with_role!(host, :viewer)

      assert {:error, :forbidden} = Members.remove(mods(), scope(member, org, :owner), target.membership_id, :viewer)
      assert {:ok, _} = Members.remove(mods(), scope(host, org, :owner), target.membership_id, :viewer)
    end

    test "an operator's scope changes nobody, and an id of another organisation is an unknown id" do
      host = SpineAccounts.register!()
      other = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      foreign = with_role!(other, :member)
      operator = %{scope(host, org) | actor: Map.merge(scope(host, org).actor, %{kind: :operator, plane: :operator})}

      assert {:error, :forbidden} = Members.remove(mods(), operator, target.membership_id, :member)
      assert {:error, :not_found} = Members.remove(mods(), scope(host, org), foreign.membership_id, :member)
      assert {:error, :not_found} = Members.remove(mods(), scope(host, org), Ecto.UUID.generate(), :member)
      assert {:error, :not_found} = Members.remove(mods(), scope(host, org), "no-id", :member)
      assert membership(foreign.user_id, other.org.id).status == "active"
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
    end

    test "a role that changed since the page was shown is reported and nothing is written" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)

      assert {:error, :changed} = Members.remove(mods(), scope(host, org), target.membership_id, :viewer)
      assert {:error, :changed} = Members.change_role(mods(), scope(host, org), target.membership_id, :viewer, :admin)
      assert %{role: :member, status: "active"} = membership(target.user_id, org)
      assert {:ok, _} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :admin)
    end

    test "a change that would leave the organisation without an active owner is rolled back" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      own = membership(SpineAccounts.user_id(host, org), org).id
      suspend_owner = fn -> set!(own, %{status: "suspended"}) end

      assert {:error, :last_owner} = Members.remove(Map.put(mods(), :before_owner_check, suspend_owner), scope(host, org), target.membership_id, :member)
      assert membership(target.user_id, org).status == "active"
      assert Ash.get!(Op.Membership, own, authorize?: false).status == "active"
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
    end
  end

  describe "what a role change does" do
    test "it is audited with both roles, tells the open pages, keeps the sessions and writes a notice" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      {:ok, session, _raw} = SessionCreate.create(mods(), target.credential.id)

      assert {:ok, %{from: :member, to: :admin}} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :admin)
      assert "identity.role_changed role=member->admin" in details(target.user_id)
      assert_receive {:disconnect, digests}
      assert Ash.get!(Op.Session, session.id, authorize?: false).token_digest in digests
      assert is_nil(Ash.get!(Op.Session, session.id, authorize?: false).revoked_at)
      assert notices(target.user_id, "auth.role_changed") == 1
    end

    test "the same role is no change: nothing is audited and no page is told" do
      host = SpineAccounts.register!()
      target = with_role!(host, :member)

      assert {:ok, %{to: :member}} = Members.change_role(mods(), scope(host, host.org.id), target.membership_id, :member, :member)
      refute_receive {:disconnect, _}, 50
      refute Enum.any?(details(target.user_id), &String.contains?(&1, "role_changed"))
    end

    test "a suspended member has no role to change, and can be removed" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      set!(target.membership_id, %{status: "suspended"})

      assert {:error, :not_active} = Members.change_role(mods(), scope(host, org), target.membership_id, :member, :viewer)
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
      assert membership(target.user_id, org).status == "removed"
    end
  end

  describe "what a removal does" do
    test "access, keys and open invitations end here; the person, the session and the other organisation stay" do
      host = SpineAccounts.register!()
      other = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :admin)
      SpineAccounts.also_accept_into!(other, target, :member)
      key = key!(target, org, :admin)
      bystander = with_role!(host, :member)
      kept_key = key!(bystander, org, :member)
      {:ok, session, _raw} = SessionCreate.create(mods(), target.credential.id)

      assert {:ok, %{keys: 1}} = Members.remove(mods(), scope(host, org), target.membership_id, :admin)

      spine = %{user: Op.User, membership: Op.Membership}
      assert :error = OrgActor.resolve_result(spine, target.credential.id, org)
      assert {:ok, %{role: :member}} = OrgActor.resolve_result(spine, target.credential.id, other.org.id)
      refute key_live?(key)
      assert key_live?(kept_key)
      assert Ash.get!(Op.User, target.user_id, authorize?: false)
      assert is_nil(Ash.get!(Op.Session, session.id, authorize?: false).revoked_at)
      assert_receive {:disconnect, digests}
      assert Ash.get!(Op.Session, session.id, authorize?: false).token_digest in digests
      assert "identity.auth.member_removed role=admin keys=1 invitations=0" in details(target.user_id)
      # removed is removed: there is nobody to remove again
      assert {:error, :not_found} = Members.remove(mods(), scope(host, org), target.membership_id, :admin)
    end

    test "an invitation of the address that was still open is withdrawn; one of another address stays" do
      host = SpineAccounts.register!()
      org = host.org.id
      person = SpineAccounts.register!()
      # an invitation sent before the person joined by another way
      {:ok, early, early_raw} = Invite.create(mods(), scope(host, org), %{email: person.email, role: :admin})
      {:ok, :added} = AccountCreate.join(person.email, host.org, :member, mods())
      {:ok, stranger, _} = Invite.create(mods(), scope(host, org), %{email: "s-#{System.unique_integer([:positive])}@example.test", role: :member})
      row = membership(SpineAccounts.user_id(person, org), org)

      assert {:ok, %{invitations: 1}} = Members.remove(mods(), scope(host, org), row.id, :member)
      assert invite_status(early.id) == "revoked"
      assert invite_status(stranger.id) == "pending"
      assert {:error, :revoked} = Invite.accept(mods(), early_raw)
      assert membership(row.user_id, org).status == "removed"
    end

    test "a change whose audit row cannot be written is not made" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      table = Samen.AuditEvent.__schema__(:source)
      block = fn -> Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_away") end

      result =
        try do
          Members.remove(Map.put(mods(), :after_org_lock, block), scope(host, org), target.membership_id, :member)
        rescue
          e -> {:error, e}
        end

      assert {:error, _} = result
      assert membership(target.user_id, org).status == "active"
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
    end
  end

  describe "coming back" do
    test "a removed person is invited again: the same membership, the invited role, and the old key stays dead" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :admin)
      key = key!(target, org, :admin)
      {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :admin)

      {:ok, _inv, raw} = Invite.create(mods(), scope(host, org), %{email: target.email, role: :viewer})
      assert {:ok, %{membership: %{id: id, role: :viewer, status: "active"}}} = Invite.accept(mods(), raw)
      assert id == target.membership_id
      assert %{role: :viewer, status: "active"} = membership(target.user_id, org)
      refute key_live?(key)
    end

    test "the server command brings a removed person back with the role it names" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :admin)
      {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :admin)

      assert {:ok, :added} = AccountCreate.join(target.email, host.org, :member, mods())
      assert %{id: id, role: :member, status: "active"} = membership(target.user_id, org)
      assert id == target.membership_id
    end

    test "only the exact status removed opens the door: a suspended one and an unknown one refuse both ways in" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)

      # written past the resource, whose string type trims
      for status <- ["suspended", "Removed", "removed ", "archived", "", nil] do
        store_status!(target.membership_id, status)
        assert {:error, :suspended_member} = Invite.create(mods(), scope(host, org), %{email: target.email, role: :member}), inspect(status)
        assert {:error, :suspended_member} = AccountCreate.join(target.email, host.org, :member, mods()), inspect(status)
      end

      set!(target.membership_id, %{status: "removed"})
      assert {:ok, _inv, _raw} = Invite.create(mods(), scope(host, org), %{email: target.email, role: :member})
    end

    test "a removed admin is told of no accepted invitation and their old organisation caps no session" do
      host = SpineAccounts.register!()
      org = host.org.id
      gone = with_role!(host, :admin)
      stays = with_role!(host, :admin)
      {:ok, _} = Members.remove(mods(), scope(host, org), gone.membership_id, :admin)
      before = notices(gone.user_id)
      with_role!(host, :member)
      assert notices(gone.user_id) == before
      assert notices(stays.user_id) > 0

      Op.Org |> Ash.get!(org, authorize?: false) |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:max_concurrent_sessions, 1) |> Ash.update!()

      for account <- [gone, stays], _ <- 1..2, do: {:ok, _, _} = SessionCreate.create(mods(), account.credential.id)
      assert live_sessions(gone) == 2
      assert live_sessions(stays) == 1
    end
  end

  describe "two changes at once (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      {:ok, made} = Agent.start(fn -> [] end)

      on_exit(fn ->
        purge!(Agent.get(made, & &1))
        Agent.stop(made)
      end)

      {:ok, made: made}
    end

    # Runs `fun` in a process of its own, parked at the hook it is given until `:go`.
    defp hold_inside(fun) do
      parent = self()

      task =
        Task.async(fn ->
          fun.(fn ->
            send(parent, {:held, self()})
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive {:held, holder}, 10_000
      {task, holder}
    end

    defp waiting?(task), do: is_nil(Task.yield(task, 300))

    test "an admin who is being demoted cannot act with the role they had", %{made: made} do
      host = made!(made)
      org = host.org.id
      admin = with_role!(host, :admin) |> track(made)
      target = with_role!(host, :member) |> track(made)

      {demotion, holder} =
        hold_inside(fn hold -> Members.change_role(Map.put(mods(), :before_owner_check, hold), scope(host, org), admin.membership_id, :admin, :viewer) end)

      admin_scope = scope(admin, org, :admin)
      removal = Task.async(fn -> Members.remove(mods(), admin_scope, target.membership_id, :member) end)
      assert waiting?(removal)
      send(holder, :go)
      assert {:ok, _} = Task.await(demotion, 30_000)
      assert {:error, :forbidden} = Task.await(removal, 30_000)
      assert membership(target.user_id, org).status == "active"
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
    end

    test "two owners who act on each other are both refused and both stay owners", %{made: made} do
      host = made!(made)
      org = host.org.id
      second = with_role!(host, :owner) |> track(made)
      own = membership(SpineAccounts.user_id(host, org), org)

      results =
        [
          Task.async(fn -> Members.change_role(mods(), scope(host, org), second.membership_id, :owner, :viewer) end),
          Task.async(fn -> Members.change_role(mods(), scope(second, org), own.id, :owner, :viewer) end)
        ]
        |> Task.await_many(30_000)

      assert [{:error, :forbidden}, {:error, :forbidden}] = results
      assert %{role: :owner, status: "active"} = membership(own.user_id, org)
      assert %{role: :owner, status: "active"} = membership(second.user_id, org)
    end

    test "two changes of one person: the second sees that the role it was shown is gone", %{made: made} do
      host = made!(made)
      org = host.org.id
      target = with_role!(host, :member) |> track(made)

      {first, holder} =
        hold_inside(fn hold -> Members.change_role(Map.put(mods(), :before_owner_check, hold), scope(host, org), target.membership_id, :member, :viewer) end)

      second = Task.async(fn -> Members.change_role(mods(), scope(host, org), target.membership_id, :member, :admin) end)
      assert waiting?(second)
      send(holder, :go)
      assert {:ok, _} = Task.await(first, 30_000)
      assert {:error, :changed} = Task.await(second, 30_000)
      assert membership(target.user_id, org).role == :viewer
    end

    test "a removal waits for an accept that is under way, and one that comes after it finds the invitation withdrawn", %{made: made} do
      host = made!(made)
      org = host.org.id
      person = made!(made)
      {:ok, inv, raw} = Invite.create(mods(), scope(host, org), %{email: person.email, role: :admin})
      {:ok, :added} = AccountCreate.join(person.email, host.org, :member, mods())
      row = membership(SpineAccounts.user_id(person, org), org)

      {accept, holder} = hold_inside(fn hold -> Invite.accept(Map.put(mods(), :after_lock, hold), raw) end)
      removal = Task.async(fn -> Members.remove(mods(), scope(host, org), row.id, :member) end)
      assert waiting?(removal)
      send(holder, :go)
      assert {:ok, %{status: :joined}} = Task.await(accept, 30_000)
      assert {:ok, %{invitations: 0}} = Task.await(removal, 30_000)
      assert invite_status(inv.id) == "accepted"
      assert membership(row.user_id, org).status == "removed"
    end
  end

  defp made!(made), do: SpineAccounts.register!() |> track(made)

  defp track(account, made) do
    Agent.update(made, &[{account.org.id, account.credential.id} | &1])
    account
  end

  # The rows the committed tests made: the organisations and credentials they registered and what refers to them.
  defp purge!(made) do
    {orgs, credentials} = Enum.unzip(made)
    orgs = Enum.map(orgs, &Ecto.UUID.dump!/1)
    credentials = Enum.map(credentials, &Ecto.UUID.dump!/1)
    table = &AshPostgres.DataLayer.Info.table/1
    col = fn mod, name -> Ash.Resource.Info.attribute(mod, name).source end
    users = "SELECT #{col.(Op.User, :id)} FROM #{table.(Op.User)} WHERE #{col.(Op.User, :org_id)} = ANY($1) OR #{col.(Op.User, :credential_id)} = ANY($2)"

    Repo.query!("DELETE FROM #{table.(Op.Membership)} WHERE #{col.(Op.Membership, :org_id)} = ANY($1) OR #{col.(Op.Membership, :user_id)} IN (#{users})", [orgs, credentials])
    Repo.query!("DELETE FROM #{table.(Op.User)} WHERE #{col.(Op.User, :org_id)} = ANY($1) OR #{col.(Op.User, :credential_id)} = ANY($2)", [orgs, credentials])
    Repo.query!("DELETE FROM #{table.(Notification)} WHERE #{col.(Notification, :org_id)} = ANY($1)", [orgs])
    Repo.query!("DELETE FROM #{table.(Op.Invitation)} WHERE #{col.(Op.Invitation, :org_id)} = ANY($1)", [orgs])
    for mod <- [Op.AuthToken, Op.UserIdentity, Op.Session], do: Repo.query!("DELETE FROM #{table.(mod)} WHERE #{col.(mod, :credential_id)} = ANY($1)", [credentials])
    Repo.query!("DELETE FROM #{table.(Op.Credential)} WHERE #{col.(Op.Credential, :id)} = ANY($1)", [credentials])
    Repo.query!("DELETE FROM #{table.(Op.Org)} WHERE #{col.(Op.Org, :id)} = ANY($1)", [orgs])
  end

  defp notices(user_id, event \\ "auth.invite_accepted") do
    Notification
    |> Ash.Query.filter(recipient_id == ^user_id and event_type == ^event)
    |> Ash.count!(authorize?: false)
  end

  defp live_sessions(account),
    do: Op.Session |> Ash.Query.filter(credential_id == ^account.credential.id and is_nil(revoked_at)) |> Ash.count!(authorize?: false)
end
