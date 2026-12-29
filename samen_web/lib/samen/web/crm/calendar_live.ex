defmodule Samen.Web.CRM.CalendarLive do
  @moduledoc """
  Framework CRM / Calendar page — opportunities positioned by their `:close_date` on a month
  grid, the G2 CALENDAR view and the FIRST client of the generic
  `Samen.Web.Reads.calendar_by_day!/3` (T52/WS-G) rendered through `Samen.UI.calendar/1`.

  ## Framework-first (T52)

  This LiveView is THIN wiring over two framework primitives — it re-implements neither
  windowing/bucketing nor grid rendering:

    * READ — `Samen.Web.CRM.Reads.opportunity_calendar/3` builds a day-keyed
      `%Samen.Web.Board{}` via `calendar_by_day!/3`: Opportunities WINDOWED to the displayed
      month and bucketed by `:close_date` into ORDERED, per-day-BOUNDED columns, org-scoped by
      construction (unconditional OrgScope, inherited from `group_by!/3` — the T50 boundary).
    * RENDER — `Samen.UI.calendar/1` lays that `%Board{}` out as a month grid; this module
      supplies only the CRM-specific `:event` (opportunity name/value/status) and computes the
      month + prev/next navigation params. Any other domain reuses `calendar/1` with its own
      event slot at ≈0 LOC.

  ## No-JS navigation floor (ADR-042/T113)

  Month navigation is `?month=YYYY-MM` on this same route: prev/next render as real `<a href>`
  links, so a JS-off client changes months by ordinary GET (`handle_params/3` re-reads the
  window). The grid, each day's events, and each per-day count are all server-rendered — the
  calendar is not JS-only. A hostile/garbage `?month=` is parsed fail-safe to the current
  month (`Samen.UI.Calendar.parse_month/2`), never a crash.

  ## Masking

  Opportunities are NON-PII (no vault field on an event) and the date facet `:close_date` is
  non-vaulted (`calendar_by_day!/3` would REFUSE a vaulted date field via
  `Samen.Web.Reads.MaskedGroupKeyError`), so no event field masks and no per-plane masking
  proof is required for this surface. Reads still ride Ash/OrgScope.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2, crm_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.UI.Calendar
  alias Samen.Web.Board
  alias Samen.Web.CRM.Reads
  alias Samen.Web.Reads.Guard
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    month = Calendar.parse_month(Map.get(params, "month"), Samen.TimeZones.today())
    {:ok, socket |> assign(org_id: org_id, month: month) |> LoadOnce.mounted(session, {org_id, month}, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    month = Calendar.parse_month(Map.get(params, "month"), socket.assigns[:month] || Samen.TimeZones.today())
    {:noreply, socket |> assign(org_id: org_id, month: month, return_to: return_path(uri)) |> LoadOnce.params({org_id, month}, &load(&1, org_id))}
  end

  @doc false
  def load(socket, org_id, month \\ nil)

  def load(socket, nil, month) do
    month = month || socket.assigns[:month] || Samen.TimeZones.today()

    socket
    |> ensure_return_to()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      month: Calendar.first_of_month(month),
      board: %Board{groups: [], group_field: :close_date},
      total_opps: 0,
      board_error: nil
    )
    |> assign(acting_scope: nil, actor_state: :ok)
    |> assign_nav_hrefs(nil)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read.
  def load(socket, org_id, month) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, month, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id, month)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, nil)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id, nil)

  defp load_refused(socket, org_id, month) do
    month = Calendar.first_of_month(month || socket.assigns[:month] || Samen.TimeZones.today())

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      month: month,
      board: %Board{groups: [], group_field: :close_date},
      total_opps: 0,
      board_error: nil
    )
    |> assign_nav_hrefs(org_id)
  end

  defp load_for(socket, org_id, month, scope) do
    mount = socket.assigns.samen_mount
    month = Calendar.first_of_month(month || socket.assigns[:month] || Samen.TimeZones.today())

    # A FAILED read is not an empty month (WP6): the calendar shows the kit error state + retry.
    {board, board_error} =
      case Reads.opportunity_calendar_result(mount, scope, month) do
        {:ok, %{board: board}} -> {board, nil}
        {:error, :unavailable} -> {%Board{groups: [], group_field: :close_date}, Guard.message()}
        {:error, _denied} -> {%Board{groups: [], group_field: :close_date}, nil}
      end

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      month: month,
      board: board,
      total_opps: total_opps(board),
      board_error: board_error
    )
    |> assign_nav_hrefs(org_id)
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns.month)}
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # The no-JS prev/next month links — real `?org=&month=YYYY-MM` GETs on this same route.
  defp assign_nav_hrefs(socket, org_id) do
    month = socket.assigns.month

    assign(socket,
      prev_href: month_href(org_id, Calendar.prev_month(month)),
      next_href: month_href(org_id, Calendar.next_month(month))
    )
  end

  defp month_href(org_id, %Date{} = month) do
    org = if org_id, do: "org=#{org_id}&", else: ""
    "?#{org}month=#{month_param(month)}"
  end

  defp month_param(%Date{year: y, month: m}), do: "#{y}-#{String.pad_leading(to_string(m), 2, "0")}"

  # The sum of the groups' EXACT counts. A group whose count aggregate failed has `count: nil`
  # ("total unknown", see `Samen.Web.Reads` `safe_count/2`): the total is then unknown too (`nil`
  # renders an em dash), never the number of rows that happened to be loaded.
  @doc false
  def total_opps(%Board{groups: groups}) do
    if Enum.any?(groups, &is_nil(&1.count)), do: nil, else: Enum.sum(Enum.map(groups, & &1.count))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-calendar">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_calendar} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Calendar")} crumbs={crumbs(@samen_mount, @org_id, gettext("Calendar"))} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Calendar")} nothing={gettext("there are no opportunities to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>

          <div class="metrics">
            <.metric label={gettext("Opportunities this month")} value={@total_opps} sub={gettext("by close date")} error={@board_error != nil}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <rect x="3" y="4" width="18" height="17" rx="2" /><path d="M3 9h18M8 2v4M16 2v4" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <.calendar
              id="crm-cal"
              board={@board}
              month={@month}
              prev_href={@prev_href}
              next_href={@next_href}
              empty_cell_text=""
              error={@board_error}
              retry_event="retry_load"
            >
              <:event :let={opp}>
                <div class="opp-ev" id={"opp-#{opp.id}"}>
                  <span class="mono opp-ev-name">{opp.name}</span>
                  <span class="opp-ev-meta">
                    <span class="mono num">{dollars(opp.value)}</span>
                    <.pill variant={status_variant(opp.status)}>{Samen.UI.Names.name(opp.status)}</.pill>
                  </span>
                </div>
              </:event>
            </.calendar>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("CRM"), leaf]

  defp status_variant(:open), do: "info"
  defp status_variant(:won), do: "ok"
  defp status_variant(:lost), do: "bad"
  defp status_variant(:on_hold), do: "warn"
  defp status_variant(s) when is_binary(s), do: status_variant(String.to_atom(s))
  defp status_variant(_), do: "mut"

  defp dollars(%Money{} = money), do: Samen.Format.cents(money)

  defp dollars(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  defp dollars(_), do: Samen.Format.cents(0)
end
