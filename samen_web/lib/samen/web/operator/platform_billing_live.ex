defmodule Samen.Web.Operator.PlatformBillingLive do
  @moduledoc """
  Framework OPERATOR / Platform billing page (ADR-010 §4b) — the PLATFORM billing its tenants.
  Each row is a tenant's subscription TO the SaaS (plan/MRR/status, customer PII CLEAR), the
  invoices the SaaS issues tenants, dunning/past-due, and the total platform MRR.

  ## Reconciliation (ADR-010 §4b.1)

  The total platform MRR here is `sum(monthly Price for active subscriptions)` over the operator
  org — the SAME MRR logic the ADR-009 `Billing.Reads` uses, scoped to the operator org. It is
  the subject-level, exact view; the token-blind `AggregateLive` is the same number with small
  cohorts suppressed. A reconciliation test pins the two equal on the unsuppressed seed.

  The numbers cover the whole book and are counted in SQL (`Reads.platform_billing_result/2`). The two lists beside them, the newest
  first, are read a page at a time, each with a pager of its own.

  Reads the operator org's OWN Billing rows on the TENANT plane, so the SaaS's own customers
  (the tenant orgs) render in the clear. NEVER unwraps a `%Masked{}`; NO plaintext branch.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.Web.{ListState, Operator, Page}
  alias Samen.Web.Operator.Reads
  alias Samen.Web.Reads.Guard

  @page_size 50
  @lists %{"subscriptions" => :subscriptions, "invoices" => :invoices}

  @impl true
  def mount(_params, session, socket) do
    socket = assign_mount(socket, session)
    {:ok, load(socket)}
  end

  @doc false
  def load(socket) do
    mount = socket.assigns[:samen_mount]
    operator_org_id = mount && Operator.org_id(mount)

    case operator_org_id do
      nil ->
        failed(socket, no_org: true, load_error: false)

      _org_id ->
        scope = Operator.scope(mount)

        first = %ListState{sort: {:inserted_at, :desc}, page_size: @page_size}

        with {:ok, billing} <- Reads.platform_billing_result(mount, scope),
             {:ok, subscriptions} <- read_page(:subscriptions, mount, scope, first),
             {:ok, invoices} <- read_page(:invoices, mount, scope, first) do
          assign(socket,
            no_org: false,
            load_error: false,
            billing: billing,
            subscriptions: subscriptions,
            invoices: invoices,
            states: %{subscriptions: first, invoices: first}
          )
        else
          # A failed read is NOT "$0 MRR, no subscriptions": the page says it could not load.
          {:error, :forbidden} -> failed(socket, no_org: false, load_error: :forbidden)
          {:error, _} -> failed(socket, no_org: false, load_error: true)
        end
    end
  end

  defp failed(socket, assigns) do
    billing = %{subscriptions: 0, invoices: 0, past_due: 0, mrr_cents: 0, past_due_cents: 0, active_subs: 0}
    assign(socket, [billing: billing, subscriptions: %Page{}, invoices: %Page{}, states: %{}] ++ assigns)
  end

  defp read_page(:subscriptions, mount, scope, state), do: mount |> Reads.billing_subscriptions_page(scope, state) |> page_result()
  defp read_page(:invoices, mount, scope, state), do: mount |> Reads.billing_invoices_page(scope, state) |> page_result()

  defp page_result(%Page{error: nil} = page), do: {:ok, page}
  defp page_result(%Page{error: error}), do: {:error, error}

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket)}

  # `list` and `dir` come from the browser: a list this page does not have, or a step past an end, changes nothing.
  def handle_event("turn_page", %{"list" => list, "dir" => dir}, socket) do
    with {:ok, key} <- Map.fetch(@lists, list),
         {:ok, state} <- Map.fetch(socket.assigns.states, key),
         {:ok, state} <- turn(state, socket.assigns[key], dir),
         mount = socket.assigns.samen_mount,
         {:page, {:ok, page}} <- {:page, read_page(key, mount, Operator.scope(mount), state)} do
      {:noreply, assign(socket, [{key, page}, {:states, Map.put(socket.assigns.states, key, state)}])}
    else
      {:page, {:error, _}} -> {:noreply, failed(socket, no_org: false, load_error: true)}
      _ -> {:noreply, socket}
    end
  end

  defp turn(state, %Page{has_more: true, next_cursor: next}, "next") when next != nil,
    do: {:ok, %{state | cursor: next, cursor_stack: [state.cursor | state.cursor_stack]}}

  defp turn(%{cursor_stack: [previous | rest]} = state, _page, "prev"), do: {:ok, %{state | cursor: previous, cursor_stack: rest}}
  defp turn(_state, _page, _dir), do: :error

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-billing">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:billing} />
        </:sidebar>

        <.topbar title={gettext("Platform billing")} crumbs={[gettext("Operator plane"), gettext("Platform billing")]} />

        <%= if @no_org do %>
          <div class="wrap">
            <div class="card" id="no-org" style="padding:22px 20px;color:var(--muted)">
              {gettext("No operator org resolved.")}
            </div>
          </div>
        <% else %>
          <%= if @load_error do %>
            <div class="wrap" id="billing-load-error">
              <.error_state
                title={if @load_error == :forbidden, do: gettext("Not permitted")}
                body={Guard.message(@load_error)}
                retry_event={if @load_error != :forbidden, do: "retry_load"}
              />
            </div>
          <% else %>
          <div class="metrics">
            <.metric label={gettext("Platform MRR")} value={dollars(@billing.mrr_cents)} sub={gettext("active subscriptions")}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 2v20M17 5H9.5a3.5 3.5 0 0 0 0 7h5a3.5 3.5 0 0 1 0 7H6" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Active subs")} value={@billing.active_subs} sub={gettext("tenants on a plan")}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M20 6 9 17l-5-5" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Past due")} value={dollars(@billing.past_due_cents)} sub={ngettext("%{count} invoice", "%{count} invoices", @billing.past_due)}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <circle cx="12" cy="12" r="9" /><path d="M12 7v5l3 2" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <div id="subscriptions">
              <div class="gtitle">
                <h3>{gettext("Tenant subscriptions")}</h3>
                <span class="n">{@billing.subscriptions}</span>
                <span class="lane">{gettext("· each is a tenant's subscription TO the SaaS · customer in the clear")}</span>
              </div>
              <.empty_state
                :if={@subscriptions.items == []}
                class="subscriptions-empty"
                icon="↻"
                title={gettext("No tenant subscriptions yet.")}
                body={gettext("Each tenant's subscription to your platform appears here once billing is set up.")}
              />
              <.data_table :if={@subscriptions.items != []}>
                <:head>
                  <th style="width:30%">{gettext("Customer (tenant)")}</th>
                  <th style="width:26%">{gettext("Billing email")}</th>
                  <th style="width:16%">{gettext("Plan")}</th>
                  <th style="width:14%">{gettext("Status")}</th>
                  <th style="width:14%">{gettext("MRR")}</th>
                </:head>
                <tr :for={s <- @subscriptions.items} class="subscription-row" id={"subscription-#{s.id}"}>
                  <td class="s-customer" style="font-weight:500;color:#3a3b45">
                    {customer_name(s.__customer__)}
                  </td>
                  <td class="s-email" style="font-size:12px;color:var(--muted)">
                    {customer_email(s.__customer__)}
                  </td>
                  <td class="s-plan" style="color:var(--muted)">{plan_label(s.__plan__)}</td>
                  <td class="s-status">
                    <.pill variant={status_variant(s.status)}>{Samen.UI.Names.name(s.status)}</.pill>
                  </td>
                  <td class="s-mrr" style="color:var(--muted)">{dollars(s.__mrr_cents__)}</td>
                </tr>
              </.data_table>
              <.pager list="subscriptions" page={@subscriptions} state={@states[:subscriptions]} />
            </div>

            <div id="invoices" style="margin-top:18px">
              <div class="gtitle">
                <h3>{gettext("Invoices & dunning")}</h3>
                <span class="n">{@billing.invoices}</span>
                <span class="lane">{gettext("· invoices the SaaS issues tenants · past-due flagged")}</span>
              </div>
              <.empty_state
                :if={@invoices.items == []}
                class="invoices-empty"
                icon="☰"
                title={gettext("No invoices yet.")}
                body={gettext("Invoices you issue to tenants appear here, with past-due dunning flagged.")}
              />
              <.data_table :if={@invoices.items != []}>
                <:head>
                  <th style="width:34%">{gettext("Customer (tenant)")}</th>
                  <th style="width:18%">{gettext("Amount due")}</th>
                  <th style="width:18%">{gettext("Due date")}</th>
                  <th style="width:15%">{gettext("Status")}</th>
                  <th style="width:15%">{gettext("Dunning")}</th>
                </:head>
                <tr :for={inv <- @invoices.items} class="invoice-row" id={"invoice-#{inv.id}"}>
                  <td class="i-customer" style="font-weight:500;color:#3a3b45">
                    {customer_name(inv.__customer__)}
                  </td>
                  <td class="i-amount" style="color:var(--muted)">{Samen.Web.Billing.Live.invoice_amount(inv, inv.amount_due_cents)}</td>
                  <td class="i-due" style="color:var(--muted);font-size:12px">{due_date(inv.due_date)}</td>
                  <td class="i-status">
                    <.pill variant={invoice_variant(inv.status)}>{Samen.UI.Names.name(inv.status)}</.pill>
                  </td>
                  <td class="i-dunning">
                    <.pill :if={inv.__past_due__} variant="bad">{gettext("past due")}</.pill>
                    <span :if={not inv.__past_due__} style="color:var(--muted)">—</span>
                  </td>
                </tr>
              </.data_table>
              <.pager list="invoices" page={@invoices} state={@states[:invoices]} />
            </div>
          </div>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers -----------------------------------------------------------------

  # shown only when there is another page
  defp pager(assigns) do
    ~H"""
    <div :if={@page.has_more or (@state && @state.cursor_stack != [])} class="list-footer" style="display:flex;align-items:center;gap:10px;margin-top:10px">
      <.button phx-click="turn_page" phx-value-list={@list} phx-value-dir="prev" disabled={@state.cursor_stack == []} aria-label={gettext("Previous page of %{list}", list: @list)} busy_text="…">
        {gettext("‹ Prev")}
      </.button>
      <.button phx-click="turn_page" phx-value-list={@list} phx-value-dir="next" disabled={not @page.has_more} aria-label={gettext("Next page of %{list}", list: @list)} busy_text="…">
        {gettext("Next ›")}
      </.button>
    </div>
    """
  end

  defp customer_name(nil), do: "—"
  defp customer_name(%{billing_name: name}), do: render_name(name)
  defp customer_name(_), do: "—"

  defp customer_email(nil), do: "—"
  defp customer_email(%{billing_email: email}), do: render_email(email)
  defp customer_email(_), do: "—"

  defp plan_label(nil), do: "—"
  defp plan_label(%{label: label}) when is_binary(label) and label != "", do: label
  defp plan_label(%{name: name}), do: name
  defp plan_label(_), do: "—"

  defp due_date(%DateTime{} = dt), do: Samen.Format.date(dt, zone: "Etc/UTC")
  defp due_date(_), do: "—"

  defp status_variant(:active), do: "ok"
  defp status_variant(:past_due), do: "bad"
  defp status_variant(:trialing), do: "info"
  defp status_variant(_), do: "mut"

  defp invoice_variant(:paid), do: "ok"
  defp invoice_variant(:open), do: "warn"
  defp invoice_variant(:draft), do: "mut"
  defp invoice_variant(_), do: "mut"
end
