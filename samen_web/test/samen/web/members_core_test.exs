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
  alias Samen.Scopes.Identity
  alias Samen.Scopes.Primitives.{Notification, NotificationPreference}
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
      org: Identity.Org,
      membership: Identity.Membership,
      user: Identity.User,
      api_key: Identity.ApiKey,
      invitation: Identity.Invitation,
      credential: Identity.Credential,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Repo,
      on_sessions_revoked: fn digests -> send(test, {:disconnect, digests}) end
    }
  end

  defp scope(account, org_id, role \\ :owner),
    do: %Samen.Scope{actor: %{id: SpineAccounts.user_id(account, org_id), org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}}

  defp membership(user_id, org_id) do
    [row] =
      Identity.Membership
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
    Identity.Membership |> Ash.get!(membership_id, authorize?: false) |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()
  end

  defp store_status!(membership_id, status) do
    table = AshPostgres.DataLayer.Info.table(Identity.Membership)
    [status_col, id_col] = for name <- [:status, :id], do: Ash.Resource.Info.attribute(Identity.Membership, name).source
    Repo.query!("UPDATE #{table} SET #{status_col} = $1 WHERE #{id_col} = $2", [status, Ecto.UUID.dump!(membership_id)])
  end

  defp key!(person, org_id, role) do
    Identity.ApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org_id, plane: :tenant, scopes: %{"all" => ["read"]}, minter_role: role, membership_id: person.membership_id},
      authorize?: false
    )
    |> Ash.Changeset.force_change_attribute(:token_digest, "digest-#{System.unique_integer([:positive])}")
    |> Ash.create!()
  end

  defp key_live?(key), do: is_nil(Ash.get!(Identity.ApiKey, key.id, authorize?: false).revoked_at)

  defp details(subject_id), do: Samen.AuditEvent.for_subject(Repo, subject_id) |> Enum.map(& &1.detail)

  defp somebody!(host, :owner), do: host
  defp somebody!(host, role), do: with_role!(host, role)

  defp invite_status(id), do: (Identity.Invitation |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:status]) |> Ash.read_one!(authorize?: false)).status

  describe "who may manage whom" do
    # Every account costs a password hash, so each row of the table is a test of its own.
    for {actor_role, allowed} <- [owner: [:admin, :member, :viewer], admin: [:member, :viewer], member: [], viewer: []] do
      test "the whole table: #{actor_role} manages #{if allowed == [], do: "nobody", else: Enum.join(allowed, ", ")}, and nobody else" do
        host = SpineAccounts.register!()
        org = host.org.id
        actor_role = unquote(actor_role)
        actor = somebody!(host, actor_role)

        for target_role <- [:owner, :admin, :member, :viewer] do
          target = with_role!(host, target_role)
          to = if target_role == :viewer, do: :member, else: :viewer
          change = Members.change_role(mods(), scope(actor, org, actor_role), target.membership_id, target_role, to)

          if Enum.member?(unquote(allowed), target_role) do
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
      assert Ash.get!(Identity.Membership, own, authorize?: false).status == "active"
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
      assert Ash.get!(Identity.Session, session.id, authorize?: false).token_digest in digests
      assert is_nil(Ash.get!(Identity.Session, session.id, authorize?: false).revoked_at)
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

      spine = %{user: Identity.User, membership: Identity.Membership}
      assert :error = OrgActor.resolve_result(spine, target.credential.id, org)
      assert {:ok, %{role: :member}} = OrgActor.resolve_result(spine, target.credential.id, other.org.id)
      refute key_live?(key)
      assert key_live?(kept_key)
      assert Ash.get!(Identity.User, target.user_id, authorize?: false)
      assert is_nil(Ash.get!(Identity.Session, session.id, authorize?: false).revoked_at)
      assert_receive {:disconnect, digests}
      assert Ash.get!(Identity.Session, session.id, authorize?: false).token_digest in digests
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

    test "somebody else who joins gets a membership of their own; the removed person stays removed" do
      host = SpineAccounts.register!()
      org = host.org.id
      removed = with_role!(host, :member)
      {:ok, _} = Members.remove(mods(), scope(host, org), removed.membership_id, :member)

      joined = with_role!(host, :viewer)
      refute joined.membership_id == removed.membership_id
      assert %{role: :viewer, status: "active"} = membership(joined.user_id, org)
      assert membership(removed.user_id, org).status == "removed"

      added = SpineAccounts.register!()
      assert {:ok, :added} = AccountCreate.join(added.email, host.org, :viewer, mods())
      assert %{role: :viewer, status: "active"} = membership(SpineAccounts.user_id(added, org), org)
      assert membership(removed.user_id, org).status == "removed"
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

    test "a removed and a suspended admin are told of no accepted invitation and that organisation caps no session of theirs" do
      host = SpineAccounts.register!()
      org = host.org.id
      gone = with_role!(host, :admin)
      suspended = with_role!(host, :admin)
      stays = with_role!(host, :admin)
      {:ok, _} = Members.remove(mods(), scope(host, org), gone.membership_id, :admin)
      set!(suspended.membership_id, %{status: "suspended"})
      before = {notices(gone.user_id), notices(suspended.user_id)}
      with_role!(host, :member)
      assert {notices(gone.user_id), notices(suspended.user_id)} == before
      assert notices(stays.user_id) > 0

      Identity.Org |> Ash.get!(org, authorize?: false) |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:max_concurrent_sessions, 1) |> Ash.update!()

      for account <- [gone, suspended, stays], _ <- 1..2, do: {:ok, _, _} = SessionCreate.create(mods(), account.credential.id)
      assert live_sessions(gone) == 2
      assert live_sessions(suspended) == 2
      assert live_sessions(stays) == 1
    end
  end

  # What the host's own code does with a membership, without `Members`.
  describe "the generic update and destroy" do
    defp generic(membership_id, action, attrs, scope) do
      row = Ash.get!(Identity.Membership, membership_id, authorize?: false)
      changeset = Ash.Changeset.for_action(row, action, attrs, scope: scope)
      if action == :destroy, do: Ash.destroy(changeset, scope: scope), else: Ash.update(changeset, scope: scope)
    end

    test "write an audit row for a changed role, a changed status and a deletion, and none for no change" do
      host = SpineAccounts.register!()
      org = host.org.id
      target = with_role!(host, :member)
      acts = scope(host, org)
      before = details(target.user_id)

      assert {:ok, _} = generic(target.membership_id, :update, %{role: :member, status: "active"}, acts)
      assert details(target.user_id) == before
      assert {:ok, _} = generic(target.membership_id, :update, %{role: :viewer}, acts)
      assert {:ok, _} = generic(target.membership_id, :update, %{status: "suspended"}, acts)
      assert :ok = generic(target.membership_id, :destroy, %{}, acts)

      assert Enum.sort(details(target.user_id) -- before) == [
               "identity.auth.membership_deleted role=viewer invitations=0",
               "identity.auth.membership_status status=active->suspended invitations=0",
               "identity.role_changed role=member->viewer"
             ]

      assert %{actor_id: actor_id, correlation_id: ^org} = Samen.AuditEvent.for_subject(Repo, target.user_id) |> Enum.find(&(&1.detail =~ "membership_deleted"))
      assert actor_id == SpineAccounts.user_id(host, org)

      # `Members` writes its own row, and only that one
      other = with_role!(host, :member)
      before = details(other.user_id)
      assert {:ok, _} = Members.remove(mods(), acts, other.membership_id, :member)
      assert details(other.user_id) -- before == ["identity.auth.member_removed role=member keys=0 invitations=0"]
    end

    test "withdraw the open invitation of a person who is deleted or removed, and not of one who is suspended" do
      host = SpineAccounts.register!()
      org = host.org.id

      for {action, attrs, left} <- [{:destroy, %{}, "revoked"}, {:update, %{status: "removed"}, "revoked"}, {:update, %{status: "suspended"}, "pending"}] do
        person = SpineAccounts.register!()
        {:ok, early, _raw} = Invite.create(mods(), scope(host, org), %{email: person.email, role: :admin})
        {:ok, :added} = AccountCreate.join(person.email, host.org, :member, mods())
        row = membership(SpineAccounts.user_id(person, org), org)
        generic(row.id, action, attrs, scope(host, org))
        assert {action, attrs, invite_status(early.id)} == {action, attrs, left}
      end
    end

    test "revoke the keys of a person who is removed, for good, and not of one who is suspended" do
      host = SpineAccounts.register!()
      org = host.org.id
      acts = scope(host, org)
      [removed, suspended] = for _ <- 1..2, do: with_role!(host, :member)
      [key, kept] = for person <- [removed, suspended], do: key!(person, org, :member)

      assert {:ok, _} = generic(removed.membership_id, :update, %{status: "removed"}, acts)
      assert {:ok, _} = generic(suspended.membership_id, :update, %{status: "suspended"}, acts)
      assert {key_live?(key), key_live?(kept)} == {false, true}
      assert "identity.auth.membership_status status=active->removed invitations=0 keys=1" in details(removed.user_id)

      {:ok, _inv, raw} = Invite.create(mods(), acts, %{email: removed.email, role: :member})
      assert {:ok, %{membership: %{status: "active"}}} = Invite.accept(mods(), raw)
      refute key_live?(key)
    end

    test "are refused to a person whose membership is gone, whatever role the scope names" do
      host = SpineAccounts.register!()
      org = host.org.id
      admin = with_role!(host, :admin)
      target = with_role!(host, :member)
      acts = put_in(scope(admin, org, :admin).actor[:membership_id], admin.membership_id)

      # CONTROL: while the membership is there
      assert {:ok, _} = generic(target.membership_id, :update, %{role: :viewer}, acts)
      assert :ok = generic(admin.membership_id, :destroy, %{}, scope(host, org))
      assert {:error, %Ash.Error.Forbidden{}} = generic(target.membership_id, :update, %{role: :member}, acts)
      assert {:error, %Ash.Error.Forbidden{}} = generic(target.membership_id, :destroy, %{}, acts)
      assert %{role: :viewer} = membership(target.user_id, org)
    end

    test "judge the role the acting person holds now, not the one in the scope" do
      host = SpineAccounts.register!()
      org = host.org.id
      admin = with_role!(host, :admin)
      target = with_role!(host, :member)
      stale = scope(admin, org, :admin)

      assert {:ok, _} = generic(target.membership_id, :update, %{role: :viewer}, stale)

      for change <- [%{role: :member}, %{role: :admin, status: "suspended"}] do
        set!(admin.membership_id, change)
        assert {:error, %Ash.Error.Forbidden{}} = generic(target.membership_id, :update, %{role: :member}, stale)
        assert {:error, %Ash.Error.Forbidden{}} = generic(target.membership_id, :destroy, %{}, stale)
        assert %{role: :viewer, status: "active"} = membership(target.user_id, org)
      end

      # CONTROL: an actor of the host without a membership keeps the role of its scope
      service = %Samen.Scope{actor: %{id: "billing-service", org_id: org, role: :admin, verified?: true, kind: :tenant, plane: :tenant}}
      assert {:ok, _} = generic(target.membership_id, :update, %{role: :member}, service)
    end
  end

  describe "two changes at once (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      {:ok, made} = Agent.start(fn -> [] end)

      on_exit(fn ->
        SpineAccounts.purge!(Agent.get(made, & &1))
        Agent.stop(made)
      end)

      {:ok, made: made}
    end

    # Runs `fun` in a process of its own, parked at the hook it is given until `:go`.
    defp hold_inside(fun) do
      parent = self()

      task =
        SpineAccounts.own_connection(fn ->
          fun.(fn ->
            send(parent, {:held, self()})
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive {:held, holder}, 10_000
      {task, holder}
    end

    test "an admin who is being demoted cannot act with the role they had", %{made: made} do
      host = made!(made)
      org = host.org.id
      admin = with_role!(host, :admin) |> track(made)
      target = with_role!(host, :member) |> track(made)

      {demotion, holder} =
        hold_inside(fn hold -> Members.change_role(Map.put(mods(), :before_owner_check, hold), scope(host, org), admin.membership_id, :admin, :viewer) end)

      admin_scope = scope(admin, org, :admin)
      removal = SpineAccounts.own_connection(fn -> Members.remove(mods(), admin_scope, target.membership_id, :member) end)
      assert SpineAccounts.waits_for_lock?(removal)
      send(holder, :go)
      assert {:ok, _} = Task.await(demotion, 30_000)
      assert {:error, :forbidden} = Task.await(removal, 30_000)
      assert membership(target.user_id, org).status == "active"
      assert {:ok, _} = Members.remove(mods(), scope(host, org), target.membership_id, :member)
    end

    test "a generic change waits for a demotion that is under way, and is refused after it", %{made: made} do
      host = made!(made)
      org = host.org.id
      admin = with_role!(host, :admin) |> track(made)
      target = with_role!(host, :member) |> track(made)

      {demotion, holder} =
        hold_inside(fn hold -> Members.change_role(Map.put(mods(), :before_owner_check, hold), scope(host, org), admin.membership_id, :admin, :viewer) end)

      change = SpineAccounts.own_connection(fn -> generic(target.membership_id, :update, %{role: :viewer}, scope(admin, org, :admin)) end)
      assert SpineAccounts.waits_for_lock?(change)
      send(holder, :go)
      assert {:ok, _} = Task.await(demotion, 30_000)
      assert {:error, %Ash.Error.Forbidden{}} = Task.await(change, 30_000)
      assert membership(target.user_id, org).role == :member
    end

    test "two owners who act on each other are both refused and both stay owners", %{made: made} do
      host = made!(made)
      org = host.org.id
      second = with_role!(host, :owner) |> track(made)
      own = membership(SpineAccounts.user_id(host, org), org)

      results =
        [
          SpineAccounts.own_connection(fn -> Members.change_role(mods(), scope(host, org), second.membership_id, :owner, :viewer) end),
          SpineAccounts.own_connection(fn -> Members.change_role(mods(), scope(second, org), own.id, :owner, :viewer) end)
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

      second = SpineAccounts.own_connection(fn -> Members.change_role(mods(), scope(host, org), target.membership_id, :member, :admin) end)
      assert SpineAccounts.waits_for_lock?(second)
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
      removal = SpineAccounts.own_connection(fn -> Members.remove(mods(), scope(host, org), row.id, :member) end)
      assert SpineAccounts.waits_for_lock?(removal)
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
  defp notices(user_id, event \\ "auth.invite_accepted") do
    Notification
    |> Ash.Query.filter(recipient_id == ^user_id and event_type == ^event)
    |> Ash.count!(authorize?: false)
  end

  defp live_sessions(account),
    do: Identity.Session |> Ash.Query.filter(credential_id == ^account.credential.id and is_nil(revoked_at)) |> Ash.count!(authorize?: false)
end
