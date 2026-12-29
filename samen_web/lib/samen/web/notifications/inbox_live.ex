defmodule Samen.Web.Notifications.InboxLive do
  @moduledoc """
  Framework NOTIFICATIONS INBOX — 🔒 PII: `rendered_body` (vault `:pii_body`) —
  WS-A design §2.4, ADR-016 §4. Mounted at `/notifications` by
  `Samen.Web.Router.samen_notifications_routes/3` so every vertical inherits it, on
  BOTH planes (tenant clear / operator drill-in masked).

  ## The A2/A3 kit contract

  Built on `Samen.Web.ListLive` + `list_view/1` (bounded reads BY CONSTRUCTION):
  `Reads.notifications_page/3` routes through `Samen.Web.Reads.page!/3`, so this view
  carries NO `handle_event/3` for list ergonomics and NO unbounded read. The empty
  state is the kit default.

  ## Realtime (the mandated chat pattern, ADR-012 §3 / Invariant N1)

  `mount/3` (connected) subscribes to the org's notifications topic. The broadcast
  envelope is **id-only** — the vaulted body NEVER transits PubSub. On
  `{:notification_created, %{id}}` this view RE-READS that notification through its
  OWN scope (`Reads.get_notification/3`), so the body resolves per the RECEIVING
  viewer's plane: a tenant session gets the clear body, an operator session gets
  `%Masked{}` (→ `••••`) — from the SAME broadcast. Masking survives the realtime
  path by construction. A cross-org envelope re-reads to zero rows under OrgScope and
  is ignored (no existence oracle).

  ## Masking (MC-3 + MC-4)

    * **MC-3 (body):** `rendered_body` reaches this view ALREADY RESOLVED through
      `Samen.Api.PiiResolution` (in `Reads`). A `%Samen.Masked{}` renders `••••` via
      `Phoenix.HTML.Safe`. This LiveView NEVER calls `Samen.Vault.reveal/3`, never
      unwraps a `%Masked{}`, and has no "show plaintext" branch.
    * **MC-4 (unfurl):** a notification's `metadata["subject_ref"]`
      (`samen:crm.person:<id>`) unfurls through the EXISTING
      `Samen.Web.ObjectRef.resolve/3 → object_card` path — every field resolved
      through `PiiResolution` per viewer plane, org-scoped by the kernel policy. The
      notification card is per-viewer masked BY CONSTRUCTION (operator `••••`,
      tenant clear); a cross-org/unknown ref renders the inert "not available" chip.

  ## Unread badge (AC-G2-7)

  `Reads.unread_count/2` feeds the sidebar `nav_item` `count` affordance; `mark_read`
  / `mark_all_read` (tenant-plane affordances; kernel-enforced writes that touch NO
  vaulted attribute) decrement it, and a realtime envelope re-count increments it.
  """
  use Phoenix.LiveView

  import Samen.UI

  import Samen.Web.Notifications.Live,
    only: [assign_mount: 2, notifications_sidebar: 1, writable?: 1]

  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.Automation
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Notifications.PubSub, as: NotificationsPubSub
  alias Samen.Web.Notifications.Reads
  alias Samen.Web.TenantActor
  alias Samen.Web.ObjectRef

  use Samen.Web.ListLive,
    resource: Notification,
    reads: &Samen.Web.Notifications.Reads.notifications_page/3,
    sortable: [:inserted_at, :event_type, :status],
    filter_fields: [:event_type],
    default_sort: {:inserted_at, :desc}
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)

    # Realtime: subscribe to the org's notifications topic (id-only envelopes;
    # Invariant N1). Tolerates a missing PubSub server (dead render / plain test).
    if connected?(socket) and org_id != nil do
      NotificationsPubSub.subscribe_org(socket.assigns.samen_mount, org_id)
    end

    # WHO is acting: ONE resolver (`Settings.Reads.actor_in_org/3` -> `Samen.Auth.OrgActor`) turns the
    # session's principal (the spine credential, or the legacy BYO user) into the per-org `Identity.User`
    # id AND the member's real role. No label, no param (outside the disarmed dev legs) names a user.
    ref = Samen.Web.Settings.Reads.principal_ref(socket.assigns[:samen_mount], params, session)

    # `reuse: false`: a notification sent between the request and this connection is read, not missed
    {:ok, socket |> assign(principal_ref: ref) |> LoadOnce.mounted(session, org_id, &load(assign_actor(&1, org_id), org_id), reuse: false)}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)

    # A user id is PER ORG: a switch of the (authorized) org re-derives the actor from the principal
    # `mount/3` resolved, never from a param.
    {:noreply, socket |> assign(return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(assign_actor(&1, org_id), org_id))}
  end

  # Re-derive the acting user + role in `org_id` from the principal reference, and the state of that
  # derivation (`:ok` | `:none` | `:denied` | `:unavailable`) - a denial or an outage is a STATE of the page.
  defp assign_actor(socket, org_id) do
    mount = socket.assigns[:samen_mount]
    ref = socket.assigns[:principal_ref] || :none
    socket = attach_recheck(socket)

    case Samen.Web.Settings.Reads.actor_in_org(mount, org_id, ref) do
      {:ok, %{id: id, role: role}} -> assign(socket, user_id: id, user_role: role, recipient_state: :ok)
      :none -> assign(socket, user_id: nil, user_role: nil, recipient_state: :ok)
      :denied -> assign(socket, user_id: nil, user_role: nil, recipient_state: :denied)
      {:error, :unavailable} -> assign(socket, user_id: nil, user_role: nil, recipient_state: :unavailable)
    end
  end

  # An open inbox is the person's OWN, resolved at the last navigation: a member suspended while it is open must not keep
  # reading it (nor marking anything read), and a role change must reach the list context. So the actor is resolved
  # again before EVERY event and every realtime message (`TenantActor.attach_once/4`; the same lifecycle seam
  # `TenantActor.assign_actor/2` uses on the other converted pages): still acting -> the context follows; not acting ->
  # the refused state (the page is reset, the list context is taken away) and the event / message is halted.
  @recheck_id :samen_inbox_actor_guard

  defp attach_recheck(socket) do
    socket
    |> TenantActor.attach_once(@recheck_id, :handle_event, &__MODULE__.recheck_event/3)
    |> TenantActor.attach_once(@recheck_id, :handle_info, &__MODULE__.recheck_info/2)
  end

  @doc false
  def recheck_event(_event, _params, socket), do: recheck(socket)

  @doc false
  def recheck_info({:notification_created, _envelope}, socket), do: recheck(socket)
  def recheck_info(_msg, socket), do: {:cont, socket}

  defp recheck(%{assigns: %{recipient_state: :ok, org_id: org_id, user_id: user_id}} = socket)
       when is_binary(org_id) and is_binary(user_id) do
    socket = assign_actor(socket, org_id)

    if recipient_state(socket) == :ok do
      {:cont, follow_list_scope(socket, org_id)}
    else
      {:halt, socket |> Samen.Web.ListLive.refuse() |> load(org_id)}
    end
  end

  defp recheck(socket), do: {:cont, socket}

  defp follow_list_scope(%{assigns: %{samen_list_ctx: %{scope: scope} = ctx}} = socket, org_id) when not is_nil(scope),
    do: assign(socket, :samen_list_ctx, %{ctx | scope: recipient_scope(socket, org_id)})

  defp follow_list_scope(socket, _org_id), do: socket

  @doc false
  def load(socket, nil) do
    socket
    |> default_return_to()
    |> assign(no_org: no_org?(socket), org_id: nil, unread_count: 0, unread_failed: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  # No access: the principal holds no ACTIVE membership here, or the lookup failed. Nothing is read.
  def load(socket, org_id) do
    if recipient_state(socket) in [:denied, :unavailable] do
      socket
      |> default_return_to()
      |> assign(no_org: false, org_id: org_id, unread_count: 0, unread_failed: false)
      |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    else
      load_inbox(socket, org_id)
    end
  end

  defp recipient_state(%{assigns: assigns}), do: recipient_state(assigns)
  defp recipient_state(assigns) when is_map(assigns), do: Map.get(assigns, :recipient_state) || :ok

  defp load_inbox(socket, org_id) do
    mount = socket.assigns.samen_mount
    scope = recipient_scope(socket, org_id)

    socket
    |> default_return_to()
    |> assign(no_org: false, org_id: org_id)
    |> assign_unread(Reads.unread_count_result(mount, scope))
    |> init_list(mount, scope)
  end

  # -- events (list events belong to the ListLive hook) -------------------------

  @impl true
  def handle_event("retry_load", _params, socket) do
    {:noreply, load(assign_actor(socket, socket.assigns.org_id), socket.assigns.org_id)}
  end

  # A denied or unavailable actor writes nothing (and the page offers no affordance either).
  def handle_event(event, _params, socket) when event in ["mark_read", "mark_all_read"] and is_map_key(socket.assigns, :recipient_state) and socket.assigns.recipient_state != :ok,
    do: {:noreply, socket}

  def handle_event("mark_read", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns

    case Reads.mark_read(mount, recipient_scope(socket, org_id), id) do
      :ok -> {:noreply, refresh(socket)}
      # A missing / cross-org id is a no-op (OrgScope; no existence oracle) — not a failure.
      {:error, :not_found} -> {:noreply, refresh(socket)}
      {:error, _} -> {:noreply, socket |> write_failed(gettext("Couldn't mark that notification read.")) |> refresh()}
    end
  end

  def handle_event("mark_all_read", _params, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns

    case Reads.mark_all_read(mount, recipient_scope(socket, org_id)) do
      :ok -> {:noreply, refresh(socket)}
      {:error, _} -> {:noreply, socket |> write_failed(gettext("Couldn't mark all notifications read.")) |> refresh()}
    end
  end

  # A failed write is told to the user (flash group) with value-free copy — never the error
  # term — and the list is re-read so it shows what is REALLY stored (nothing half-applied).
  defp write_failed(socket, copy), do: put_flash(socket, :error, copy <> " " <> gettext("Nothing was changed — try again."))

  # -- realtime ------------------------------------------------------------------

  # The id-only envelope (Invariant N1). Re-read THAT notification through THIS
  # session's OWN scope — the per-plane masking re-read (design §2.4). A cross-org /
  # unreadable id resolves to :error and is ignored (OrgScope; no existence oracle).
  @impl true
  # A denied / unavailable actor reads NOTHING: the broker-scope fallback of `recipient_scope/2` is for the
  # honest no-user posture (`:ok` with no user_id) only, never for a failed or refused actor lookup.
  def handle_info({:notification_created, _envelope}, %{assigns: %{recipient_state: state}} = socket)
      when state != :ok,
      do: {:noreply, socket}

  def handle_info({:notification_created, %{id: id}}, socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns

    case org_id && Reads.get_notification_result(mount, recipient_scope(socket, org_id), id) do
      {:ok, _notification} -> {:noreply, refresh(socket)}
      # The broadcast arrived but its re-read FAILED: re-run the list read, which then shows its
      # own error state if the outage persists (never silently stays stale).
      {:error, :unavailable} -> {:noreply, refresh(socket)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Re-run the CURRENT bounded read (preserving sort/filter/cursor — unlike a full
  # load/2, which would reset the list state) and re-count the badge.
  defp refresh(%{assigns: %{recipient_state: state}} = socket) when state != :ok, do: socket

  defp refresh(socket) do
    %{samen_mount: mount, org_id: org_id} = socket.assigns
    scope = recipient_scope(socket, org_id)
    state = socket.assigns.list_state
    page = Reads.notifications_page(mount, scope, state)

    socket
    |> assign(page: %{page | prev_cursor: List.first(state.cursor_stack)})
    |> assign_unread(Reads.unread_count_result(mount, scope))
  end

  # The inbox is the signed-in user's OWN: the tenant plane's synthetic org broker names no user, so the
  # scope carries the user (and REAL role) the session resolved (`Notification` reads and writes are
  # recipient-scoped by policy). A session that genuinely resolves no user (the disarmed dev posture) stays
  # the broker and sees only the org-addressed rows, never any user's.
  defp recipient_scope(socket, org_id) do
    Samen.Web.Settings.Reads.user_scope(
      socket.assigns.samen_mount,
      org_id,
      socket.assigns[:user_id],
      socket.assigns[:user_role]
    )
  end

  # A failed count is NOT "0 unread": the badge goes unlit and the header says it is unavailable.
  defp assign_unread(socket, {:ok, count}), do: assign(socket, unread_count: count, unread_failed: false)
  defp assign_unread(socket, {:error, :forbidden}), do: assign(socket, unread_count: 0, unread_failed: false)
  defp assign_unread(socket, {:error, :unavailable}), do: assign(socket, unread_count: 0, unread_failed: true)

  defp no_org?(socket), do: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil)

  defp default_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to),
      do: socket,
      else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="notifications-inbox">
      <.app_shell>
        <:sidebar>
          <.notifications_sidebar
            mount={@samen_mount}
            org_id={@org_id}
            active={:notifications}
            return_to={@return_to}
            unread={@unread_count}
          />
        </:sidebar>

        <.topbar title={gettext("Notifications")} crumbs={crumbs(@samen_mount, @org_id)}>
          <:actions>
            <.button
              :if={writable?(@samen_mount) and not @no_org and @unread_count > 0}
              variant="primary"
              phx-click="mark_all_read"
              id="mark-all-read"
            >
              {gettext("Mark all read")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% recipient_state(assigns) == :denied -> %>
          <div class="wrap">
            <div id="notifications-denied" class="gtitle">
              <h3>{gettext("No access")}</h3>
              <span class="lane">{gettext("Your account holds no active membership in this workspace, so there is no inbox to show.")}</span>
            </div>
          </div>
        <% recipient_state(assigns) == :unavailable -> %>
          <div class="wrap">
            <div id="notifications-unavailable" class="gtitle">
              <h3>{gettext("Notifications unavailable")}</h3>
              <span class="lane">{gettext("We couldn't check who you are in this workspace. Nothing is shown rather than a wrong inbox.")}</span>
              <.button phx-click="retry_load" id="notifications-retry">{gettext("Retry")}</.button>
            </div>
          </div>
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Notifications org: %{org_id}", org_id: @org_id)}</span>

          <div class="wrap">
            <div id="notifications-panel">
              <div class="gtitle">
                <h3>{gettext("Inbox")}</h3>
                <span :if={is_nil(assigns[:user_id])} class="lane" id="notifications-no-user">{gettext("no signed-in user: only org-wide notices are shown")}</span>
                <span :if={not @unread_failed} class="n" id="notifications-unread">{@unread_count}</span>
                <span :if={@unread_failed} class="n" id="notifications-unread-unavailable">—</span>
                <span class="lane">{if @unread_failed, do: gettext("unread count unavailable"), else: gettext("unread")} {gettext("· body via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="notifications"
                page={@page}
                state={@list_state}
                row_class="notification-row"
                filter_placeholder={gettext("Filter by event type…")}
                empty_text={gettext("No notifications yet.")}
                empty_icon="✶"
                empty_body={gettext("System events, mentions, and SLA alerts land here as they happen — nothing needs your attention yet.")}
              >
                <:head>
                  <.sort_header field={:event_type} label={gettext("Event")} sort={@list_state.sort} width="16%" />
                  <th scope="col" style="width:44%">{gettext("Notification")}</th>
                  <th scope="col" style="width:10%">{gettext("Channel")}</th>
                  <.sort_header field={:inserted_at} label={gettext("Received")} sort={@list_state.sort} width="16%" />
                  <th scope="col" style="width:14%"><span class="sr-only">{gettext("Read state")}</span></th>
                </:head>
                <:row :let={n}>
                  <td class="n-event">
                    <span class="n-event-type" style="font-size:12px;font-weight:600">{Samen.UI.Names.name(n.event_type)}</span>
                  </td>
                  <td class="n-body-cell">
                    <span class="n-body">{n.rendered_body || "—"}</span>
                    <a :if={path = run_path(@samen_mount, @org_id, n)} href={path} class="n-run">{gettext("Open the run")}</a>
                    <.subject_card :if={!run_path(@samen_mount, @org_id, n)} mount={@samen_mount} scope={recipient_scope(%{assigns: assigns}, @org_id)} notification={n} />
                  </td>
                  <td class="n-channel" style="font-size:12px;color:var(--muted)">{Samen.UI.Names.name(n.channel)}</td>
                  <td class="n-received" style="font-size:12px;color:var(--muted)">{received_at(n)}</td>
                  <td class="n-read">
                    <%= if n.read_at do %>
                      <span class="n-read-state" style="font-size:12px;color:var(--muted)">{gettext("read")}</span>
                    <% else %>
                      <span class="n-unread-dot" aria-label={gettext("unread")} style="color:#B45309;font-weight:700">●</span>
                      <.button
                        :if={writable?(@samen_mount)}
                        phx-click="mark_read"
                        phx-value-id={n.id}
                        aria-label={gettext("Mark read")}
                      >
                        {gettext("Mark read")}
                      </.button>
                    <% end %>
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # A notification about a run of a workflow (`Samen.Automation.Notices`) links to its page, where the app serves one. The id is
  # that of the row's own metadata; the page reads the run again as the person.
  defp run_path(mount, org_id, %{metadata: %{"run_id" => id}}) do
    with {:ok, id} <- Ecto.UUID.cast(id), true <- Automation.Live.mounted_path(mount) != nil do
      Automation.Live.run_path(mount, org_id, id)
    else
      _nowhere -> nil
    end
  end

  defp run_path(_mount, _org_id, _notification), do: nil

  # -- unfurl (MC-4) -------------------------------------------------------------

  # A notification's subject_ref unfurls through the EXISTING ObjectRef path — the
  # resolve is org-scoped (kernel OrgScope) and every field is plane-resolved
  # (PiiResolution), so the card is per-viewer masked BY CONSTRUCTION. Resolved at
  # render time so EVERY page (initial, sorted, filtered, realtime-refreshed) unfurls
  # per the CURRENT viewer — bounded by the page size. No ref → no card.
  attr :mount, Mount, required: true
  attr :scope, Samen.Scope, required: true, doc: "the recipient's own scope (the user and role the session resolved)"
  attr :notification, :any, required: true

  defp subject_card(assigns) do
    assigns = assign(assigns, :card, unfurl(assigns.mount, assigns.scope, assigns.notification))

    ~H"""
    <div :if={@card} class="n-subject" style="margin-top:4px">
      <.object_card card={@card} />
    </div>
    """
  end

  # nil (no ref / malformed ref) | {:ok, card} → the card | {:error, _} → the inert
  # chip. NEVER plaintext on failure; never a raise.
  defp unfurl(mount, scope, notification) do
    with %{} = metadata <- notification.metadata,
         ref_string when is_binary(ref_string) <- Map.get(metadata, "subject_ref"),
         {:ok, ref} <- ObjectRef.from_string(ref_string) do
      case ObjectRef.resolve(mount, scope, ref) do
        {:ok, card} -> card
        {:error, _} = error -> error
      end
    else
      _ -> nil
    end
  end

  defp crumbs(mount, org_id), do: [CurrentOrg.name(mount, org_id), gettext("Inbox"), gettext("Notifications")]

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  defp received_at(%{sent_at: %DateTime{} = at}), do: Samen.Format.datetime(at)

  defp received_at(%{inserted_at: %DateTime{} = at}),
    do: Samen.Format.datetime(at)

  defp received_at(_), do: "—"
end
