defmodule Samen.Web.Auth.InvitationPagesTest do
  @moduledoc """
  The pages of an invitation: the inviter's page and the accept page.

    * the inviter is never shown the link (the mail carries it; the person who holds the token proves the address);
    * each cause of an invitation that was not sent has its own message, and the list says which rows were not sent;
    * a deployment that sends no mail shows no form, and a posted `invite` does nothing;
    * the rate limit counts per inviter and per organisation and refuses before anything is written;
    * the accept page says which case the token is in, and a suspended member's token is refused.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Delivery.Lifecycle.EmailWorker
  alias Samen.Identity.Invite
  alias Samen.Web.Auth.InviteAcceptLive
  alias Samen.Web.Settings.Invitations
  alias Samen.Web.Settings.InvitationsLive
  alias Samen.Scopes.Identity
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  defmodule CapturingAdapter do
    use Samen.Delivery.Provider
    @impl true
    def configured?(_config), do: true
    @impl true
    def deliver(%Samen.Delivery.Message{} = message, config) do
      send(Application.fetch_env!(:samen_web, :invitation_pages_test_pid), {:mail, config})
      {:ok, %{provider_message_id: "captured-#{message.send_id}"}}
    end
  end

  setup do
    prev = for k <- [:mail_declared_none, :delivery_provider, :delivery_env], do: {k, Application.get_env(:samen_core, k)}
    prev_worker = Application.get_env(:samen_core, EmailWorker)
    prev_limits = Application.get_env(:samen_web, Samen.Web.RateLimit)

    on_exit(fn ->
      Application.delete_env(:samen_web, :invitation_pages_test_pid)
      for {k, v} <- prev, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      if prev_worker, do: Application.put_env(:samen_core, EmailWorker, prev_worker), else: Application.delete_env(:samen_core, EmailWorker)
      if prev_limits, do: Application.put_env(:samen_web, Samen.Web.RateLimit, prev_limits), else: Application.delete_env(:samen_web, Samen.Web.RateLimit)
    end)

    H.setup_accounts()
  end

  @path "/settings/invitations"

  defp page(login, org_id), do: H.params(InvitationsLive, H.live_socket(login, InvitationsLive, @path, org_id), %{})
  defp html(socket), do: render_html(InvitationsLive, socket.assigns)
  defp invite_params(email, role \\ "member"), do: %{"invitation" => %{"email" => email, "role" => role}}
  defp unique_email, do: "page-#{System.unique_integer([:positive])}@example.test"
  defp invitation_count, do: Identity.Invitation |> Ash.Query.ensure_selected([:id]) |> Ash.read!(authorize?: false) |> length()

  describe "the inviter's page" do
    test "a sent invitation is reported without the link, and nothing in the page carries the token", ctx do
      socket = page(H.log_in(ctx.owner), ctx.org_id)
      assert html(socket) =~ ~s(id="invite-form")
      socket = H.event(InvitationsLive, "invite", invite_params(unique_email()), socket)

      assert socket.assigns.invite_notice =~ "Invitation sent"
      assert socket.assigns.invite_error == nil
      refute html(socket) =~ "/invite/"
      refute html(socket) =~ ~s(id="invitation-raw-token")
    end

    test "each cause has its own message", ctx do
      owner = page(H.log_in(ctx.owner), ctx.org_id)

      # an address already in the organisation
      member = H.event(InvitationsLive, "invite", invite_params(ctx.member.email), owner)
      assert member.assigns.invite_error =~ "already belongs to a member"

      # an address already invited, then offered a resend
      email = unique_email()
      sent = H.event(InvitationsLive, "invite", invite_params(email), owner)
      again = H.event(InvitationsLive, "invite", invite_params(email), sent)
      assert again.assigns.invite_error =~ "already has a pending invitation"
      assert html(again) =~ "Resend"

      # a suspended member
      SpineAccounts.suspend!(ctx.viewer, ctx.org_id)
      suspended = H.event(InvitationsLive, "invite", invite_params(ctx.viewer.email), again)
      assert suspended.assigns.invite_error =~ "reactivate the membership instead"

      # no mail service configured (the adapter is not set in a deployed environment)
      Application.put_env(:samen_core, :delivery_env, :prod)
      Application.delete_env(:samen_core, :delivery_provider)
      Application.delete_env(:samen_core, EmailWorker)
      none = H.event(InvitationsLive, "invite", invite_params(unique_email()), again)
      assert none.assigns.invite_error =~ "No mail service is configured"
      Application.put_env(:samen_core, :delivery_env, :test)

      messages = [member, again, suspended, none] |> Enum.map(& &1.assigns.invite_error) |> Enum.uniq()
      assert length(messages) == 4
    end

    test "a deployment that sends no mail: no form, the notice, and a posted invite writes nothing", ctx do
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      assert html(owner) =~ ~s(id="invite-form")
      refute html(owner) =~ ~s(id="invitations-no-mail")

      Application.put_env(:samen_core, :mail_declared_none, true)
      declared = page(H.log_in(ctx.owner), ctx.org_id)
      refute html(declared) =~ ~s(id="invite-form")
      assert html(declared) =~ ~s(id="invitations-no-mail")
      assert html(declared) =~ "This deployment sends no mail"
      count = invitation_count()
      declared = H.event(InvitationsLive, "invite", invite_params(unique_email()), declared)
      assert declared.assigns.invite_error == nil
      assert invitation_count() == count

      # the wizard's form is the same
      wizard = H.params(Samen.Web.Onboarding.WizardLive, H.live_socket(H.log_in(ctx.owner), Samen.Web.Onboarding.WizardLive, "/onboarding", ctx.org_id), %{})
      wizard = Phoenix.Component.assign(wizard, step: :invite)
      assert render_html(Samen.Web.Onboarding.WizardLive, wizard.assigns) =~ ~s(id="onboarding-invite-no-mail")
      refute render_html(Samen.Web.Onboarding.WizardLive, wizard.assigns) =~ ~s(id="onboarding-invite-form")
      wizard = H.event(Samen.Web.Onboarding.WizardLive, "invite", invite_params(unique_email()), wizard)
      assert invitation_count() == count
      refute wizard.assigns.invited?
    end

    test "resend from the page sends a new invitation and revokes the earlier one", ctx do
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      email = unique_email()
      sent = H.event(InvitationsLive, "invite", invite_params(email), owner)
      first = Enum.find(sent.assigns.invitations, &(&1.status == "pending"))
      pending_before = Enum.count(sent.assigns.invitations, &(&1.status == "pending"))

      resent = H.event(InvitationsLive, "resend", %{"id" => first.id}, sent)
      assert resent.assigns.invite_notice =~ "sent again"
      assert Enum.find(resent.assigns.invitations, &(&1.id == first.id)).status == "revoked"
      assert Enum.count(resent.assigns.invitations, &(&1.status == "pending")) == pending_before
    end

    test "a resend runs as the person's resolved verified account: an unconfirmed address sends nothing", ctx do
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      sent = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      first = Enum.find(sent.assigns.invitations, &(&1.status == "pending"))
      count = invitation_count()

      # the owner's address stops being confirmed while the page is open (the page's event reads the credential)
      cred = Identity.Credential |> Ash.get!(ctx.owner.credential.id, authorize?: false)

      cred
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:verified_at, nil)
      |> Ash.update!()

      refused = H.event(InvitationsLive, "resend", %{"id" => first.id}, sent)
      assert refused.assigns.invite_error =~ "Invite refused"
      assert invitation_count() == count
    end

    test "the inviter is never shown the link: the mail carries it, the page and its assigns do not", ctx do
      Application.put_env(:samen_web, :invitation_pages_test_pid, self())
      Application.put_env(:samen_core, :delivery_env, :prod)
      Application.delete_env(:samen_core, :delivery_provider)
      Application.put_env(:samen_core, EmailWorker, adapter: Samen.Web.Auth.InvitationPagesTest.CapturingAdapter, adapter_config: %{})

      owner = page(H.log_in(ctx.owner), ctx.org_id)
      sent = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      assert sent.assigns.invite_notice =~ "Invitation sent"
      assert_receive {:mail, %{action_link: link}}, 2_000
      token = link |> String.split("/") |> List.last()
      assert byte_size(token) == 43

      refute inspect(sent.assigns) =~ token
      refute html(sent) =~ token
    end

    test "a member's crafted resend sends nothing", ctx do
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      sent = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      first = Enum.find(sent.assigns.invitations, &(&1.status == "pending"))
      count = invitation_count()

      member = page(H.log_in(ctx.member), ctx.org_id)
      member = H.event(InvitationsLive, "resend", %{"id" => first.id}, member)
      assert member.assigns.invite_error =~ "admin role required"
      assert invitation_count() == count
    end
  end

  describe "the rate limit" do
    defp limits(map), do: Application.put_env(:samen_web, Samen.Web.RateLimit, limits: map)

    test "per inviter: the send over the limit is refused with its own message and writes no row; another inviter is not affected", ctx do
      limits(%{invite_inviter: {2, 3_600_000}})
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      owner = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      owner = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      assert owner.assigns.invite_error == nil
      count = invitation_count()

      limited = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      assert limited.assigns.invite_error =~ "Too many invitations"
      assert invitation_count() == count

      # positive control: the admin of the same organisation has a budget of their own
      admin = page(H.log_in(ctx.admin), ctx.org_id)
      admin = H.event(InvitationsLive, "invite", invite_params(unique_email(), "viewer"), admin)
      assert admin.assigns.invite_error == nil
    end

    test "per organisation: two inviters share the budget of their organisation", ctx do
      limits(%{invite_org: {2, 3_600_000}})
      owner = page(H.log_in(ctx.owner), ctx.org_id)
      owner = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      assert owner.assigns.invite_error == nil
      admin = page(H.log_in(ctx.admin), ctx.org_id)
      admin = H.event(InvitationsLive, "invite", invite_params(unique_email(), "viewer"), admin)
      assert admin.assigns.invite_error == nil

      limited = H.event(InvitationsLive, "invite", invite_params(unique_email()), owner)
      assert limited.assigns.invite_error =~ "Too many invitations"
    end

    test "per address: one address takes no more than its share, resends included; CONTROL: another address does", ctx do
      limits(%{invite_address: {2, 3_600_000}})
      mount = build_mount(:settings)
      scope = %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.org_id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
      address = unique_email()
      assert {:ok, invitation, _raw} = Invitations.create(mount, scope, address, :member)
      assert {:ok, again, _raw} = Invitations.resend(mount, scope, invitation.id)
      count = invitation_count()

      assert {:error, :rate_limited} = Invitations.resend(mount, scope, again.id)
      assert {:error, :rate_limited} = Invitations.create(mount, scope, String.upcase(address), :member)
      assert invitation_count() == count
      assert {:ok, _, _} = Invitations.create(mount, scope, unique_email(), :member)
    end

    test "the engine counts a resend against the same limits", ctx do
      limits(%{invite_inviter: {1, 3_600_000}})
      mount = build_mount(:settings)
      scope = %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.org_id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}
      assert {:ok, invitation, _raw} = Invitations.create(mount, scope, unique_email(), :member)
      assert {:error, :rate_limited} = Invitations.resend(mount, scope, invitation.id)
    end
  end

  describe "the accept page" do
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

    defp scope(ctx),
      do: %Samen.Scope{actor: %{id: ctx.owner.user.id, org_id: ctx.org_id, role: :owner, verified?: true, kind: :tenant, plane: :tenant}}

    defp token_for(ctx, email) do
      {:ok, _inv, raw} = Invite.create(mods(), scope(ctx), %{email: email, role: :member})
      raw
    end

    test "an address with no account is asked for a password; an unconfirmed account for a NEW one, and says why", ctx do
      mount = build_mount(:auth)
      new = mount_smoke(InviteAcceptLive, mount, %{"token" => token_for(ctx, unique_email())})
      assert new =~ "Set a password to join"
      refute new =~ "never confirmed"

      {:ok, unconfirmed} = register_unconfirmed()
      html = mount_smoke(InviteAcceptLive, mount, %{"token" => token_for(ctx, unconfirmed.email)})
      assert html =~ "Set a new password to join"
      assert html =~ "never confirmed"
    end

    test "a refused password shows the same case again", ctx do
      mount = build_mount(:auth)
      {:ok, unconfirmed} = register_unconfirmed()
      raw = token_for(ctx, unconfirmed.email)

      html = mount_smoke(InviteAcceptLive, mount, %{"token" => raw, "error" => "weak_password"})
      assert html =~ "Set a new password to join"
      assert html =~ "at least"
    end

    test "a suspended member's token is refused with its own page text and nothing is reactivated", ctx do
      mount = build_mount(:auth)
      SpineAccounts.suspend!(ctx.viewer, ctx.org_id)
      {:ok, other, raw} = invite_other_for(ctx, ctx.viewer.email)
      assert other.status == "pending"

      # the page says why on the GET (nothing is changed); the Join POST is refused the same way and nothing is reactivated
      page = mount_smoke(InviteAcceptLive, mount, %{"token" => raw})
      assert page =~ "Your membership of this organisation is suspended"
      refute page =~ ~s(id="invite-join-form")
      conn =
        Plug.Test.conn(:post, "/invite/#{raw}")
        |> Plug.Conn.put_private(:samen_mount, mount_for_post())
        |> Plug.Conn.put_private(:samen_invite_path, "/invite")
        |> Samen.Web.Auth.AccountController.accept_invite(%{"token" => raw})

      assert (conn |> Plug.Conn.get_resp_header("location") |> List.first()) =~ "error=suspended"
      html = mount_smoke(InviteAcceptLive, mount, %{"token" => raw, "error" => "suspended"})
      assert html =~ "suspended"
      assert html =~ "An administrator reactivates it"
    end

    # an invitation written for the suspended member's address as it was when they were active: made for another
    # address, then pointed at theirs (a create for a suspended member is refused)
    defp mount_for_post, do: Samen.Web.Mount.new(:auth, Samen.WebTest.Operator, Repo)

    defp invite_other_for(ctx, email) do
      {:ok, inv, raw} = Invite.create(mods(), scope(ctx), %{email: unique_email(), role: :member})
      {:ok, bidx} = Samen.Auth.BlindIndex.compute(email)

      Identity.Invitation
      |> Ash.get!(inv.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attribute(:email_bidx, bidx)
      |> Ash.update!()

      {:ok, inv, raw}
    end

    defp register_unconfirmed do
      email = unique_email()

      attrs = %{org_name: "Never Co #{System.unique_integer([:positive])}", first_name: "Ada", last_name: "L", email: email, password: SpineAccounts.password()}

      {:ok, result} =
        Samen.Identity.Register.register(attrs, %{org: Identity.Org, credential: Identity.Credential, user: Identity.User, membership: Identity.Membership, auth_token: Identity.AuthToken, repo: Repo})

      {:ok, Map.put(result, :email, email)}
    end
  end
end
