defmodule Samen.Web.Support.TicketsLive do
  @moduledoc """
  Framework Support / Ticket Inbox — the inherited Support domain rendered as real UI,
  host-agnostic (ADR-009).

  Agent `full_name` / `email` are PII:

    * TENANT plane — CLEAR.
    * OPERATOR plane — `%Masked{}` → •••• via `Phoenix.HTML.Safe`.

  Metric cards (open tickets, breaching SLA, solved this week, CSAT avg) are non-PII
  DB aggregates. NEVER calls the vault; renders whatever the resolver returned.

  ## A3 retrofit — ListLive + sanctioned CRUD

  The inbox rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  `Reads.tickets_page/3` buys sort/filter/keyset-pagination/empty-state as kit
  defaults (no unbounded `read!`, no list `handle_event/3` of its own). The write side
  (AC-G1-1/2): "New ticket" opens a `modal/1` hosting an `AshPhoenix.Form`-backed
  `simple_form/1` create (`subject` is required — the inline-error path is real); each
  row carries a `delete_confirm/1` (FAIL-HONEST: a ticket with linked conversations is
  refused by the DB FK and the refusal is surfaced). Write affordances are offered on
  the tenant plane only (`Samen.Web.TenantActor.writable?/2`, as the `:can_write` assign); enforcement stays in
  the kernel (OrgScope + RoleAtLeast(:member) on every ticket write).
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Support.Live, only: [assign_mount: 2, support_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Support.Reads

  use Samen.Web.ListLive,
    resource: Ticket,
    reads: &Samen.Web.Support.Reads.tickets_page/3,
    sortable: [:inserted_at, :subject, :status, :priority],
    filter_fields: [:subject],
    choices: [status: [:open, :pending, :on_hold, :resolved, :closed], priority: [:urgent, :high, :normal, :low]],
    default_sort: {:inserted_at, :desc}
  use Gettext, backend: Samen.Web.Gettext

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
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, metrics: nil, metric_errors: [])
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be written, and the page is re-resolved on every `handle_params`.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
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
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, metrics: nil, metric_errors: [])
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    # A FAILED read is never shown as an empty value (WP6): the agent column says
    # "unavailable", each metric tile its own error; the list itself rides ListLive's error state.
    {metrics, metric_errors} = Reads.metrics_status(mount, scope)

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      metrics: metrics,
      metric_errors: metric_errors
    )
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign(new_form: new_ticket_form(mount, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("new_ticket", _params, socket) do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_ticket_form(mount, scope))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # `org_id` is the server-side fact, never client input. The ticket header is
  # non-PII; the kernel's OrgScope + RoleAtLeast(:member) gate the write — no
  # LiveView policy.
  def handle_event("save_new", %{"form" => params}, socket) do
    case Guard.submit_form(:support_save_ticket, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, _ticket} ->
        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that ticket")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  # ADR-040 §5.9/T37f: `Ticket` is `archivable true` and the cascade PARENT of `ticket
  # ▸cascade conversation ▸cascade message` (§5.4). `Reads.delete_ticket/3` now rides the
  # explicit `:archive` action, so a ticket with linked conversations is no longer refused
  # — it archives, and its conversations/messages cascade-archive with it at the same
  # instant. Any `{:error, _}` here is a genuine failure (e.g. an authorization denial),
  # not the old FK-refusal case.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Reads.delete_ticket(mount, scope, id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, delete_error: gettext("Could not delete this ticket."))}
    end
  end

  # The person's role or id changed while the page was open (`Samen.Web.TenantActor.recheck_event/3`): a form built at
  # load holds the scope it was built with, so it is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket),
    do: assign(socket, new_form: new_ticket_form(mount, scope))

  defp new_ticket_form(mount, scope) do
    Mount.resource(mount, Ticket)
    |> AshPhoenix.Form.for_create(:create, scope: scope)
    |> to_form()
  end

  defp with_org(params, socket), do: Map.put(params, "org_id", socket.assigns.org_id)

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="support">
      <.app_shell>
        <:sidebar>
          <.support_sidebar mount={@samen_mount} org_id={@org_id} active={:support_tickets} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Support")} crumbs={crumbs(@samen_mount, @org_id, gettext("Inbox"))}>
          <:actions>
            <.button :if={@can_write and not @no_org} variant="primary" phx-click="new_ticket" id="new-ticket">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New ticket")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Tickets")} nothing={gettext("there are no tickets to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Support org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="metrics">
            <.metric label={gettext("Open tickets")} value={(@metrics && @metrics.open_tickets) || 0} error={:open_tickets in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Breaching SLA")} value={(@metrics && @metrics.breaching_sla) || 0} error={:breaching_sla in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <circle cx="12" cy="12" r="9" /><path d="M12 7v5l3 3" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Solved this week")} value={(@metrics && @metrics.solved_this_week) || 0} error={:solved_this_week in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M9 12l2 2 4-4" /><circle cx="12" cy="12" r="9" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("CSAT avg")} value={csat_display(@metrics && @metrics.csat_avg)} sub="/ 5" error={:csat_avg in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 2l3.09 6.26L22 9.27l-5 4.87 1.18 6.88L12 17.77l-6.18 3.25L7 14.14 2 9.27l6.91-1.01L12 2z" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <div id="tickets">
              <div class="gtitle">
                <h3>{gettext("Ticket Inbox")}</h3>
                <.list_count page={@page} />
                <span class="lane">{gettext("· agent PII via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="tickets-list"
                page={@page}
                state={@list_state}
                error={@list_error}
                retry_event="list_retry"
                row_class="ticket-row"
                filter_placeholder={gettext("Filter tickets…")}
                choices={[
                  %{field: :status, label: gettext("Status"), options: for(s <- [:open, :pending, :on_hold, :resolved, :closed], do: {status_label(s), s})},
                  %{field: :priority, label: gettext("Priority"), options: for(p <- [:urgent, :high, :normal, :low], do: {priority_label(p), p})}
                ]}
                empty_text={gettext("No tickets yet.")}
                empty_icon="⚑"
                empty_body={gettext("Support tickets from your customers land here with status and SLA state.")}
              >
                <:empty_actions :if={@can_write}>
                  <.button variant="primary" phx-click="new_ticket" id="empty-new-ticket">{gettext("New ticket")}</.button>
                </:empty_actions>
                <:head>
                  <.sort_header field={:subject} label={gettext("Subject")} sort={@list_state.sort} width="26%" />
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="12%" />
                  <.sort_header field={:priority} label={gettext("Priority")} sort={@list_state.sort} width="12%" />
                  <.sort_header field={:inserted_at} label={gettext("Created")} sort={@list_state.sort} width="12%" />
                  <th scope="col" style="width:16%">{gettext("SLA")}</th>
                  <th scope="col" style="width:14%">{gettext("Answered by")}</th>
                  <th :if={@can_write} scope="col" style="width:10%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={ticket}>
                  <td class="tk-subject">
                    <a href={"#{support_path(@samen_mount)}/tickets/#{ticket.id}?org=#{@org_id}"} style="font-weight:500;color:#3a3b45;text-decoration:none">
                      {ticket.subject}
                    </a>
                  </td>
                  <td class="tk-status">
                    <.pill variant={status_variant(ticket.status)}>{status_label(ticket.status)}</.pill>
                  </td>
                  <td class="tk-priority">
                    <.pill variant={priority_variant(ticket.priority)}>{priority_label(ticket.priority)}</.pill>
                  </td>
                  <td class="tk-created" style="font-size:12px;color:var(--muted)">{Samen.Format.datetime(ticket.inserted_at)}</td>
                  <td class="tk-sla" style="font-size:12px;color:var(--muted)">
                    {sla_cell(ticket)}
                  </td>
                  <td class="tk-assignee" style="font-size:12px;color:var(--muted)">
                    <%= case Reads.answered_by(ticket) do %>
                      <% :unavailable -> %>{gettext("unavailable")}
                      <% nil -> %>—
                      <% agent -> %><span class="tk-agent-handle" style="font-weight:500">{agent.handle}</span>
                    <% end %>
                  </td>
                  <td :if={@can_write} class="tk-actions">
                    <.delete_confirm phx-click="delete" phx-value-id={ticket.id} />
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_write} id="new-ticket-modal" title={gettext("New ticket")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-ticket-form" phx-change="validate_new" phx-submit="save_new">
              <.form_field field={f[:subject]} label={gettext("Subject")} />
              <.form_field
                field={f[:priority]}
                label={gettext("Priority")}
                type="select"
                options={[{gettext("low"), "low"}, {gettext("normal"), "normal"}, {gettext("high"), "high"}, {gettext("urgent"), "urgent"}]}
              />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save ticket")}</.button>
                <.button type="button" phx-click="cancel_new">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>
          </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers (MASKING INVARIANT) -------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Support"), leaf]

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  defp support_path(mount), do: Mount.label(mount, :support_path, "/support")

  defp status_variant(:open), do: "info"
  defp status_variant(:pending), do: "warn"
  defp status_variant(:on_hold), do: "mut"
  defp status_variant(:resolved), do: "ok"
  defp status_variant(:closed), do: "ok"
  defp status_variant(_), do: "mut"

  defp status_label(:open), do: gettext("open")
  defp status_label(:pending), do: gettext("pending")
  defp status_label(:on_hold), do: gettext("on hold")
  defp status_label(:resolved), do: gettext("resolved")
  defp status_label(:closed), do: gettext("closed")
  defp status_label(other), do: Samen.UI.Names.name(other)

  defp priority_variant(:low), do: "mut"
  defp priority_variant(:normal), do: "info"
  defp priority_variant(:high), do: "warn"
  defp priority_variant(:urgent), do: "bad"
  defp priority_variant(_), do: "mut"

  defp priority_label(:low), do: gettext("low")
  defp priority_label(:normal), do: gettext("normal")
  defp priority_label(:high), do: gettext("high")
  defp priority_label(:urgent), do: gettext("urgent")
  defp priority_label(other), do: Samen.UI.Names.name(other)

  defp sla_cell(%{breached: true}) do
    Samen.UI.Value.pill("bad", gettext("SLA breached"))
  end

  defp sla_cell(%{sla_breach_at: %DateTime{} = dt, status: status})
       when status not in [:resolved, :closed] do
    now = DateTime.utc_now()

    case DateTime.diff(dt, now, :second) do
      secs when secs < 0 ->
        Samen.UI.Value.pill("bad", gettext("SLA breached"))

      secs when secs < 3600 ->
        mins = div(secs, 60)
        Samen.UI.Value.pill("warn", gettext("%{count}m left", count: mins))

      secs when secs < 86_400 ->
        gettext("%{count}h left", count: div(secs, 3600))

      secs ->
        gettext("%{count}d left", count: div(secs, 86_400))
    end
  end

  defp sla_cell(_), do: "—"

  defp csat_display(nil), do: "—"
  defp csat_display(avg) when is_float(avg), do: Samen.Format.number(avg)
  defp csat_display(avg), do: to_string(avg)
end
