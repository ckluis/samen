defmodule Samen.Web.Billing.UsageLive do
  @moduledoc """
  Framework Billing / USAGE page (T163; ADR-051 P4) — the tenant usage panel: how much
  of each metered metric the org has used per billing period, host-agnostic (ADR-009).
  Every host that mounts `samen_module_routes(:billing, ...)` inherits it at
  `<billing path>/usage` with no host change.

  Read-ONLY. A lens over `Samen.Web.Billing.Reads.usage/2`, the derived `Usage` tallies
  (`Samen.Billing.UsageTally` recomputes them from the insert-only ledger). Usage is
  captured by `Samen.Billing.Meter.record/3`, never authored here, so the page exposes no
  write affordance on either plane.

  ## Quantities only — never a local price (ADR-051 D2)

  The page shows quantities: how much was used, and how much of that has been sent to
  the billing provider. It shows NO amount, rate or spend estimate. Money is MIRRORED
  from the provider, never computed in samen (`Samen.Billing.Mirror`), so what the org
  is charged is on the provider's invoice, which the page links to instead.

  Non-PII: every column is a bounded metric atom, an integer or a timestamp, so both
  planes render the same values and nothing is masked.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Billing.Live, only: [assign_mount: 2, billing_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.Billing.Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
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
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> ensure_return_to()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, rows: [], load_error: nil)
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
  # same load a refused navigation does, so no row the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, rows: [], load_error: nil)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    {rows, load_error} =
      case Reads.usage_result(mount, scope) do
        {:ok, rows} -> {rows, nil}
        {:error, :unavailable} -> {[], Samen.Web.Reads.Guard.message()}
        {:error, _denied} -> {[], nil}
      end

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, rows: rows, load_error: load_error)
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="billing-usage">
      <.app_shell>
        <:sidebar>
          <.billing_sidebar mount={@samen_mount} org_id={@org_id} active={:billing_usage} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Usage")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Billing"), gettext("Usage")]} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Usage")} nothing={gettext("there is no usage to show")} />
        <% true -> %>
          <div class="wrap">
            <div id="usage">
              <div class="gtitle">
                <h3>{gettext("Metered usage by period")}</h3>
                <span class="n">{length(@rows)}</span>
                <span class="lane">{gettext("· quantities only")}</span>
              </div>

              <p id="usage-charges-note" style="font-size:12px;color:var(--muted);margin:0 0 12px">
                <.sentence text={gettext("Charges for this usage appear on your <link>invoices</link> from your billing provider.")}>
                  <:tag :let={words} name="link"><a href={"#{billing_path(@return_to)}/invoices?org=#{@org_id}"} id="usage-invoices-link">{words}</a></:tag>
                </.sentence>
              </p>

              <.error_state :if={@load_error} class="usage-error" body={@load_error} retry_event="retry_load" />

              <.empty_state
                :if={@rows == [] and is_nil(@load_error)}
                class="usage-empty"
                icon="∅"
                title={gettext("No metered usage yet.")}
                body={gettext("Usage appears here once it is recorded and tallied for a billing period.")}
              />

              <.data_table :if={@rows != []}>
                <:head>
                  <th style="width:22%">{gettext("Metric")}</th>
                  <th style="width:30%">{gettext("Period")}</th>
                  <th style="width:16%">{gettext("Used")}</th>
                  <th style="width:16%">{gettext("Sent to provider")}</th>
                  <th style="width:16%">{gettext("Status")}</th>
                </:head>
                <tr :for={row <- @rows} class="usage-row" id={"usage-#{row.id}"}>
                  <td class="u-metric" style="font-weight:500;color:#3a3b45">{metric_label(row.metric)}</td>
                  <td class="u-period" style="color:var(--muted)">{period(row.period_start, row.period_end)}</td>
                  <td class="u-quantity" style="font-weight:500;color:#3a3b45">{count(row.quantity)}</td>
                  <td class="u-reported" style="color:var(--muted)">{count(row.reported_quantity)}</td>
                  <td class="u-status">
                    <.pill variant={status_variant(row)}>{status_label(row)}</.pill>
                  </td>
                </tr>
              </.data_table>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # The mount's path prefix, from the current URL (the SettingsLive derivation).
  defp billing_path(nil), do: "/billing"

  # The page is `<prefix>/usage` or `<prefix>/settings`: the prefix is the page's path without its last segment, whatever
  # the prefix is (`/billing`, `/app/billing`).
  defp billing_path(return_to) do
    return_to
    |> String.split("?")
    |> hd()
    |> Path.dirname()
    |> case do
      path when path in ["", "/", "."] -> "/billing"
      path -> path
    end
  end

  defp metric_label(:api_calls), do: gettext("API calls")
  defp metric_label(:seats), do: gettext("Seats")
  defp metric_label(:storage_gb), do: gettext("Storage (GB)")
  defp metric_label(:events), do: gettext("Events")
  defp metric_label(:messages), do: gettext("Messages")
  defp metric_label(:custom_metric), do: gettext("Custom metric")
  defp metric_label(other), do: Samen.UI.Names.name(other)

  defp period(%DateTime{} = from, %DateTime{} = to), do: "#{date(from)} – #{date(to)}"
  defp period(%DateTime{} = from, _), do: gettext("from %{date}", date: date(from))
  defp period(_, _), do: "—"

  defp date(%DateTime{} = dt), do: Samen.UI.DayNames.date(dt, "Etc/UTC")

  # these are counts, not amounts
  defp count(n) when is_integer(n), do: Samen.Format.number(n, group: true)
  defp count(_), do: "0"

  defp status_label(%{quantity: q, reported_quantity: r}) when is_integer(q) and is_integer(r) and q > r,
    do: gettext("%{count} not yet sent", count: count(q - r))

  defp status_label(_), do: gettext("sent")

  defp status_variant(%{quantity: q, reported_quantity: r}) when is_integer(q) and is_integer(r) and q > r,
    do: "info"

  defp status_variant(_), do: "ok"
end
