defmodule Samen.Web.Auth.InvitationProofTest do
  @moduledoc """
  An invitation proves the address it was mailed to, and never hands an account to whoever set its password:

    * no account for the address: the account is made confirmed, with the password the person sets;
    * an account whose address is confirmed: the membership is added, nothing else changes;
    * an account whose address is not confirmed (with a password or without): the accept asks for a NEW password and ends
      in the reset path's own change (`Samen.Identity.Reset`): the earlier password never signs in again, every identity
      bound before is retired, every session of the credential is revoked, then the membership is added;
    * the profile an accept writes for an existing account lists the registered address, so auth mail resolves for the
      person in the new organisation;
    * an invitation exists as pending only once its mail was sent, and a send that is refused or fails leaves an
      audit row that says what happened;
    * a resend ends the earlier tokens of the address, and a suspended member is never put back by an invitation;
    * two joins of one credential into one organisation are serialized by the credential claim lock.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Auth.BlindIndex
  alias Samen.Auth.Hasher
  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Delivery.Message
  alias Samen.Identity.AccountCreate
  alias Samen.Identity.Confirm
  alias Samen.Identity.Invite
  alias Samen.Identity.MailRecipient
  alias Samen.Identity.Register
  alias Samen.Scopes.Identity

  @password "correct horse battery staple"
  @new_password "an entirely different passphrase"

  defmodule CapturingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(%Message{} = message, config) do
      send(Application.fetch_env!(:samen_web, :invitation_proof_test_pid), {:mail, message, config})
      {:ok, %{provider_message_id: "captured-#{message.send_id}"}}
    end
  end

  defmodule RefusingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(%Message{} = message, config) do
      send(Application.fetch_env!(:samen_web, :invitation_proof_test_pid), {:mail, message, config})
      {:error, :provider_down}
    end
  end

  defmodule DyingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(%Message{} = message, config) do
      send(Application.fetch_env!(:samen_web, :invitation_proof_test_pid), {:mail, message, config})
      exit(:the_node_stopped)
    end
  end

  setup do
    Application.put_env(:samen_web, :invitation_proof_test_pid, self())
    prev = for k <- [:delivery_env, :delivery_provider, :mail_declared_none], do: {k, Application.get_env(:samen_core, k)}
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    Application.put_env(:samen_core, :delivery_env, :test)

    on_exit(fn ->
      for {k, v} <- prev, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      if prev_worker, do: Application.put_env(:samen_core, EmailWorker, prev_worker), else: Application.delete_env(:samen_core, EmailWorker)
      Application.delete_env(:samen_web, :invitation_proof_test_pid)
    end)

    :ok
  end

  defp use_adapter(adapter) do
    Application.delete_env(:samen_core, :delivery_provider)
    Application.put_env(:samen_core, :delivery_env, :prod)
    Application.put_env(:samen_core, EmailWorker, adapter: adapter, adapter_config: %{})
  end

  defp mods,
    do: %{
      invitation: Identity.Invitation,
      credential: Identity.Credential,
      user: Identity.User,
      membership: Identity.Membership,
      auth_token: Identity.AuthToken,
      user_identity: Identity.UserIdentity,
      session: Identity.Session,
      repo: Repo
    }

  defp register_mods,
    do: %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Repo}

  defp confirm_mods, do: Map.take(mods(), [:credential, :auth_token, :repo, :user_identity, :session])

  defp unique_email, do: "proof-#{System.unique_integer([:positive])}@example.test"

  # A tenant: an org and its (confirmed) owner.
  defp tenant! do
    email = unique_email()
    attrs = %{org_name: "Proof Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "Lovelace", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    {:ok, _} = Confirm.consume(result.raw_verify_token, confirm_mods())
    track(result)
    Map.put(result, :email, email)
  end

  defp track(%{org: org, credential: credential}) do
    with agent when is_pid(agent) <- Process.get(:made) do
      Agent.update(agent, fn m -> %{orgs: [org.id | m.orgs], credentials: [credential.id | m.credentials]} end)
    end

    :ok
  end

  # An account an accept made for `email` is removed with the rest when the test ends.
  defp track_email(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    with agent when is_pid(agent) <- Process.get(:made) do
      Agent.update(agent, &Map.update(&1, :bidx, [bidx], fn l -> [bidx | l] end))
    end

    :ok
  end

  defp col(resource, name), do: Ash.Resource.Info.attribute(resource, name).source |> to_string()
  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)

  defp purge!(%{orgs: orgs, credentials: credentials} = made) do
    made_by_accept =
      for bidx <- Map.get(made, :bidx, []),
          row <- Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false),
          do: row.id

    credentials = credentials ++ made_by_accept
    orgs = Enum.map(orgs, &Ecto.UUID.dump!/1)
    credentials = Enum.map(credentials, &Ecto.UUID.dump!/1)
    users = "SELECT #{col(Identity.User, :id)} FROM #{table(Identity.User)} WHERE #{col(Identity.User, :org_id)} = ANY($1) OR #{col(Identity.User, :credential_id)} = ANY($2)"

    for {sql, params} <- [
          {"DELETE FROM #{table(Identity.Membership)} WHERE #{col(Identity.Membership, :org_id)} = ANY($1) OR #{col(Identity.Membership, :user_id)} IN (#{users})", [orgs, credentials]},
          {"DELETE FROM #{table(Identity.User)} WHERE #{col(Identity.User, :org_id)} = ANY($1) OR #{col(Identity.User, :credential_id)} = ANY($2)", [orgs, credentials]},
          {"DELETE FROM #{table(Identity.Invitation)} WHERE #{col(Identity.Invitation, :org_id)} = ANY($1)", [orgs]},
          {"DELETE FROM #{table(Identity.AuthToken)} WHERE #{col(Identity.AuthToken, :credential_id)} = ANY($1)", [credentials]},
          {"DELETE FROM #{table(Identity.UserIdentity)} WHERE #{col(Identity.UserIdentity, :credential_id)} = ANY($1)", [credentials]},
          {"DELETE FROM #{table(Identity.Session)} WHERE #{col(Identity.Session, :credential_id)} = ANY($1)", [credentials]},
          {"DELETE FROM #{table(Identity.Credential)} WHERE #{col(Identity.Credential, :id)} = ANY($1)", [credentials]},
          {"DELETE FROM #{table(Identity.Org)} WHERE #{col(Identity.Org, :id)} = ANY($1)", [orgs]}
        ] do
      Ecto.Adapters.SQL.query!(Repo, sql, params)
    end

    :ok
  end

  # An account that signed up and never confirmed: a password, `verified_at` empty.
  defp unconfirmed_password_account!(email \\ unique_email()) do
    attrs = %{org_name: "Own Co #{System.unique_integer([:positive])}", first_name: "Bo", last_name: "Peep", email: email, password: @password}
    {:ok, result} = Register.register(attrs, register_mods())
    result |> Map.put(:email, email) |> Map.put(:session, live_session!(result.credential.id))
  end

  # A credential made by an identity provider: no password, `verified_at` empty (or set), with an identity and a session.
  defp passwordless_account!(email \\ unique_email(), verified? \\ false) do
    {:ok, bidx} = BlindIndex.compute(email)

    credential =
      Identity.Credential
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
      |> Ash.Changeset.force_change_attribute(:password_hash, nil)
      |> Ash.Changeset.force_change_attribute(:hash_scheme, nil)
      |> Ash.Changeset.force_change_attribute(:verified_at, if(verified?, do: DateTime.utc_now() |> DateTime.truncate(:second)))
      |> Ash.create!()

    identity =
      Identity.UserIdentity
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:credential_id, credential.id)
      |> Ash.Changeset.force_change_attribute(:provider, :google)
      |> Ash.Changeset.force_change_attribute(:provider_uid, "sub-#{System.unique_integer([:positive])}")
      |> Ash.Changeset.force_change_attribute(:linked_at, DateTime.utc_now())
      |> Ash.create!()

    %{email: email, credential: credential, identity: identity, session: live_session!(credential.id)}
  end

  defp live_session!(credential_id) do
    Identity.Session
    |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:credential_id, credential_id)
    |> Ash.Changeset.force_change_attribute(:token_digest, :crypto.strong_rand_bytes(16) |> Base.encode16())
    |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(60, :day))
    |> Ash.create!()
  end

  defp owner_scope(tenant),
    do: %Samen.Scope{actor: %{id: tenant.user.id, org_id: tenant.org.id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}

  defp invite!(tenant, email, role \\ :member) do
    {:ok, invitation, raw} = Invite.create(mods(), owner_scope(tenant), %{email: email, role: role})
    {invitation, raw}
  end

  defp credential_row(email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Identity.Credential
    |> Ash.Query.filter(email_bidx == ^bidx)
    |> Ash.Query.ensure_selected([:id, :verified_at, :password_hash, :hash_scheme])
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp memberships(credential_id, org_id) do
    users = Identity.User |> Ash.Query.filter(credential_id == ^credential_id and org_id == ^org_id) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false)
    ids = Enum.map(users, & &1.id)

    Identity.Membership
    |> Ash.Query.filter(user_id in ^ids and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:id, :role, :status])
    |> Ash.read!(authorize?: false)
  end

  defp session_revoked?(id) do
    [row] = Identity.Session |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :revoked_at]) |> Ash.read!(authorize?: false)
    not is_nil(row.revoked_at)
  end

  defp identities(credential_id),
    do: Identity.UserIdentity |> Ash.Query.filter(credential_id == ^credential_id) |> Ash.read!(authorize?: false)

  defp status_of(invitation_id) do
    [row] = Identity.Invitation |> Ash.Query.filter(id == ^invitation_id) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
    row.status
  end

  defp events(subject_id), do: Samen.AuditEvent.for_subject(Repo, subject_id) |> Enum.map(& &1.detail)

  # ===========================================================================
  # Decision 1: what accepting proves
  # ===========================================================================

  describe "an address with no account" do
    test "the account is made confirmed, with the password the person sets (positive control of the three cases)" do
      tenant = tenant!()
      email = unique_email()
      {_inv, raw} = invite!(tenant, email)

      assert {:ok, %{case: :new, needs_registration?: true}} = preview_summary(raw)
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @password)

      credential = credential_row(email)
      refute is_nil(credential.verified_at)
      assert Hasher.verify(@password, credential.password_hash, credential.hash_scheme)
      assert [%{role: :member}] = memberships(credential.id, tenant.org.id)
    end
  end

  describe "an account whose address is confirmed" do
    test "the membership is added; the password, the identity and the session are unchanged" do
      tenant = tenant!()
      owner = tenant!()
      {_inv, raw} = invite!(tenant, owner.email, :admin)
      before = credential_row(owner.email)
      session = live_session!(owner.credential.id)

      assert {:ok, %{case: :confirmed, needs_registration?: false}} = preview_summary(raw)
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw)

      after_ = credential_row(owner.email)
      assert after_.password_hash == before.password_hash
      assert after_.verified_at == before.verified_at
      refute session_revoked?(session.id)
      assert [%{role: :admin}] = memberships(owner.credential.id, tenant.org.id)
    end
  end

  describe "an account whose address is not confirmed" do
    test "with a password: the accept asks for a new password and the earlier one never signs in again" do
      tenant = tenant!()
      squatter = unconfirmed_password_account!()
      {_inv, raw} = invite!(tenant, squatter.email)

      assert {:ok, %{case: :unconfirmed, needs_registration?: true}} = preview_summary(raw)
      # without a password nothing is written and the token survives
      assert {:error, :password_required} = Invite.accept(mods(), raw)
      assert is_nil(credential_row(squatter.email).verified_at)
      assert [] = memberships(squatter.credential.id, tenant.org.id)

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @new_password)

      credential = credential_row(squatter.email)
      refute is_nil(credential.verified_at)
      refute Hasher.verify(@password, credential.password_hash, credential.hash_scheme)
      assert Hasher.verify(@new_password, credential.password_hash, credential.hash_scheme)
      assert session_revoked?(squatter.session.id)
      assert [%{role: :member}] = memberships(squatter.credential.id, tenant.org.id)
      assert Enum.any?(events(squatter.credential.id), &(&1 =~ "password_reset" and &1 =~ "by=invitation"))
      assert Enum.any?(events(squatter.credential.id), &(&1 =~ "email_verified"))
    end

    test "without a password (an identity provider's account): the identity is retired, the session revoked" do
      tenant = tenant!()
      sso = passwordless_account!()
      {_inv, raw} = invite!(tenant, sso.email)

      assert {:ok, %{case: :unconfirmed, needs_registration?: true}} = preview_summary(raw)
      assert {:error, :password_required} = Invite.accept(mods(), raw)
      assert [_] = identities(sso.credential.id)

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @new_password)

      credential = credential_row(sso.email)
      refute is_nil(credential.verified_at)
      assert Hasher.verify(@new_password, credential.password_hash, credential.hash_scheme)
      assert [] = identities(sso.credential.id)
      assert session_revoked?(sso.session.id)
      assert [%{role: :member}] = memberships(sso.credential.id, tenant.org.id)
    end

    test "a weak password changes nothing and the token still works (positive control: a good one then joins)" do
      tenant = tenant!()
      squatter = unconfirmed_password_account!()
      {_inv, raw} = invite!(tenant, squatter.email)

      assert {:error, :weak_password} = Invite.accept(mods(), raw, password: "short")
      assert is_nil(credential_row(squatter.email).verified_at)
      refute session_revoked?(squatter.session.id)
      assert [] = memberships(squatter.credential.id, tenant.org.id)

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @new_password)
    end

    test "an accept without the identity resources the proof retires through is refused and writes nothing" do
      tenant = tenant!()
      squatter = unconfirmed_password_account!()
      {inv, raw} = invite!(tenant, squatter.email)

      assert {:error, :identity_mods_missing} = Invite.accept(Map.delete(mods(), :session), raw, password: @new_password)
      assert is_nil(credential_row(squatter.email).verified_at)
      assert status_of(inv.id) == "pending"
    end
  end

  # ===========================================================================
  # Decision 2: the profile lists the address
  # ===========================================================================

  describe "the profile an accept writes" do
    test "lists the registered address, so auth mail resolves for the person in the new organisation" do
      tenant = tenant!()
      # a confirmed credential with no profile anywhere: only the profile the accept writes can carry the address
      account = passwordless_account!(unique_email(), true)
      {_inv, raw} = invite!(tenant, account.email)

      message = %Message{template_id: "password_reset", to_subscriber_id: account.credential.id, send_id: Ecto.UUID.generate(), org_id: nil}
      assert {:error, :recipient_unresolved} = MailRecipient.resolve(message, mods())

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw)
      assert {:ok, address} = MailRecipient.resolve(message, mods())
      assert address == account.email
    end
  end

  # ===========================================================================
  # Decision 3: no pending invitation and no "sent" row without a send
  # ===========================================================================

  describe "sending" do
    test "a sent invitation is pending, audited as sent, and its token joins (positive control)" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      {inv, raw} = invite!(tenant, unique_email())

      assert_receive {:mail, %Message{template_id: "invite"}, %{action_link: link}}, 1_000
      assert link =~ raw
      assert status_of(inv.id) == "pending"
      assert Enum.any?(events(inv.id), &(&1 =~ "invite_sent"))
    end

    test "a provider that refuses: the invitation is not pending, the audit says so, the token is dead" do
      tenant = tenant!()
      use_adapter(RefusingAdapter)
      email = unique_email()

      assert {:error, :provider_refused} = Invite.create(mods(), owner_scope(tenant), %{email: email, role: :member})
      assert_receive {:mail, _message, %{action_link: link}}, 1_000
      raw = link |> String.split("/") |> List.last()

      {:ok, bidx} = BlindIndex.compute(email)
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      assert row.status == "send_failed"
      assert Enum.any?(events(row.id), &(&1 =~ "invite_send_failed" and &1 =~ "cause=provider_refused"))
      refute Enum.any?(events(row.id), &(&1 =~ "invite_sent"))
      assert {:error, :invalid_token} = Invite.accept(mods(), raw, password: @password)
      assert is_nil(credential_row(email))
    end

    test "a send that never answers (the process dies in it): the row is not acceptable and a resend works" do
      tenant = tenant!()
      use_adapter(DyingAdapter)
      email = unique_email()
      scope = owner_scope(tenant)

      {:ok, bidx} = BlindIndex.compute(email)

      pid = spawn(fn -> Invite.create(mods(), scope, %{email: email, role: :member}) end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
      assert_receive {:mail, _message, %{action_link: link}}, 1_000
      raw = link |> String.split("/") |> List.last()

      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      assert row.status == "sending"
      assert {:error, :invalid_token} = Invite.accept(mods(), raw, password: @password)
      refute Enum.any?(events(row.id), &(&1 =~ "invite_sent"))

      use_adapter(CapturingAdapter)
      assert {:ok, new, _raw2} = Invite.resend(mods(), scope, row.id)
      assert status_of(new.id) == "pending"
      assert status_of(row.id) == "revoked"
    end

    test "each cause has its own answer: role, declared no mail, no mail service, member, invited, suspended" do
      tenant = tenant!()
      scope = owner_scope(tenant)
      use_adapter(CapturingAdapter)

      # role: a member cannot invite (and sees no other cause, whatever the address)
      member_scope = put_in(scope.actor.role, :member)
      existing = tenant!()
      assert {:error, reason} = Invite.create(mods(), member_scope, %{email: existing.email, role: :member})
      refute reason in [:already_member, :already_invited, :suspended_member]

      # a member already in the organisation
      {_inv, raw} = invite!(tenant, existing.email)
      {:ok, _} = Invite.accept(mods(), raw)
      assert {:error, :already_member} = Invite.create(mods(), scope, %{email: existing.email, role: :member})

      # an address already invited
      email = unique_email()
      invite!(tenant, email)
      assert {:error, :already_invited} = Invite.create(mods(), scope, %{email: email, role: :member})

      # a suspended member
      suspended = tenant!()
      {_inv, raw} = invite!(tenant, suspended.email)
      {:ok, %{membership: membership}} = Invite.accept(mods(), raw)
      suspend!(membership)
      assert {:error, :suspended_member} = Invite.create(mods(), scope, %{email: suspended.email, role: :member})

      # no mail service: the adapter is not configured
      Application.delete_env(:samen_core, EmailWorker)
      assert {:error, :no_mail_service} = Invite.create(mods(), scope, %{email: unique_email(), role: :member})

      # the deployment declares that it sends no mail: nothing is written
      Application.put_env(:samen_core, :mail_declared_none, true)
      count = invitation_count()
      assert {:error, :mail_declared_none} = Invite.create(mods(), scope, %{email: unique_email(), role: :member})
      assert invitation_count() == count
    end

    test "a refused cause leaves no row behind (the refusals are decided in the create's own transaction)" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      existing = tenant!()
      {_inv, raw} = invite!(tenant, existing.email)
      {:ok, _} = Invite.accept(mods(), raw)
      count = invitation_count()

      assert {:error, :already_member} = Invite.create(mods(), owner_scope(tenant), %{email: existing.email, role: :member})
      assert invitation_count() == count
    end
  end

  defp invitation_count, do: Identity.Invitation |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false) |> length()

  defp suspend!(membership) do
    Identity.Membership
    |> Ash.get!(membership.id, authorize?: false)
    |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false)
    |> Ash.update!()
  end

  # ===========================================================================
  # Decision 4: resend, revoke
  # ===========================================================================

  describe "resend and revoke" do
    test "a resend revokes every earlier live token of the address and mints one new; the old token is refused" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      email = unique_email()
      {first, raw1} = invite!(tenant, email)
      assert {:ok, second, raw2} = Invite.resend(mods(), owner_scope(tenant), first.id)

      refute raw1 == raw2
      assert status_of(first.id) == "revoked"
      assert status_of(second.id) == "pending"
      assert {:error, :revoked} = Invite.accept(mods(), raw1, password: @password)
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw2, password: @password)
    end

    test "a resend that fails leaves the earlier token live" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      {first, raw1} = invite!(tenant, unique_email())
      use_adapter(RefusingAdapter)

      assert {:error, :provider_refused} = Invite.resend(mods(), owner_scope(tenant), first.id)
      assert status_of(first.id) == "pending"
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw1, password: @password)
    end

    test "a member cannot resend and an invitation of another organisation is not found" do
      tenant = tenant!()
      other = tenant!()
      use_adapter(CapturingAdapter)
      {first, _raw} = invite!(tenant, unique_email())

      assert {:error, _} = Invite.resend(mods(), put_in(owner_scope(tenant).actor.role, :member), first.id)
      assert {:error, :not_found} = Invite.resend(mods(), owner_scope(other), first.id)
      assert status_of(first.id) == "pending"
    end
  end

  # ===========================================================================
  # Decision 6: a suspended member is not put back by an invitation
  # ===========================================================================

  describe "a suspended member" do
    test "a token of such a person is refused at accept and nothing reactivates" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      person = tenant!()
      {_inv, raw1} = invite!(tenant, person.email)
      {:ok, %{membership: membership}} = Invite.accept(mods(), raw1)
      # an invitation issued while the person was active, accepted after they were suspended
      {inv2, raw2} = invite!(tenant, unique_email())
      force_email_bidx!(inv2.id, person.email)
      suspend!(membership)

      assert {:error, :suspended_member} = Invite.accept(mods(), raw2)
      assert [%{status: "suspended"}] = memberships(person.credential.id, tenant.org.id)
      assert status_of(inv2.id) == "pending"
    end
  end

  defp force_email_bidx!(invitation_id, email) do
    {:ok, bidx} = BlindIndex.compute(email)

    Identity.Invitation
    |> Ash.get!(invitation_id, authorize?: false)
    |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
    |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
    |> Ash.update!()
  end

  defp preview_summary(raw) do
    with {:ok, %{needs_registration?: n, case: c}} <- Invite.preview(mods(), raw), do: {:ok, %{needs_registration?: n, case: c}}
  end

  # ===========================================================================
  # The reads around the token: what a resend finds, what a preview says, what a spent token can still change
  # ===========================================================================

  describe "the reads around a token" do
    test "a resend on a deployment that sends no mail sends nothing and says why" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      {first, _raw} = invite!(tenant, unique_email())
      Application.put_env(:samen_core, :mail_declared_none, true)

      assert {:error, :mail_declared_none} = Invite.resend(mods(), owner_scope(tenant), first.id)
      assert status_of(first.id) == "pending"
    end

    test "a resend takes the invitation it was asked for, and only one that can be sent again" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      {a, _} = invite!(tenant, unique_email())
      {b, _} = invite!(tenant, unique_email())
      {accepted, raw} = invite!(tenant, unique_email())
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @password)
      assert status_of(accepted.id) == "accepted"

      # an accepted invitation is not found, although others of the organisation could be sent again
      assert {:error, :not_found} = Invite.resend(mods(), owner_scope(tenant), accepted.id)
      assert status_of(a.id) == "pending"
      assert status_of(b.id) == "pending"

      # the one asked for is the one sent again; its neighbour is left alone
      assert {:ok, _new, _raw} = Invite.resend(mods(), owner_scope(tenant), b.id)
      assert status_of(b.id) == "revoked"
      assert status_of(a.id) == "pending"
    end

    test "the token is 43 url-safe characters with no padding" do
      tenant = tenant!()
      {_inv, raw} = invite!(tenant, unique_email())
      assert raw =~ ~r/\A[A-Za-z0-9_-]{43}\z/
    end

    test "a pending invitation past its expiry previews as expired" do
      tenant = tenant!()
      {inv, raw} = invite!(tenant, unique_email())
      assert {:ok, _} = Invite.preview(mods(), raw)

      Identity.Invitation
      |> Ash.get!(inv.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second))
      |> Ash.update!()

      assert {:error, :expired} = Invite.preview(mods(), raw)
    end

    test "a spent token whose expiry has passed stays accepted: a second accept changes nothing" do
      tenant = tenant!()
      {inv, raw} = invite!(tenant, unique_email())
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw, password: @password)

      Identity.Invitation
      |> Ash.get!(inv.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:expires_at, DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second))
      |> Ash.update!()

      assert {:error, :already_accepted} = Invite.accept(mods(), raw, password: @password)
      assert status_of(inv.id) == "accepted"
    end

    test "a member's revoke is a policy refusal, not 'not found'; an admin's revokes it" do
      tenant = tenant!()
      {inv, _raw} = invite!(tenant, unique_email())
      member_scope = put_in(owner_scope(tenant).actor.role, :member)

      assert {:error, reason} = Invite.revoke(mods(), member_scope, inv.id)
      refute reason == :not_found
      assert status_of(inv.id) == "pending"

      assert {:ok, _} = Invite.revoke(mods(), owner_scope(tenant), inv.id)
      assert status_of(inv.id) == "revoked"
    end
  end

  describe "an address that has an account by the time a second token for it is accepted" do
    test "a second token for the address, with a password, joins the account that exists and the first password stands" do
      tenant = tenant!()
      email = unique_email()
      {a, raw_a} = invite!(tenant, unique_email())
      {b, raw_b} = invite!(tenant, unique_email())
      force_email_bidx!(a.id, email)
      force_email_bidx!(b.id, email)

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw_a, password: @password)
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw_b, password: @new_password)
      credential = credential_row(email)
      assert Hasher.verify(@password, credential.password_hash, credential.hash_scheme)
      refute Hasher.verify(@new_password, credential.password_hash, credential.hash_scheme)
      assert [_one] = memberships(credential.id, tenant.org.id)
    end
  end

  # ===========================================================================
  # A status write is conditional on the status it expects
  # ===========================================================================

  describe "status writes cannot overwrite each other" do
    defp flip_status!(bidx, from, to) do
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx and status == ^from) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false)

      row
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:status, to)
      |> Ash.update!()
    end

    test "a settle that finds its row revoked writes nothing, and the inviter is told the mail was sent and not recorded" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      email = unique_email()
      {:ok, bidx} = BlindIndex.compute(email)
      hook = fn -> flip_status!(bidx, "sending", "revoked") end

      assert {:error, :sent_not_recorded} = Invite.create(Map.put(mods(), :before_status_write, hook), owner_scope(tenant), %{email: email, role: :member})
      assert_receive {:mail, _message, %{action_link: link}}, 1_000
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      # never `pending`: the row is not acceptable, and no `invite_sent` was audited
      refute row.status == "pending"
      raw = link |> String.split("/") |> List.last()
      assert {:error, :invalid_token} = Invite.accept(mods(), raw, password: @password)
      refute Enum.any?(events(row.id), &(&1 =~ "invite_sent"))
    end

    test "a send that went out and could not be recorded leaves a row that can be sent again" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      email = unique_email()
      {:ok, bidx} = BlindIndex.compute(email)
      hook = fn -> flip_status!(bidx, "sending", "send_failed") end

      assert {:error, :sent_not_recorded} = Invite.create(Map.put(mods(), :before_status_write, hook), owner_scope(tenant), %{email: email, role: :member})
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      refute row.status == "pending"
      assert Samen.Web.Settings.Invitations.cause_message(:sent_not_recorded) =~ "mail was sent but could not be recorded"

      assert {:ok, new, _raw} = Invite.resend(mods(), owner_scope(tenant), row.id)
      assert status_of(new.id) == "pending"
      assert status_of(row.id) == "revoked"
    end

    test "a supersede that finds the older row accepted after its read leaves it accepted" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      {first, raw_first} = invite!(tenant, unique_email())

      # the first status write of a resend is the new row's settle; the second is the older row's revoke
      hook = fn ->
        n = Process.get(:status_writes, 0) + 1
        Process.put(:status_writes, n)
        if n == 2, do: {:ok, %{status: :joined}} = Invite.accept(mods(), raw_first, password: @password)
        :ok
      end

      assert {:ok, new, _raw} = Invite.resend(Map.put(mods(), :before_status_write, hook), owner_scope(tenant), first.id)
      assert status_of(first.id) == "accepted"
      assert status_of(new.id) == "pending"
    end
  end

  describe "a settle that raises, a link that is opened, a case that changed" do
    test "a settle that raises after the mail went out answers :sent_not_recorded and leaves a row that can be sent again" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      email = unique_email()
      {:ok, bidx} = BlindIndex.compute(email)
      hook = fn -> raise "the settle failed" end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :sent_not_recorded} = Invite.create(Map.put(mods(), :before_status_write, hook), owner_scope(tenant), %{email: email, role: :member})
        end)

      assert log =~ "RuntimeError"
      assert_receive {:mail, _message, _config}, 1_000
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      assert row.status == "sending"
      refute Enum.any?(events(row.id), &(&1 =~ "invite_sent"))

      assert {:ok, new, _raw} = Invite.resend(mods(), owner_scope(tenant), row.id)
      assert status_of(new.id) == "pending"
      assert status_of(row.id) == "revoked"
    end

    test "a suspended member who opens the link is told so at the preview, and nothing changes" do
      tenant = tenant!()
      use_adapter(CapturingAdapter)
      person = tenant!()
      {_inv, raw1} = invite!(tenant, person.email)
      {:ok, %{membership: membership}} = Invite.accept(mods(), raw1)
      {inv2, raw2} = invite!(tenant, unique_email())
      force_email_bidx!(inv2.id, person.email)
      suspend!(membership)

      assert {:error, :suspended_member} = Invite.preview(mods(), raw2)
      assert status_of(inv2.id) == "pending"
      assert [%{status: "suspended"}] = memberships(person.credential.id, tenant.org.id)
    end

    test "when the case the preview read and the case under the lock disagree, no password is asked for and nothing is written" do
      tenant = tenant!()
      person = tenant!()
      {inv, raw} = invite!(tenant, person.email)
      assert {:ok, %{case: :confirmed}} = Invite.preview(mods(), raw)

      # the account stops being confirmed between the preview and the lock
      hook = fn ->
        Identity.Credential
        |> Ash.get!(person.credential.id, authorize?: false)
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:verified_at, nil)
        |> Ash.update!()
      end

      assert {:error, :password_required} = Invite.accept(Map.put(mods(), :after_address_lock, hook), raw)
      assert status_of(inv.id) == "pending"
      assert [] = memberships(person.credential.id, tenant.org.id)
    end
  end

  # ===========================================================================
  # Decision 7: joins are serialized per credential
  # ===========================================================================

  describe "joins serialized by the credential claim lock (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)

      # The rows these tests commit are removed when they end (other tests count organisations and credentials): the
      # organisations and credentials `tenant!/0` made, and what refers to them.
      {:ok, agent} = Agent.start(fn -> %{orgs: [], credentials: []} end)
      Process.put(:made, agent)
      on_exit(fn ->
        purge!(Agent.get(agent, & &1))
        Agent.stop(agent)
      end)

      :ok
    end

    defp lock_error?(id) do
      sql =
        "SELECT #{id_column()} FROM #{AshPostgres.DataLayer.Info.table(Identity.Credential)} WHERE #{id_column()} = $1 FOR NO KEY UPDATE NOWAIT"

      case Ecto.Adapters.SQL.query(Repo, sql, [Ecto.UUID.dump!(id)]) do
        {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> true
        {:ok, _} -> false
      end
    end

    defp id_column, do: Ash.Resource.Info.attribute(Identity.Credential, :id).source |> to_string()

    defp use_adapter_committed, do: Application.put_env(:samen_core, :delivery_env, :test)

    defp row_bidx(id) do
      [row] = Identity.Invitation |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:id, :email_bidx]) |> Ash.read!(authorize?: false)
      row.email_bidx
    end

    # Runs `fun` (given a `hold` function that parks it, the claim lock held, until released) in a process of its own and
    # returns once it is parked. The wait is on the message the process sends from inside its transaction, not on time.
    defp hold_inside(fun) do
      parent = self()

      task =
        Task.async(fn ->
          fun.(fn ->
            send(parent, {:held, self()})

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive {:held, holder}, 10_000
      {task, holder}
    end

    test "an accept holds the credential's claim lock from its read to its commit; before and after it the row is free" do
      tenant = tenant!()
      person = tenant!()
      {_a, raw} = invite!(tenant, person.email)
      refute lock_error?(person.credential.id)

      {task, holder} = hold_inside(fn hold -> Invite.accept(Map.put(mods(), :after_lock, hold), raw) end)
      assert lock_error?(person.credential.id)
      send(holder, :go)
      assert {:ok, %{status: :joined}} = Task.await(task, 30_000)
      refute lock_error?(person.credential.id)
    end

    test "a server command holds the credential's claim lock from its read to its commit" do
      tenant = tenant!()
      person = tenant!()
      refute lock_error?(person.credential.id)

      {task, holder} =
        hold_inside(fn hold -> AccountCreate.join(person.email, tenant.org, :member, Map.put(mods(), :after_lock, hold)) end)

      assert lock_error?(person.credential.id)
      send(holder, :go)
      assert {:ok, :added} = Task.await(task, 30_000)
      refute lock_error?(person.credential.id)
    end

    test "a settle takes the address lock before any row; two resends of one address leave exactly one token live" do
      tenant = tenant!()
      use_adapter_committed()
      {first, _raw} = invite!(tenant, unique_email())
      scope = owner_scope(tenant)
      bidx = row_bidx(first.id)
      key = "#{tenant.org.id}:#{bidx}"

      row_probe = fn id ->
        sql = "SELECT #{col(Identity.Invitation, :id)} FROM #{table(Identity.Invitation)} WHERE #{col(Identity.Invitation, :id)} = $1 FOR UPDATE NOWAIT"

        case Ecto.Adapters.SQL.query(Repo, sql, [Ecto.UUID.dump!(id)]) do
          {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> :locked
          {:ok, _} -> :free
        end
      end

      addr_probe = fn -> Repo.transaction(fn -> Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 1))", [key]).rows end) end

      {r1, holder} = hold_inside(fn hold -> Invite.resend(Map.put(mods(), :after_settle_lock, hold), scope, first.id) end)
      # the settle holds the address lock and has locked no row yet: the order is the address, then the rows
      assert {:ok, [[false]]} = addr_probe.()
      rows = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false)
      assert length(rows) == 2
      assert Enum.all?(rows, &(row_probe.(&1.id) == :free))
      send(holder, :go)
      assert {:ok, a, _} = Task.await(r1, 30_000)
      assert {:ok, [[true]]} = addr_probe.()

      assert {:ok, b, _} = Invite.resend(mods(), scope, a.id)
      statuses = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      assert Enum.sort(Enum.map(statuses, & &1.status)) == ["pending", "revoked", "revoked"]
      assert Enum.find(statuses, &(&1.status == "pending")).id == b.id
    end

    test "a settle holds its row under FOR UPDATE from the read to its write: pending, then revoked by a resend, never an overwrite" do
      tenant = tenant!()
      email = unique_email()
      scope = owner_scope(tenant)
      {:ok, bidx} = BlindIndex.compute(email)

      probe = fn id ->
        sql = "SELECT #{col(Identity.Invitation, :id)} FROM #{table(Identity.Invitation)} WHERE #{col(Identity.Invitation, :id)} = $1 FOR UPDATE NOWAIT"

        case Ecto.Adapters.SQL.query(Repo, sql, [Ecto.UUID.dump!(id)]) do
          {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> :locked
          {:ok, _} -> :free
        end
      end

      {task, holder} = hold_inside(fn hold -> Invite.create(Map.put(mods(), :after_status_read, hold), scope, %{email: email, role: :member}) end)
      [row] = Identity.Invitation |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id, :status]) |> Ash.read!(authorize?: false)
      assert row.status == "sending"
      assert probe.(row.id) == :locked
      send(holder, :go)
      assert {:ok, inv, _raw} = Task.await(task, 30_000)
      assert probe.(row.id) == :free
      assert status_of(inv.id) == "pending"

      assert {:ok, new, _} = Invite.resend(mods(), scope, inv.id)
      assert status_of(inv.id) == "revoked"
      assert status_of(new.id) == "pending"
    end

    test "a create holds the organisation-and-address lock from before its check to its commit; free before and after" do
      tenant = tenant!()
      email = unique_email()
      {:ok, bidx} = BlindIndex.compute(email)
      key = "#{tenant.org.id}:#{bidx}"
      probe = fn -> Repo.transaction(fn -> Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 1))", [key]).rows end) end
      assert {:ok, [[true]]} = probe.()

      {task, holder} = hold_inside(fn hold -> Invite.create(Map.put(mods(), :after_invite_lock, hold), owner_scope(tenant), %{email: email, role: :member}) end)
      assert {:ok, [[false]]} = probe.()
      send(holder, :go)
      assert {:ok, _inv, _raw} = Task.await(task, 30_000)
      assert {:ok, [[true]]} = probe.()
      assert {:error, :already_invited} = Invite.create(mods(), owner_scope(tenant), %{email: email, role: :member})
    end

    test "an accept holds the address lock while it decides whether the address has an account; free before and after" do
      tenant = tenant!()
      email = unique_email()
      {_inv, raw} = invite!(tenant, email)
      track_email(email)
      {:ok, bidx} = BlindIndex.compute(email)
      probe = fn -> Repo.transaction(fn -> Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [bidx]).rows end) end
      assert {:ok, [[true]]} = probe.()

      {task, holder} = hold_inside(fn hold -> Invite.accept(Map.put(mods(), :after_address_lock, hold), raw, password: @password) end)
      assert {:ok, [[false]]} = probe.()
      send(holder, :go)
      assert {:ok, %{status: :joined}} = Task.await(task, 30_000)
      assert {:ok, [[true]]} = probe.()
    end

    test "two tokens for one NEW address accepted at once: one account; the second joins or is refused cleanly, and a refused invitation stays pending" do
      tenant = tenant!()
      email = unique_email()
      {a, raw_a} = invite!(tenant, unique_email())
      {b, raw_b} = invite!(tenant, unique_email())
      force_email_bidx!(a.id, email)
      force_email_bidx!(b.id, email)
      track_email(email)
      parent = self()

      for raw <- [raw_a, raw_b] do
        spawn(fn -> send(parent, {:accepted, raw, Invite.accept(mods(), raw, password: @password)}) end)
      end

      results =
        for _ <- 1..2 do
          assert_receive {:accepted, raw, result}, 60_000
          {raw, result}
        end

      # Whoever runs second either sees the account by now (the confirmed case: it joins and its password is not used) or
      # met the window between its read and the first's commit (`:address_taken`, nothing written). Never a crash.
      assert Enum.any?(results, &match?({_, {:ok, %{status: :joined}}}, &1))
      assert Enum.all?(results, fn {_, r} -> match?({:ok, %{status: :joined}}, r) or r == {:error, :address_taken} end)

      credential = credential_row(email)
      assert [_one] = memberships(credential.id, tenant.org.id)
      {:ok, bidx} = BlindIndex.compute(email)
      assert Identity.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false) |> length() == 1

      for {raw, {:error, :address_taken}} <- results do
        row = if raw == raw_a, do: a, else: b
        assert status_of(row.id) == "pending"
        assert {:ok, %{case: :confirmed}} = Invite.preview(mods(), raw)
      end
    end

    test "after the one join, a second join of the same credential into the same organisation adds no membership" do
      tenant = tenant!()
      person = tenant!()
      {_a, raw_a} = invite!(tenant, person.email)
      {b, raw_b} = invite!(tenant, unique_email())
      force_email_bidx!(b.id, person.email)

      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw_a)
      assert {:ok, %{status: :joined}} = Invite.accept(mods(), raw_b)
      assert {:error, :other_role} = AccountCreate.join(person.email, tenant.org, :member, mods())
      assert [_one] = memberships(person.credential.id, tenant.org.id)
    end
  end

  # ---------------------------------------------------------------------------------------------------------
  # The operator's owner invitation (`Invite.create_for_account/4`): one live invitation per account, an account with
  # no membership of any status, one lock per account.
  # ---------------------------------------------------------------------------------------------------------
  describe "the operator's owner invitation" do
    defp operator_actor_scope(tenant),
      do: %Samen.Scope{actor: %{id: tenant.user.id, org_id: tenant.org.id, role: :member, kind: :tenant, plane: :tenant, verified?: true}}

    defp owner_mods, do: Map.put(mods(), :org, Identity.Org)

    # An account the operator opened: an org filed under the operator's org.
    defp account!(operator) do
      org = Identity.Org |> Ash.Changeset.for_create(:create, %{name: "Acct #{System.unique_integer([:positive])}"}, authorize?: false) |> Ash.create!()

      org =
        org
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:org_id, operator.org.id)
        |> Ash.update!()

      with agent when is_pid(agent) <- Process.get(:made), do: Agent.update(agent, fn m -> %{m | orgs: [org.id | m.orgs]} end)
      org
    end

    defp live_statuses(account_id) do
      Identity.Invitation
      |> Ash.Query.filter(org_id == ^account_id)
      |> Ash.Query.ensure_selected([:id, :status])
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.status in ["pending", "sending", "send_failed"]))
    end

    test "RED: an account with a membership of ANY status is refused; CONTROL: one with none is invited" do
      use_adapter(CapturingAdapter)
      operator = tenant!()
      scope = operator_actor_scope(operator)

      for status <- ["active", "suspended", "removed"] do
        account = account!(operator)
        person = tenant!()
        [membership] = Identity.Membership |> Ash.Query.filter(user_id == ^person.user.id) |> Ash.read!(authorize?: false)

        membership
        |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
        |> Ash.Changeset.force_change_attribute(:org_id, account.id)
        |> Ash.Changeset.force_change_attribute(:status, status)
        |> Ash.update!()

        assert {:error, _} = Invite.create_for_account(owner_mods(), scope, account.id, unique_email()), "#{status} membership must refuse"
        assert live_statuses(account.id) == []
      end

      assert {:ok, %{role: :owner}, _raw} = Invite.create_for_account(owner_mods(), scope, account!(operator).id, unique_email())
    end

    test "a re-invite after a failed send works, and each re-invite leaves exactly one live invitation" do
      operator = tenant!()
      scope = operator_actor_scope(operator)
      account = account!(operator)

      use_adapter(RefusingAdapter)
      assert {:error, :provider_refused} = Invite.create_for_account(owner_mods(), scope, account.id, unique_email())
      assert [%{status: "send_failed"}] = live_statuses(account.id)

      use_adapter(CapturingAdapter)
      assert {:ok, second, _} = Invite.create_for_account(owner_mods(), scope, account.id, unique_email())
      assert [%{id: id}] = live_statuses(account.id)
      assert id == second.id

      assert {:ok, third, _} = Invite.create_for_account(owner_mods(), scope, account.id, unique_email())
      assert [%{id: id}] = live_statuses(account.id)
      assert id == third.id
      assert Identity.Invitation |> Ash.Query.filter(org_id == ^account.id) |> Ash.count!(authorize?: false) == 3
    end
  end

  describe "the operator's owner invitation: one lock per account (committed rows)" do
    setup do
      Samen.TestSandbox.auto!(Repo)
      {:ok, agent} = Agent.start(fn -> %{orgs: [], credentials: []} end)
      Process.put(:made, agent)

      on_exit(fn ->
        purge!(Agent.get(agent, & &1))
        Agent.stop(agent)
      end)

      :ok
    end

    defp hold(fun) do
      parent = self()

      task =
        Task.async(fn ->
          fun.(fn ->
            send(parent, {:held, self()})

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive {:held, holder}, 10_000
      {task, holder}
    end

    test "the send's settle holds the account's lock while it records the invitation and revokes the earlier ones; free after" do
      use_adapter(CapturingAdapter)
      operator = tenant!()
      scope = operator_actor_scope(operator)
      account = account!(operator)
      key = "#{account.id}:operator-owner"
      probe = fn -> Repo.transaction(fn -> Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 1))", [key]).rows end) end
      assert {:ok, first, _} = Invite.create_for_account(owner_mods(), scope, account.id, unique_email())

      {task, holder} = hold(fn hold -> Invite.create_for_account(Map.put(owner_mods(), :after_settle_lock, hold), scope, account.id, unique_email()) end)
      assert {:ok, [[false]]} = probe.()
      send(holder, :go)
      assert {:ok, second, _} = Task.await(task, 30_000)
      assert {:ok, [[true]]} = probe.()
      assert Enum.map(live_statuses(account.id), & &1.id) == [second.id]
      refute first.id == second.id
    end

    test "a create holds the account's lock from before its check to its commit; free before and after" do
      use_adapter(CapturingAdapter)
      operator = tenant!()
      scope = operator_actor_scope(operator)
      account = account!(operator)
      key = "#{account.id}:operator-owner"
      probe = fn -> Repo.transaction(fn -> Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 1))", [key]).rows end) end
      assert {:ok, [[true]]} = probe.()

      {task, holder} = hold(fn hold -> Invite.create_for_account(Map.put(owner_mods(), :after_invite_lock, hold), scope, account.id, unique_email()) end)
      assert {:ok, [[false]]} = probe.()
      send(holder, :go)
      assert {:ok, _inv, _raw} = Task.await(task, 30_000)
      assert {:ok, [[true]]} = probe.()
    end
  end
end
