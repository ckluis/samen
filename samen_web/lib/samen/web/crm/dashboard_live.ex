defmodule Samen.Web.CRM.DashboardLive do
  @moduledoc """
  Framework CRM / Dashboard page — the tenant-plane analytics dashboard (G8, T56) and the FIRST
  client of the generic chart/dashboard kit (`Samen.Web.Reads.aggregate_by!/3` +
  `time_series!/3` → `Samen.UI.dashboard/1` + `bar_chart/1` / `pie_chart/1` / `line_chart/1`).

  ## Framework-first (T56)

  This LiveView is THIN wiring over the framework primitives — it re-implements neither
  aggregation nor charting:

    * READ — `Samen.Web.CRM.Reads.crm_dashboard/2` builds three `%Samen.Web.Series{}` (pipeline
      value by stage, opportunities by status, opportunities closing over time) via the generic
      aggregate primitives: every slice a DB aggregate (`Ash.count!`/`Ash.sum!`), org-scoped by
      construction, bounded to a capped slice/bucket set — no rows ever leave Postgres.
    * RENDER — `Samen.UI.dashboard/1` lays out the tiles; `metric/1` renders the stat cards;
      `bar_chart/1` / `pie_chart/1` / `line_chart/1` render each `%Series{}` as server-computed
      inline SVG with an accessible table fallback. Any domain reuses these at ≈0 authored LOC.

  ## Masking / aggregate-leak posture

  Opportunities are NON-PII: the aggregated facets (`:pipeline_id`, `:status`, `:close_date`)
  and the summed measure (`:value`) are all non-vaulted, so no chart label/axis/tooltip and no
  summed number can expose a secret. This is VERIFIED refutably in the tests (anchored against
  the vaulted `Person.full_name`), and the primitives REFUSE a vault-routed dimension
  (`MaskedGroupKeyError`) or a vault-routed SUM/AVG measure (`MaskedMeasureError`) by
  construction — that unconditional refusal, not any option, is the disclosure guarantee.

  ## No-JS floor

  The dashboard grid, every stat tile, and every chart's SVG geometry + data table are all in
  the server-rendered DOM — legible with JS off, no external charting CDN.

  ## T76/I3 — conversion, win-rate, activity leaderboard

  Three more G8 tiles, ALL built on the same `Samen.Web.CRM.Reads.crm_dashboard/3` call (no
  extra round trip): `:rates` (`pipeline_rates/2` — win-rate on a CLOSED-deals basis, conversion
  on an ALL-CREATED basis; see that function's doc for why the two denominators intentionally
  differ) rendered as two more `metric/1` tiles, and `:leaderboard`
  (`activity_leaderboard/3` — org members ranked by CRM-anchored activity volume) rendered via
  `data_table/1`. Both rates are `nil` (rendered "—") rather than a fabricated `0%` when their
  denominator is zero (honest-empty), and BOTH tiles disclose their raw denominator alongside
  the percentage (fix round 1, LOW-3 — symmetric disclosure). The leaderboard's `owner_id` is a
  plain, structurally non-vaulted uuid (`Task.owner_id` — see `activity_leaderboard/3`'s doc);
  this tile renders it directly and never calls `Samen.Api.PiiResolution` — there is no vault
  field on this path. `activity_leaderboard/3` ranks BEFORE capping (fix round 1, MED-1) — this
  tile renders the `:capped`/`:hidden_owners`/`:hidden_count` disclosure whenever it binds,
  mirroring `Samen.UI.Map`'s `geo-map-capped` idiom (a visible `data-capped="true"` paragraph,
  not a silently-truncated table).
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2, crm_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CRM.Reads
  alias Samen.Web.Reads.Guard
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Series
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @empty %{
    value_by_stage: %Series{points: [], measure: {:sum, :value}, dimension: :pipeline_id},
    by_status: %Series{points: [], measure: :count, dimension: :status},
    closing_over_time: %Series{points: [], measure: :count, dimension: :bucket},
    stats: %{companies: 0, contacts: 0, open_opps: 0, pipeline_value: nil},
    # T76/I3 — honest-empty defaults: nil rates (never a fabricated 0%), an empty leaderboard.
    rates: %{win_rate: nil, conversion_rate: nil, won: 0, lost: 0, open: 0, on_hold: 0},
    leaderboard: %{rows: [], capped: false, shown: 0, hidden_owners: 0, hidden_count: 0},
    errors: %{}
  }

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
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, dash: @empty)
    |> assign(acting_scope: nil, actor_state: :ok)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read.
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
  # same load a refused navigation does, so no tile the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: org_id}} = socket), do: load_refused(socket, org_id)

  defp load_refused(socket, org_id), do: socket |> ensure_return_to() |> assign(no_org: false, org_id: org_id, dash: @empty)

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount
    dash = safe_dashboard(mount, scope)

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, dash: dash)
  end

  # `crm_dashboard/3` guards every tile's read itself (WP6): a failing tile is named in
  # `dash.errors` and keeps an empty default; the other tiles still render. It no longer raises,
  # so a database error here cannot loop the LiveView through reconnects (audit F05).
  defp safe_dashboard(mount, scope), do: Reads.crm_dashboard(mount, scope)

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id)}
  end

  # The tile/metric error for `key`: the generic, value-free copy, or nil when the tile read.
  defp tile_error(dash, key), do: if(Map.has_key?(dash.errors, key), do: Guard.message())
  defp metric_error?(dash, key), do: Map.has_key?(dash.errors, key)

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-dashboard">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_dashboard} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Dashboard")} crumbs={crumbs(@samen_mount, @org_id, gettext("Dashboard"))} />
        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Dashboard")} nothing={gettext("there is no dashboard to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>

          <.error_state
            :if={@dash.errors != %{}}
            title={gettext("Some figures couldn't be loaded")}
            body={Guard.message()}
            retry_event="retry_load"
          />

          <.dashboard id="crm-dash-grid">
            <:tile title={gettext("Companies")}>
              <.metric label={gettext("Companies")} value={@dash.stats.companies} error={metric_error?(@dash, :companies)} />
            </:tile>
            <:tile title={gettext("Contacts")}>
              <.metric label={gettext("Contacts")} value={@dash.stats.contacts} error={metric_error?(@dash, :contacts)} />
            </:tile>
            <:tile title={gettext("Open opportunities")}>
              <.metric label={gettext("Open")} value={@dash.stats.open_opps} error={metric_error?(@dash, :open_opps)} />
            </:tile>
            <:tile title={gettext("Pipeline value")}>
              <.metric label={gettext("Value")} value={dollars(@dash.stats.pipeline_value)} sub={gettext("open pipeline")} error={metric_error?(@dash, :pipeline_value)} />
            </:tile>

            <%!-- T76/I3 — win-rate (closed-deals basis) + conversion-rate (all-created basis).
                 See Samen.Web.CRM.Reads.pipeline_rates/2 for the two denominators; a nil rate
                 (no closed/no created deals yet) renders "—", never a fabricated 0%. Fix round
                 1 LOW-3: both tiles disclose their raw denominator, symmetrically. --%>
            <:tile title={gettext("Win rate")} error={tile_error(@dash, :rates)}>
              <.metric label={gettext("Win rate")} value={pct(@dash.rates.win_rate)} sub={gettext("%{won} won / %{closed} closed", won: @dash.rates.won, closed: @dash.rates.won + @dash.rates.lost)} />
            </:tile>
            <:tile title={gettext("Conversion rate")} error={tile_error(@dash, :rates)}>
              <.metric label={gettext("Conversion")} value={pct(@dash.rates.conversion_rate)} sub={gettext("%{won} won / %{created} created", won: @dash.rates.won, created: @dash.rates.won + @dash.rates.lost + @dash.rates.open + @dash.rates.on_hold)} />
            </:tile>

            <:tile title={gettext("Pipeline value by stage")} span={2} error={tile_error(@dash, :value_by_stage)}>
              <.bar_chart id="dash-value-by-stage" series={@dash.value_by_stage} format={&money_cents/1} />
            </:tile>

            <:tile title={gettext("Opportunities by status")} error={tile_error(@dash, :by_status)}>
              <.pie_chart id="dash-by-status" series={@dash.by_status} />
            </:tile>

            <:tile title={gettext("Closing over time")} span={2} error={tile_error(@dash, :closing_over_time)}>
              <.line_chart id="dash-closing-over-time" series={@dash.closing_over_time} />
            </:tile>

            <%!-- T76/I3 — activity leaderboard: org members ranked by CRM-anchored activity
                 volume (Samen.Web.CRM.Reads.activity_leaderboard/3). owner_id is a plain,
                 structurally non-vaulted uuid (see that function's doc) — rendered directly,
                 never resolved through the vault. Fix round 1 MED-1: ranked BEFORE capped, so
                 the true top performer always appears; the cap — when it binds — is DISCLOSED
                 (mirrors Samen.UI.Map's geo-map-capped idiom), never silently swallowed. --%>
            <:tile title={gettext("Activity leaderboard")} span={2} error={tile_error(@dash, :leaderboard)}>
              <div id="dash-leaderboard">
                <%= if @dash.leaderboard.rows == [] do %>
                  <p class="chart-empty">{gettext("No activity yet")}</p>
                <% else %>
                  <.data_table>
                    <:head>
                      <th>{gettext("Rank")}</th>
                      <th>{gettext("Owner")}</th>
                      <th>{gettext("Activities")}</th>
                    </:head>
                    <tr :for={row <- @dash.leaderboard.rows} id={"lb-row-#{row.rank}"} data-owner-id={row.owner_id}>
                      <td>{row.rank}</td>
                      <td class="ov-name">{owner_label(row.owner_id)}</td>
                      <td>{row.count}</td>
                    </tr>
                  </.data_table>
                  <p :if={@dash.leaderboard.capped} class="chart-empty" data-capped="true">
                    {cap_disclosure(@dash.leaderboard)}
                  </p>
                <% end %>
              </div>
            </:tile>
          </.dashboard>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers -----------------------------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("CRM"), leaf]

  # A value-by-stage slice's `value` is a Money sum in cents → dollars.
  defp money_cents(%Series.Point{value: cents}) when is_integer(cents), do: dollars_cents(cents)
  defp money_cents(%Series.Point{value: v}), do: to_string(v)

  defp dollars(%Money{} = money), do: Samen.Format.cents(money)
  defp dollars(cents) when is_integer(cents), do: dollars_cents(cents)
  defp dollars(_), do: Samen.Format.cents(0, decimals: 0)

  defp dollars_cents(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  # T76/I3 — a rate is a fraction 0.0..1.0 or nil (honest-empty: no closed/created deals
  # yet). nil renders "—", never a fabricated "0.0%".
  defp pct(nil), do: "—"
  defp pct(rate) when is_float(rate) or is_integer(rate),
    do: Samen.Format.number(rate * 100 / 1, decimals: 1) <> "%"

  defp pct(_), do: "—"

  # T76/I3 — the leaderboard's owner label. `owner_id` is a plain, non-vaulted uuid (see
  # `Samen.Web.CRM.Reads.activity_leaderboard/3`'s doc) — there is no name to resolve, so
  # this renders a short, stable, non-secret id chip. NEVER calls PiiResolution/reveal.
  defp owner_label(nil), do: "—"
  defp owner_label(owner_id) when is_binary(owner_id), do: gettext("Member %{id}", id: String.slice(owner_id, 0, 8))
  defp owner_label(other), do: to_string(other)

  # T76/I3 P2 (phase6-punchlist) — the leaderboard cap disclosure.
  #
  # `hidden_owners` is EXACT when the discovery pool was NOT capped (the common case:
  # fewer distinct owners than `:discovery_limit`), and `nil` when the pool ITSELF was
  # capped (>discovery_limit distinct owners — mirrors geo_markers!/3's capped_count
  # `nil`, never a fabricated number).
  #
  # The honesty distinction P2 fixes: with a KNOWN count, every member was ranked, so
  # "Showing the top N members" is an ordinally TRUE claim. With `nil`, ranking ran over
  # a BOUNDED SAMPLE of the roster — the overall top performer may lie OUTSIDE it — so
  # "the top" would be ordinally FALSE. That branch says "ranked within a bounded sample"
  # and makes no top-of-roster claim. `hidden_count` (withheld activities) is exact in
  # BOTH branches regardless of which cap bound the read.
  @doc false
  def cap_disclosure(%{shown: shown, hidden_owners: nil, hidden_count: hidden_count}) do
    gettext("Showing %{shown} members ranked within a bounded sample (the full roster exceeds the ranking pool, so the overall top performer is not guaranteed shown) — %{activities} more activities not shown.", shown: shown, activities: hidden_count)
  end

  def cap_disclosure(%{shown: shown, hidden_owners: hidden_owners, hidden_count: hidden_count})
      when is_integer(hidden_owners) do
    gettext("Showing the top %{shown} members — %{members} more member(s), %{activities} more activities not shown.", shown: shown, members: hidden_owners, activities: hidden_count)
  end
end
