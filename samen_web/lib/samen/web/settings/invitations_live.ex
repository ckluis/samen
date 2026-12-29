defmodule Samen.Web.Settings.InvitationsLive do
  @moduledoc false
  # The framework TEAM INVITATIONS settings LiveView (ADR-035 §5 A5; T05) —
  # mounted at `/settings/invitations` by `Samen.Web.Router.samen_settings_routes/3`.
  #
  # Invite-by-email with role selection · list (pending/accepted/revoked/expired,
  # `email` masked per plane — INV-1) · revoke a pending invite. Sending is
  # tenant-plane, admin-gated (the `Invitation.:create` rank-ceiling policy); an
  # operator-plane view is read-only, same posture as `ApiKeysLive`.
  #
  # The invite link is in the mail and nowhere else: the inviter is never shown it, because the person who holds the
  # token proves the address (`Samen.Identity.Invite`). A deployment that sends no mail (`Samen.Delivery.MailDeclaredNone`)
  # shows no form and says the administrator adds people with the server command; the `invite` event does nothing there.
  # A row that was not sent (`sending`, `send_failed`) or is still pending has a Resend button, which ends the earlier
  # tokens of the address.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Delivery.MailDeclaredNone
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Settings.Invitations
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    {:ok,
     socket
     |> assign(return_to: nil, invite_error: nil, invite_notice: nil, samen_session: session)
     |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    user_id = Samen.Web.Settings.Reads.reresolve_user(socket, params, org_id)

    {:noreply,
     socket
     |> assign(return_to: return_path(uri))
     |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @doc false
  def load(socket, org_id, user_id) do
    socket = assign(socket, org_id: org_id, user_id: user_id, invitations: [], invitations_failed: false)

    if is_nil(org_id) do
      assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    else
      # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`). A denial or a failed lookup is
      # a STATE of the page: nothing is listed, nothing can be sent or revoked.
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> load_invitations(socket, socket.assigns.samen_mount, socket.assigns.acting_scope)
        {:refused, socket} -> socket
      end
    end
  end

  defp load_invitations(socket, mount, scope) do
    # A FAILED list read is the error state (retry), never "No invitations yet.".
    case Invitations.list_result(mount, scope) do
      {:ok, invitations} -> assign(socket, invitations: invitations)
      {:error, :forbidden} -> socket
      {:error, :unavailable} -> assign(socket, invitations_failed: true)
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: assign(socket, invitations: [], invitations_failed: false, invite_notice: nil, invite_error: nil)

  @impl true
  TenantActor.refuse_events(["invite", "revoke", "resend"])

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  def handle_event("invite", %{"invitation" => params}, socket) do
    %{samen_mount: mount, org_id: org_id, samen_session: session} = socket.assigns
    user_id = TenantActor.acting_user_id(socket)

    cond do
      # A deployment that sends no mail shows no form, and a POSTed event does nothing (as sign-up and reset there).
      MailDeclaredNone.declared?() -> {:noreply, socket}
      operator_plane?(mount) -> {:noreply, assign(socket, invite_error: gettext("Invitations are sent from the tenant plane."))}
      # Inviting is an admin's (the kernel's `Invitation` create policy); the handler checks it itself.
      not TenantActor.admin?(socket) -> {:noreply, assign(socket, invite_error: gettext("Invite refused (admin role required)."))}
      true -> do_invite(socket, mount, org_id, user_id, session, params)
    end
  end

  def handle_event("revoke", %{"id" => invitation_id}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    user_id = TenantActor.acting_user_id(socket)

    cond do
      operator_plane?(mount) ->
        {:noreply, socket}

      # Revoking is an admin's (the kernel's `Invitation` update policy); the handler checks it itself.
      not TenantActor.admin?(socket) ->
        {:noreply, assign(socket, invite_error: gettext("Revoke refused (admin role required, or the invitation is no longer pending)."))}

      true ->
        {:noreply, revoke_invitation(socket, mount, org_id, user_id, invitation_id)}
    end
  end

  def handle_event("resend", %{"id" => invitation_id}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    user_id = TenantActor.acting_user_id(socket)

    cond do
      MailDeclaredNone.declared?() ->
        {:noreply, socket}

      operator_plane?(mount) ->
        {:noreply, socket}

      not TenantActor.admin?(socket) ->
        {:noreply, assign(socket, invite_error: gettext("Resend refused (admin role required)."))}

      true ->
        scope = member_scope(socket.assigns.acting_scope, mount, org_id, user_id, socket.assigns.samen_session)

        socket =
          case Invitations.resend(mount, scope, invitation_id) do
            {:ok, _invitation, _raw_token} -> assign(socket, invite_notice: gettext("Invitation sent again."), invite_error: nil)
            {:error, reason} -> assign(socket, invite_notice: nil, invite_error: invite_error(reason))
          end

        {:noreply, load(socket, org_id, user_id)}
    end
  end

  defp revoke_invitation(socket, mount, org_id, user_id, invitation_id) do
    scope = member_scope(socket.assigns.acting_scope, mount, org_id, user_id, socket.assigns.samen_session)

    # A revoke must never fail silently: say so, and re-read so the list shows the REAL state.
    error =
      case Invitations.revoke(mount, scope, invitation_id) do
        {:ok, _invitation} -> nil
        {:error, :unavailable} -> gettext("Couldn't revoke that invitation — it is still pending. Try again.")
        {:error, _reason} -> gettext("Revoke refused (admin role required, or the invitation is no longer pending).")
      end

    load(assign(socket, invite_notice: nil, invite_error: error), org_id, user_id)
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:invite_notice, fn -> nil end)
      |> assign_new(:invite_error, fn -> nil end)

    ~H"""
    <div id="settings-invitations">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:invitations} />
        </:sidebar>

        <.topbar title={gettext("Team invitations")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("Invitations")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% is_nil(@org_id) -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Invitations")} nothing={gettext("there are no invitations to show")} />
        <% true -> %>
          <div class="wrap">
            <div id="invitations-panel">
              <p :if={@invite_notice} id="invitation-sent" style="color:#15803D">{@invite_notice}</p>

              <p :if={@invite_error} id="invitation-error" style="color:#B91C1C">{@invite_error}</p>

              <p :if={@can_admin and MailDeclaredNone.declared?()} id="invitations-no-mail" style="color:var(--muted)">
                {MailDeclaredNone.notice()} <.sentence text={gettext("The administrator adds a person with the server command <code>member.add</code>.")} />
              </p>
              <%= if @can_admin and not MailDeclaredNone.declared?() do %>
                <form id="invite-form" phx-submit="invite" style="margin-bottom:16px">
                  <fieldset style="border:0;padding:0">
                    <legend style="font-weight:600;font-size:13px">{gettext("Invite a teammate")}</legend>
                    <input type="email" name="invitation[email]" placeholder="teammate@example.com" required id="invite-email" />
                    <select name="invitation[role]" id="invite-role">
                      <option value="member" selected>{gettext("member")}</option>
                      <option value="admin">{gettext("admin")}</option>
                      <option value="viewer">{gettext("viewer")}</option>
                    </select>
                    <.button type="submit" variant="primary" id="invite-submit">{gettext("Send invite")}</.button>
                  </fieldset>
                  <p style="color:var(--muted);font-size:12px;margin-top:4px">
                    {gettext("You can only invite a role you could yourself hold or manage — no invite above your own rank.")}
                  </p>
                </form>
              <% end %>
              <p :if={operator_plane?(@samen_mount)} id="invitations-operator-note" style="color:var(--muted)">
                {gettext("Inviting and revoking are tenant-plane actions.")}
              </p>

              <table id="invitations-table" class="tbl">
                <thead>
                  <tr>
                    <th scope="col">{gettext("Email")}</th>
                    <th scope="col">{gettext("Role")}</th>
                    <th scope="col">{gettext("Status")}</th>
                    <th scope="col">{gettext("Expires")}</th>
                    <th scope="col"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={inv <- @invitations} class="invitation-row" id={"invitation-#{inv.id}"}>
                    <td class="invitation-email">{inv.email}</td>
                    <td>{Samen.UI.Names.name(inv.role)}</td>
                    <td>
                      <span class={"status-pill status-#{inv.status}"}>{Samen.UI.Names.name(inv.status)}</span>
                    </td>
                    <td>{Samen.UI.Value.show(inv.expires_at)}</td>
                    <td>
                      <button
                        :if={inv.status in ["pending", "sending", "send_failed"] and @can_admin and not MailDeclaredNone.declared?()}
                        type="button"
                        phx-click="resend"
                        phx-value-id={inv.id}
                        class="btn"
                        id={"invitation-resend-#{inv.id}"}
                      >
                        {gettext("Resend")}
                      </button>
                      <button
                        :if={inv.status == "pending" and @can_admin}
                        type="button"
                        phx-click="revoke"
                        phx-value-id={inv.id}
                        class="btn"
                        id={"invitation-revoke-#{inv.id}"}
                      >
                        {gettext("Revoke")}
                      </button>
                    </td>
                  </tr>
                  <tr :if={@invitations == [] and not @invitations_failed}>
                    <td colspan="5" style="color:var(--muted)">{gettext("No invitations yet.")}</td>
                  </tr>
                  <tr :if={@invitations_failed} id="invitations-unavailable">
                    <td colspan="5">
                      <.error_state class="invitations-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- private -----------------------------------------------------------------

  defp do_invite(socket, mount, org_id, user_id, session, params) do
    with {:ok, membership} <- membership(mount, socket.assigns.acting_scope, org_id, user_id),
         scope <- invite_scope(user_id, org_id, membership.role, verified?(mount, session)),
         {:ok, _invitation, _raw_token} <-
           Invitations.create(mount, scope, Map.get(params, "email", ""), Map.get(params, "role", "member")) do
      {:noreply,
       socket
       |> assign(invite_notice: gettext("Invitation sent. The invitee gets the link by mail."), invite_error: nil)
       |> load(org_id, user_id)}
    else
      {:error, reason} ->
        # Whatever the cause, the list is read again: a row whose mail was not sent shows as such.
        {:noreply, socket |> assign(invite_notice: nil, invite_error: invite_error(reason)) |> load(org_id, user_id)}
    end
  end

  defp invite_error(:not_found), do: gettext("No membership in context — cannot invite.")

  # The lookup / write itself failed (not a refusal): say so, value-free — nothing was sent.
  defp invite_error(:unavailable), do: gettext("Couldn't send that invitation right now. Nothing was sent — try again.")

  defp invite_error(reason) do
    Invitations.cause_message(reason) ||
      gettext("Invite refused (admin role required, verified account required, or the invited role outranks yours).")
  end

  # The person's own membership row (the inviter's real rank), read with the acting scope.
  defp membership(mount, scope, org_id, user_id) when is_binary(org_id) and is_binary(user_id),
    do: Reads.current_membership_result(mount, scope, user_id, org_id)

  defp membership(_mount, _scope, _org_id, _user_id), do: {:error, :not_found}

  # The scope a resend or a revoke runs under: the person's own membership role and their resolved `verified?` (the
  # same value an invite takes), never an assumed one.
  defp member_scope(acting, mount, org_id, user_id, session) do
    verified? = verified?(mount, session)

    case membership(mount, acting, org_id, user_id) do
      {:ok, membership} -> invite_scope(user_id, org_id, membership.role, verified?)
      {:error, _} -> invite_scope(user_id, org_id, :member, verified?)
    end
  end

  # The current admin's own actor — a tenant-plane scope carrying the REAL
  # membership role (so the create/revoke rank-ceiling policies see the real
  # inviter authority) plus `verified?` (the ADR-035 §5 A2 capability gate —
  # resolved from the spine's Credential when mounted; a BYO-auth host with no
  # spine Credential has no unverified state to enforce, so it defaults true).
  defp invite_scope(user_id, org_id, role, verified?) do
    %Samen.Scope{
      actor: %{id: user_id, org_id: org_id, role: role, kind: :tenant, plane: :tenant, verified?: verified?}
    }
  end

  # B-SEC / S2 — the NO-PRINCIPAL branch is fail-CLOSED.
  #
  # This used to return `true` for "no principal resolved", on the reasoning that a BYO-auth host
  # with no spine `Credential` has no unverified state to enforce. But the same branch also
  # caught the case with no principal AT ALL — so an UNAUTHENTICATED attacker driving this
  # surface got `verified?: true` handed to the invite scope, satisfying the ADR-035 §5 A2
  # capability gate for free. The three cases are now distinguished:
  #
  #   * spine principal      → the REAL `Credential.verified_at` (unchanged);
  #   * legacy BYO principal → `true` (a BYO host genuinely has no verified state — unchanged
  #     for every authenticated BYO caller, which is the only caller that reaches it);
  #   * NO principal / error → `false` (fail CLOSED — the attacker's branch).
  defp verified?(mount, session) do
    session_mod = Mount.resource(mount, Session)

    case Samen.Web.Auth.resolve_principal(session, %{session: session_mod}) do
      {:ok, %{credential_id: credential_id}} ->
        case Ash.get(Mount.resource(mount, Credential), credential_id, authorize?: false) do
          {:ok, %{verified_at: v}} -> not is_nil(v)
          _ -> false
        end

      {:ok, %{user_id: user_id}} ->
        is_binary(user_id)

      _ ->
        not Samen.Web.CurrentOrg.tenant_gate_armed?(mount)
    end
  rescue
    _ -> not Samen.Web.CurrentOrg.tenant_gate_armed?(mount)
  end
end
