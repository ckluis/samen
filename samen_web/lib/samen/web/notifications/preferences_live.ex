defmodule Samen.Web.Notifications.PreferencesLive do
  @moduledoc """
  Framework NOTIFICATION PREFERENCES — the `/notifications/settings` panel (WS-A
  design §2.4 "Preferences UI"; ADR-016 §4) every vertical inherits via
  `Samen.Web.Router.samen_notifications_routes/3`. NO PII on this surface: a
  `NotificationPreference` row is a bounded id + enums + bools by construction.

  ## Per-event-type granularity (the design contract)

  One toggle row per EVENT TYPE × channel (in-app / email), over the kernel
  `NotificationPreference` resource. The grid is the union of the framework's
  wired event sources (SLA breach, chat mentions, the send/invoice system events)
  and any event types the recipient already holds rows for — so a host-minted
  event type never becomes invisible/unmanageable. Absent a row, the engine
  defaults apply and are shown honestly: in-app ON (opt-out), email OFF (opt-in).

  ## The write path (A2 kit; kernel-enforced)

  The grid is a kit `simple_form/1` of `form_field/1` selects (`phx-change` — each
  toggle persists immediately via `Reads.set_preference/4`, an Ash upsert under
  `OrgScope` + `RoleAtLeast :member`). This LiveView adds NO policy of its own;
  the operator/impersonation plane gets a read-only grid (`writable?/1` posture —
  disabled controls, no save handling) and the kernel policy enforces regardless.

  ## The recipient seam

  Preferences are PER-RECIPIENT (`recipient_id`, the per-org `Identity.User` id). The
  framework derives it from the SESSION - the spine credential (or the legacy BYO user)
  resolved through `Samen.Auth.OrgActor`, which also yields the member's real role - or,
  in the disarmed dev posture only, a `?recipient=` param. A principal with no active
  membership gets "no access", a failed lookup is an error state, and with no user at
  all the panel renders an honest "no recipient" card rather than guessing an identity.
  No mount label names a recipient: a label would make every session one fixed person.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  import Samen.Web.Notifications.Live,
    only: [assign_mount: 2, notifications_sidebar: 1, writable?: 1]

  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Notifications.Reads
  alias Samen.Web.TenantActor

  # The framework's WIRED event sources (design §2.3): SLA breach, chat mentions,
  # and the listed system events (blocked/failed sends, invoice state changes).
  # Bounded labels — a host's extra event types join the grid via existing rows.
  # Each with the suite it is of (`Samen.Suites`): the types of one that is off are not offered.
  defp wired_event_types, do: [
    {"sla_breach", gettext("Support SLA breach"), :support},
    {"chat_mention", gettext("Chat mention"), :chat},
    {"marketing.send.blocked", gettext("Marketing send blocked"), :marketing},
    {"marketing.send.failed", gettext("Marketing send failed"), :marketing},
    {"invoice.open", gettext("Invoice issued"), :billing},
    {"invoice.paid", gettext("Invoice paid"), :billing},
    {"workflow_decision", gettext("A workflow waits for your decision"), :automation},
    {"workflow.fired", gettext("A workflow has a message for you"), :automation},
    {"escalation_step", gettext("An escalation reached you"), :automation}
  ]

  @doc false
  def default_event_types, do: for({event, label, suite} <- wired_event_types(), Samen.Suites.on?(suite), do: {event, label})

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    ref = Samen.Web.Settings.Reads.principal_ref(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id, principal_ref: ref) |> LoadOnce.mounted(session, {org_id, params["recipient"]}, &load_for(&1, org_id, params))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params({org_id, params["recipient"]}, &load_for(&1, org_id, params))}
  end

  defp load_for(socket, org_id, params) do
    socket = assign_actor(socket, org_id)
    load(socket, org_id, recipient_id(socket, params))
  end

  # The user is PER ORG: re-derive the acting user + role from the principal `mount/3` resolved.
  defp assign_actor(socket, org_id) do
    ref = socket.assigns[:principal_ref] || :none
    socket = TenantActor.attach_once(socket, :samen_preferences_actor_guard, :handle_event, &__MODULE__.recheck_event/3)

    case Samen.Web.Settings.Reads.actor_in_org(socket.assigns[:samen_mount], org_id, ref) do
      {:ok, %{id: id, role: role}} -> assign(socket, user_id: id, user_role: role, access: :ok)
      :none -> assign(socket, user_id: nil, user_role: nil, access: :ok)
      :denied -> assign(socket, user_id: nil, user_role: nil, access: :denied)
      {:error, :unavailable} -> assign(socket, user_id: nil, user_role: nil, access: :unavailable)
    end
  end

  # An open grid is the person's OWN, resolved at the last navigation: a member suspended while it is open must not keep
  # saving to it. The actor is resolved again before EVERY event (`TenantActor.attach_once/4`, the lifecycle seam
  # `TenantActor.assign_actor/2` uses on the other converted pages): still acting -> the role the scope carries is the
  # current one; not acting -> the refused state (the grid is reset) and the event is halted.
  @doc false
  def recheck_event(_event, _params, %{assigns: %{access: :ok, org_id: org_id, user_id: user_id}} = socket)
      when is_binary(org_id) and is_binary(user_id) do
    socket = assign_actor(socket, org_id)

    if access(socket) == :ok,
      do: {:cont, socket},
      else: {:halt, load(socket, org_id, nil)}
  end

  def recheck_event(_event, _params, socket), do: {:cont, socket}

  # The recipient seam: the user the session resolved (`assign_actor/2`), else nil (the honest "no
  # recipient" card). An explicit ?recipient= param is honoured ONLY in the disarmed dev posture (the gate
  # `?org=` and `?user=` use): it names whose settings to edit, and a user edits only their own.
  defp recipient_id(socket, params) do
    mount = socket.assigns.samen_mount

    dev_param =
      if Samen.Web.CurrentOrg.param_trust_disarmed?(mount), do: Map.get(params, "recipient")

    dev_param || socket.assigns[:user_id]
  end

  # Preferences are the recipient's OWN (policy: `recipient_id == actor.id`): the scope acts as them, with
  # the role the session resolved.
  defp recipient_scope(socket, org_id, recipient_id) do
    role = if recipient_id == socket.assigns[:user_id], do: socket.assigns[:user_role]
    Samen.Web.Settings.Reads.user_scope(socket.assigns.samen_mount, org_id, recipient_id, role)
  end

  @doc false
  def load(socket, nil, _recipient_id) do
    socket
    |> default_return_to()
    |> assign(no_org: no_org?(socket), org_id: nil, recipient_id: nil, rows: [], form: blank_form(), load_error: nil)
  end

  def load(socket, org_id, nil) do
    socket
    |> default_return_to()
    |> assign(no_org: false, org_id: org_id, recipient_id: nil, rows: [], form: blank_form(), load_error: nil)
  end

  def load(socket, org_id, recipient_id) do
    mount = socket.assigns.samen_mount
    scope = recipient_scope(socket, org_id, recipient_id)
    # A FAILED read must not render the engine defaults as if they were this recipient's saved
    # settings (a toggle on that grid would then write over the real row): it is the error state.
    {rows, load_error} =
      case Reads.preferences_result(mount, scope, recipient_id) do
        {:ok, prefs} -> {grid_rows(prefs), nil}
        {:error, :unavailable} -> {[], Samen.Web.Reads.Guard.message()}
        {:error, :forbidden} -> {grid_rows([]), nil}
      end

    socket
    |> default_return_to()
    |> assign(no_org: false, org_id: org_id, recipient_id: recipient_id, load_error: load_error)
    |> assign(rows: rows, form: to_form(form_params(rows), as: :prefs))
  end

  defp access(%{assigns: assigns}), do: access(assigns)
  defp access(assigns) when is_map(assigns), do: Map.get(assigns, :access) || :ok

  # -- events ----------------------------------------------------------------

  @impl true
  def handle_event("retry_load", _params, socket) do
    # A retry re-derives the actor (a failed lookup may have recovered); the recipient a dev `?recipient=`
    # named stays the one loaded.
    socket = if Map.has_key?(socket.assigns, :principal_ref), do: assign_actor(socket, socket.assigns.org_id), else: socket
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns[:recipient_id] || recipient_id(socket, %{}))}
  end

  def handle_event("save", %{"_target" => ["prefs", field]} = params, socket) do
    %{samen_mount: mount, org_id: org_id, recipient_id: recipient_id} = socket.assigns

    with true <- writable?(mount) and org_id != nil and recipient_id != nil and access(socket) == :ok,
         {:ok, event_type, changes} <- toggle_changes(field, get_in(params, ["prefs", field])) do
      saved =
        Reads.set_preference(mount, recipient_scope(socket, org_id, recipient_id), %{
          org_id: org_id,
          recipient_id: recipient_id,
          event_type: event_type,
          changes: changes
        })

      # Reload either way: the grid then shows what is REALLY stored. A failed save tells the
      # user (flash group, value-free copy) instead of leaving a toggle that looks saved.
      socket = load(socket, org_id, recipient_id)

      case saved do
        {:ok, _preference} ->
          {:noreply, socket}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Couldn't save that preference. Nothing was changed — try again."))}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  # "chat_mention__in_app" → {:ok, "chat_mention", %{in_app_enabled: bool}}.
  # Event types never contain "__" (bounded dotted/underscored labels), so the
  # LAST "__" segment is the channel — reject anything else (no oracle, no crash).
  defp toggle_changes(field, value) when is_binary(field) do
    enabled = value == "on"

    case String.split(field, "__") do
      parts when length(parts) >= 2 ->
        case List.last(parts) do
          "in_app" -> {:ok, event_of(parts), %{in_app_enabled: enabled}}
          "email" -> {:ok, event_of(parts), %{email_enabled: enabled}}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp toggle_changes(_field, _value), do: :error

  defp event_of(parts), do: parts |> Enum.drop(-1) |> Enum.join("__")

  # -- grid shaping ------------------------------------------------------------

  # Union of the framework event types and the recipient's existing rows, each
  # carrying the EFFECTIVE values (engine defaults where no row exists).
  defp grid_rows(prefs) do
    by_event = Map.new(prefs, fn p -> {p.event_type, p} end)

    known = default_event_types()

    extra =
      prefs
      |> Enum.map(& &1.event_type)
      |> Enum.reject(fn event -> Enum.any?(wired_event_types(), fn {e, _, _} -> e == event end) end)
      |> Enum.sort()
      |> Enum.map(fn event -> {event, event} end)

    Enum.map(known ++ extra, fn {event, label} ->
      pref = Map.get(by_event, event)

      %{
        event_type: event,
        label: label,
        in_app: if(pref, do: pref.in_app_enabled, else: true),
        email: if(pref, do: pref.email_enabled, else: false),
        explicit: pref != nil
      }
    end)
  end

  defp form_params(rows) do
    Map.new(
      Enum.flat_map(rows, fn row ->
        [
          {"#{row.event_type}__in_app", on_off(row.in_app)},
          {"#{row.event_type}__email", on_off(row.email)}
        ]
      end)
    )
  end

  defp blank_form, do: to_form(%{}, as: :prefs)

  defp on_off(true), do: "on"
  defp on_off(false), do: "off"

  defp no_org?(socket), do: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil)

  defp default_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to),
      do: socket,
      else: assign(socket, return_to: nil)
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="notification-preferences">
      <.app_shell>
        <:sidebar>
          <.notifications_sidebar
            mount={@samen_mount}
            org_id={@org_id}
            active={:notifications}
            return_to={@return_to}
          />
        </:sidebar>

        <.topbar title={gettext("Notification settings")} crumbs={crumbs(@samen_mount, @org_id)} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= if @no_org do %>
          <.no_org_card mount={@samen_mount} />
        <% else %>
          <div class="wrap">
            <div id="preferences-panel" class="card" style="padding:18px 20px">
              <div class="gtitle">
                <h3>{gettext("Notification preferences")}</h3>
                <span class="lane">{gettext("per event type · in-app default on · email opt-in · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>

              <%= if @load_error do %>
                <.error_state class="preferences-error" body={@load_error} retry_event="retry_load" />
              <% else %>
              <%= cond do %>
              <% access(assigns) == :denied -> %>
                <div id="preferences-denied" style="padding:14px 0;color:var(--muted)">
                  {gettext("Your account holds no active membership in this workspace, so there are no preferences to manage here.")}
                </div>
              <% access(assigns) == :unavailable -> %>
                <.error_state class="preferences-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
              <% @recipient_id == nil -> %>
                <div id="no-recipient" style="padding:14px 0;color:var(--muted)">
                  <.sentence text={gettext("No signed-in user resolved for this session. Sign in to manage your notification preferences (a dev host may pass a <code>?recipient=</code> param).")} />
                </div>
              <% true -> %>
                <span id="preferences-recipient" style="display:none">{@recipient_id}</span>
                <.simple_form for={@form} id="preferences-form" phx-change="save">
                  <table class="tbl" id="preferences-grid">
                    <thead>
                      <tr>
                        <th scope="col" style="width:50%">{gettext("Event")}</th>
                        <th scope="col" style="width:25%">{gettext("In-app")}</th>
                        <th scope="col" style="width:25%">{gettext("Email")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={row <- @rows} id={"pref-#{row.event_type}"} class="pref-row">
                        <td>
                          <span style="font-weight:600;font-size:13px">{row.label}</span>
                          <span class="pref-event" style="display:block;font-size:11px;color:var(--muted)">
                            {Samen.UI.Names.name(row.event_type)}<span :if={!row.explicit}> {gettext("· default")}</span>
                          </span>
                        </td>
                        <td>
                          <.form_field
                            field={@form["#{row.event_type}__in_app"]}
                            type="select"
                            options={[{gettext("On"), "on"}, {gettext("Off"), "off"}]}
                            disabled={!writable?(@samen_mount)}
                          />
                        </td>
                        <td>
                          <.form_field
                            field={@form["#{row.event_type}__email"]}
                            type="select"
                            options={[{gettext("On"), "on"}, {gettext("Off"), "off"}]}
                            disabled={!writable?(@samen_mount)}
                          />
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </.simple_form>
                <p style="margin-top:10px;font-size:12px;color:var(--muted)">
                  {gettext("Toggles save immediately. An event switched off writes no notification record at all (suppressed at dispatch, not hidden in the inbox).")}
                </p>
              <% end %>
              <% end %>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id),
    do: [CurrentOrg.name(mount, org_id), gettext("Inbox"), gettext("Notification settings")]

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · read-only")
  defp plane_note(_), do: gettext("your org")
end
