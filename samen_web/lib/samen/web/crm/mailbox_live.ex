defmodule Samen.Web.CRM.MailboxLive do
  @moduledoc """
  Framework CRM / **Mailbox settings** (`/crm/mailbox`) — the connect UI seam for the
  two-way email sync (spec §I1, T74).

  ## The honest empty state (the whole point of this surface)

  Three states, and the surface NEVER blurs them:

    1. **Not configured** — no mailbox provider is wired for this host
       (`Samen.Mailbox.provider_configured?/0` is `false`, which is what CI and every
       un-wired host see). The page says so, in those words, and offers NO connect
       affordance. It does NOT render an empty inbox, a "0 messages synced" tile, or
       a disabled-looking connect button that would imply a mailbox is one click
       away. "Unconfigured" and "connected but quiet" are different facts.
    2. **Configured, nothing connected** — a real provider is wired; no user has
       connected a mailbox yet. THIS is the state that gets the connect affordance.
    3. **Connected** — the connection rows, with the 🔒 mailbox address resolved
       through `Samen.Api.PiiResolution` (tenant clear / operator `••••`).

  A connected mailbox says two more things (`Samen.Web.CRM.Reads.mailbox_matching_result/2`): how many contacts cannot be found by their
  address yet, while no email is read, and how many addresses are on more than one contact, whose emails go to none of them.

  A host that has not mounted `Samen.Scopes.Mailbox` at all also lands in state 1:
  `Samen.Web.CRM.Reads.mailbox_connections/2` returns `[]` because the resource does
  not exist — never a fabricated row.

  ## MASKING INVARIANT

  This LiveView NEVER calls `Samen.Vault.reveal/3`, NEVER unwraps a `%Samen.Masked{}`,
  and has NO "show plaintext" branch. The mailbox address renders exactly as the
  resolver returned it — `%Masked{}` renders `••••` via `Phoenix.HTML.Safe`.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2, crm_sidebar: 1, writable?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CRM.Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      connections: [],
      connections_error: false,
      matching: nil,
      provider_configured: Samen.Mailbox.provider_configured?(),
      scope_mounted: false,
      connect_notice: nil
    )
    |> assign(acting_scope: nil, actor_state: :ok)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id, needs: :member) do
      {:ok, socket} -> load_for(socket, org_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      connections: [],
      connections_error: false,
      matching: nil,
      provider_configured: Samen.Mailbox.provider_configured?(),
      scope_mounted: false,
      connect_notice: nil
    )
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    # A FAILED read is not "No mailbox connected yet" (WP6) — that state offers "Connect mailbox".
    {connections, connections_error} =
      case Reads.mailbox_connections_result(mount, scope) do
        {:ok, rows} -> {rows, false}
        {:error, :unavailable} -> {[], true}
        {:error, _denied} -> {[], false}
      end

    # asked only of an organization with a mailbox; a failed read says nothing here and is reported
    matching =
      case connections != [] and Reads.mailbox_matching_result(mount, scope) do
        {:ok, matching} -> matching
        _ -> nil
      end

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      matching: matching,
      connections: connections,
      connections_error: connections_error,
      # The fail-honest predicate — read from the adapter itself, never assumed.
      provider_configured: Samen.Mailbox.provider_configured?(),
      scope_mounted: not is_nil(Reads.mailbox_connection_resource(mount)),
      connect_notice: nil
    )
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-mailbox">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_mailbox} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Mailbox")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("CRM"), gettext("Mailbox")]} />
        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable, :below_role] -> %>
          <.actor_refused state={@actor_state} title={gettext("Mailbox")} nothing={gettext("there are no mailboxes to show")} />
        <% true -> %>
          <div class="wrap">
            <%= cond do %>
              <% not @provider_configured -> %>
                <.empty_state
                  class="mailbox-not-configured"
                  icon="✉"
                  title={gettext("Mailbox sync is not configured.")}
                  body={not_configured_body(@scope_mounted)}
                />
                <div id="mailbox-honesty-note" style="padding:8px 20px;font-size:11px;color:var(--muted)">
                  {gettext("No provider is wired, so nothing has been synced and nothing can be. This is not an empty inbox — see docs/guides/mailbox-seam.md for the adapter callbacks a real connector implements.")}
                </div>
              <% @connections_error -> %>
                <.error_state body={Guard.message()} retry_event="retry_load" />
              <% @connections == [] -> %>
                <.empty_state
                  class="mailbox-none-connected"
                  icon="✉"
                  title={gettext("No mailbox connected yet.")}
                  body={gettext("Connect your mailbox to thread email onto the right contact and company timelines.")}
                />
                <div :if={writable?(@samen_mount)} id="mailbox-connect" style="padding:0 20px 16px">
                  <.button id="mailbox-connect-button" phx-click="connect">{gettext("Connect mailbox")}</.button>
                  <div
                    :if={@connect_notice}
                    id="mailbox-connect-notice"
                    role="status"
                    style="margin-top:10px;font-size:12px;color:var(--muted);line-height:1.5"
                  >
                    {@connect_notice}
                  </div>
                </div>
              <% true -> %>
                <p :if={@matching && @matching.missing > 0} id="mailbox-not-ready" role="status" class="lane" style="margin:0 0 8px">
                  {ngettext(
                    "One contact cannot be found by email address yet. No email is read or sent until it can; none is lost.",
                    "%{count} contacts cannot be found by email address yet. No email is read or sent until they can; none is lost.",
                    @matching.missing
                  )}
                </p>
                <p :if={@matching && @matching.shared > 0} id="mailbox-shared-addresses" class="lane" style="margin:0 0 8px">
                  {ngettext(
                    "One email address is on more than one contact. Its emails are shown with none of them; they are on the company when its domain is known.",
                    "%{count} email addresses are on more than one contact. Their emails are shown with none of them; they are on the company when its domain is known.",
                    @matching.shared
                  )}
                </p>
                <.data_table>
                  <:head>
                    <th style="width:40%">{gettext("Mailbox")}</th>
                    <th style="width:20%">{gettext("Provider")}</th>
                    <th style="width:20%">{gettext("Status")}</th>
                    <th style="width:20%">{gettext("Last synced")}</th>
                  </:head>
                  <tr :for={c <- @connections} class="mailbox-row" id={"mailbox-#{c.id}"}>
                    <td class="mailbox-address" style="font-weight:500;color:var(--ink)">{c.address}</td>
                    <td style="font-size:12px;color:var(--muted)">{c.provider}</td>
                    <td><.pill variant={status_variant(c.status)}>{Samen.UI.Names.name(c.status)}</.pill><span :if={c.last_error} class="mailbox-error" style="font-size:12px;color:var(--muted)"> {error_text(c.last_error)}</span></td>
                    <td style="font-size:12px;color:var(--muted)">{synced_at(c.last_synced_at)}</td>
                  </tr>
                </.data_table>
                <div style="padding:6px 20px 0;font-size:11px;color:var(--muted)">
                  {gettext("· mailbox address via PiiResolution")}
                </div>
            <% end %>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id)}
  end

  # The connect affordance exists ONLY when a real provider is wired, so this handler
  # is unreachable in the unconfigured state. It still ANSWERS honestly rather than
  # silently doing nothing (T74 fix round, LOW-3): the OAuth/IMAP handshake needs
  # host-held credentials and a host-owned redirect, which this framework surface does
  # not and must not hold. It says exactly that instead of faking a spinner — the same
  # honesty the unconfigured empty state uses.
  def handle_event("connect", _params, socket) do
    {:noreply, assign(socket, connect_notice: connect_notice())}
  end

  defp connect_notice do
    gettext("Connect needs the HOST to complete the provider handshake — this framework surface holds no mailbox credentials and mints no redirect. Call Samen.Mailbox.connect/2 from your host's OAuth callback (or IMAP credential form); the connected mailbox then appears here. See docs/guides/mailbox-seam.md.")
  end

  defp not_configured_body(true),
    do:
      gettext("The Mailbox scope is mounted, but no mailbox provider is wired for this host. Wire one with config :samen_core, :mailbox_provider, {MyAdapter.Provider, %{config}}.", config: "%{...}")

  defp not_configured_body(false),
    do:
      gettext("This host has not mounted the Mailbox scope and no mailbox provider is wired. Mount Samen.Scopes.Mailbox and wire a provider to enable two-way email sync.")

  defp error_text(:auth_failed), do: gettext("the mail provider did not accept the sign-in")
  defp error_text(:unreachable), do: gettext("the mail provider could not be reached")
  defp error_text(_not_set_up), do: gettext("the mail provider is not set up")

  defp status_variant(:connected), do: "ok"
  defp status_variant(:error), do: "bad"
  defp status_variant(_), do: "mut"

  defp synced_at(%DateTime{} = at), do: Samen.Format.datetime(at)
  defp synced_at(_), do: gettext("never")
end
