defmodule Samen.Web.Billing.InvoicesLive do
  @moduledoc """
  Framework Billing / Invoices page — the inherited Billing domain rendered as real UI,
  host-agnostic (ADR-009).

  The invoice carries NO PII; the joined customer's `billing_name` (PII) is resolved
  through PiiResolution (tenant CLEAR / operator ••••). Renders whatever the resolver
  returned.

  ## A3 retrofit — ListLive + sanctioned CRUD

  The list rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  `Reads.invoices_page/3` buys sort/filter/keyset-pagination/empty-state as kit
  defaults (no unbounded `read!`). Metric cards are DB aggregates
  (`Reads.invoice_metrics/2`). The write side (AC-G1-1/2): "New invoice" opens a
  `modal/1` hosting an `AshPhoenix.Form`-backed `simple_form/1` create (`customer_id`
  is required — the inline-error path is real); each row carries a `delete_confirm/1`.
  Write affordances are offered to an admin on the tenant plane only (`:can_admin`);
  enforcement stays in the kernel — Invoice writes are ADMIN-gated and run with the
  acting person's own scope (`Samen.Web.TenantActor.write_scope/3`).

  The customer select's option labels are the PLANE-RESOLVED billing names (tenant
  clear); the modal is never offered on the operator plane, and the write path itself
  is closed by the kernel regardless.
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Billing.Live, only: [assign_mount: 2, billing_sidebar: 1, invoice_amount: 2, writable?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Billing.Reads
  alias Samen.Web.LoadOnce

  use Samen.Web.ListLive,
    resource: Invoice,
    reads: &Samen.Web.Billing.Reads.invoices_page/3,
    sortable: [:status, :due_date, :amount_due_cents],
    filter_fields: [:currency],
    default_sort: {:due_date, :asc}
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
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, metrics: nil, metric_errors: [], customer_options: [], more_customers: false, customers_failed: false)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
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

  # The person's role or id changed while the page was open: a form built at load holds the scope it was built with, so it
  # is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: scope}} = socket),
    do: assign(socket, new_form: new_invoice_form(mount, org_id, scope))

  defp load_refused(socket, org_id) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, metrics: nil, metric_errors: [], customer_options: [], more_customers: false, customers_failed: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    {metrics, metric_errors} = Reads.invoice_metrics_status(mount, scope)
    {customer_options, more_customers, customers_failed} = customer_options(mount, scope)

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      metrics: metrics,
      metric_errors: metric_errors,
      customer_options: customer_options,
      more_customers: more_customers,
      customers_failed: customers_failed
    )
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign(new_form: new_invoice_form(mount, org_id, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  # The kit error state's "Try again" (a failed metric / customer read): re-run the whole load.
  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  def handle_event("new_invoice", _params, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_invoice_form(mount, org_id, scope))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # `org_id` is the server-side fact, never client input. The form shows and checks the input; the invoice is entered through
  # `Samen.Billing.ManualEntry`, which asks for the admin role and writes the audit event with it.
  def handle_event("save_new", %{"form" => params}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.create_invoice(mount, TenantActor.write_scope(mount, org_id, acting), params) do
      {:ok, _invoice} ->
        {:noreply, socket |> assign(show_new: false) |> load(org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that invoice")))}

      {:error, refused} ->
        form = socket.assigns.new_form |> AshPhoenix.Form.validate(with_org(params, socket)) |> AshPhoenix.Form.add_error(refused)
        {:noreply, assign(socket, new_form: form)}
    end
  end

  # FAIL-HONEST delete: an invoice with linked records is refused by the DB (FK)
  # and the refusal is SURFACED on the page.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.delete_invoice(mount, TenantActor.write_scope(mount, org_id, acting), id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply,
         assign(socket, delete_error: gettext("Could not delete this invoice — it still has linked records."))}
    end
  end

  defp new_invoice_form(mount, org_id, acting) do
    Mount.resource(mount, Invoice)
    |> AshPhoenix.Form.for_create(:create, scope: TenantActor.write_scope(mount, org_id, acting))
    |> to_form()
  end

  # Option labels are ALREADY-RESOLVED billing names (tenant plane: clear). A
  # %Masked{} customer (operator plane — where this select is never offered) falls
  # back to the opaque id-derived label rather than stringifying the mask.
  # `{options, more?, failed?}`: a failed customer read is NOT an empty select, and a cut list is not all of them (the form says so).
  defp customer_options(mount, scope) do
    case Reads.customer_choices_result(mount, scope) do
      {:ok, {customers, more?}} -> {Enum.map(customers, fn c -> {customer_label(c), c.id} end), more?, false}
      {:error, _} -> {[], false, true}
    end
  end

  defp customer_label(%{billing_name: name}) when is_binary(name), do: name
  defp customer_label(%{id: id}), do: gettext("Customer %{id}", id: String.slice(id, 0, 8))

  defp with_org(params, socket), do: Map.put(params, "org_id", socket.assigns.org_id)

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="billing-invoices">
      <.app_shell>
        <:sidebar>
          <.billing_sidebar mount={@samen_mount} org_id={@org_id} active={:billing_invoices} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Invoices")} crumbs={crumbs(@samen_mount, @org_id, gettext("Invoices"))}>
          <:actions>
            <.button :if={@can_admin and not @no_org} variant="primary" phx-click="new_invoice" id="new-invoice">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New invoice")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Invoices")} nothing={gettext("there are no invoices to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Billing invoices org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="metrics">
            <.metric label={gettext("Total outstanding")} value={dollars((@metrics && @metrics.outstanding_cents) || 0)} sub={gettext("open invoices")} error={:outstanding_cents in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M9 14l2 2 4-4" /><rect x="3" y="3" width="18" height="18" rx="2" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Invoices")} value={(@metrics && @metrics.count) || 0} error={:count in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M9 12h6M9 16h6M5 3h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2z" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Paid")} value={(@metrics && @metrics.paid) || 0} error={:paid in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <circle cx="12" cy="12" r="9" /><path d="M9 12l2 2 4-4" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Overdue")} value={(@metrics && @metrics.overdue) || 0} error={:overdue in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 8v4M12 16h.01" /><circle cx="12" cy="12" r="9" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <div id="invoices">
              <div class="gtitle">
                <h3>{gettext("Invoices")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· customer name via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="invoices-list"
                page={@page}
                state={@list_state}
                row_class="invoice-row"
                filter_placeholder={gettext("Filter invoices…")}
                empty_text={gettext("No invoices yet.")}
                empty_icon="☰"
                empty_body={gettext("Invoices you raise appear here with their status and totals.")}
              >
                <:empty_actions :if={@can_admin}>
                  <.button variant="primary" phx-click="new_invoice" id="empty-new-invoice">{gettext("New invoice")}</.button>
                </:empty_actions>
                <:head>
                  <th scope="col" style="width:11%">{gettext("Number")}</th>
                  <th scope="col" style="width:20%">{gettext("Customer")}</th>
                  <.sort_header field={:amount_due_cents} label={gettext("Amount")} sort={@list_state.sort} width="12%" />
                  <th scope="col" style="width:10%">{gettext("Tax")}</th>
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="11%" />
                  <.sort_header field={:due_date} label={gettext("Due date")} sort={@list_state.sort} width="11%" />
                  <th scope="col" style="width:10%">{gettext("Paid")}</th>
                  <th :if={writable?(@samen_mount)} scope="col" style="width:15%">{gettext("Links")}</th>
                  <th :if={@can_admin} scope="col" style="width:10%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={inv}>
                  <td class="inv-number" style="font-size:12px;color:var(--muted);font-family:monospace">
                    {gettext("INV-%{id}", id: String.slice(inv.id, 0, 8))}
                  </td>
                  <td class="inv-customer" style="font-weight:500;color:#3a3b45">
                    {render_billing_name(inv.__customer__)}
                  </td>
                  <td class="inv-amount" style="font-weight:500;color:#3a3b45">
                    {invoice_amount(inv, inv.amount_due_cents)}
                  </td>
                  <td class="inv-tax" style="color:var(--muted);font-size:12px">
                    {tax_display(inv)}
                  </td>
                  <td class="inv-status">
                    <.pill variant={invoice_status_variant(inv)}>{invoice_status_label(inv)}</.pill>
                  </td>
                  <td class="inv-due" style="color:var(--muted);font-size:12px">
                    {format_date(inv.due_date)}
                  </td>
                  <td class="inv-paid" style="color:var(--muted);font-size:12px">
                    {if inv.status == :paid, do: invoice_amount(inv, inv.amount_paid_cents), else: "—"}
                  </td>
                  <td :if={writable?(@samen_mount)} class="inv-links" style="font-size:12px">
                    <a
                      :if={inv.hosted_invoice_url}
                      class="inv-hosted-invoice-link"
                      href={inv.hosted_invoice_url}
                      target="_blank"
                      rel="noopener noreferrer"
                    >
                      {gettext("View invoice")}
                    </a>
                    <span :if={!inv.hosted_invoice_url} style="color:var(--muted)">—</span>
                    <span :if={inv.hosted_receipt_url}> · </span>
                    <a
                      :if={inv.hosted_receipt_url}
                      class="inv-hosted-receipt-link"
                      href={inv.hosted_receipt_url}
                      target="_blank"
                      rel="noopener noreferrer"
                    >
                      {gettext("Receipt")}
                    </a>
                  </td>
                  <td :if={@can_admin} class="inv-actions">
                    <.delete_confirm phx-click="delete" phx-value-id={inv.id} />
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_admin} id="new-invoice-modal" title={gettext("New invoice")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-invoice-form" phx-change="validate_new" phx-submit="save_new">
              <.error_state :if={@customers_failed} body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
              <.form_field field={f[:customer_id]} label={gettext("Customer")} type="select" prompt={gettext("Choose a customer")} options={@customer_options} />
              <p :if={@more_customers} class="list-cut" style="font-size:12px;color:var(--muted)">{gettext("The %{count} newest customers are listed; there are more.", count: length(@customer_options))}</p>
              <.form_field field={f[:amount_due_cents]} label={gettext("Amount due (cents)")} type="number" />
              <.form_field field={f[:status]} label={gettext("Status")} type="select" options={[{gettext("draft"), "draft"}, {gettext("open"), "open"}]} />
              <.form_field field={f[:currency]} label={gettext("Currency")} />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save invoice")}</.button>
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

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Billing"), leaf]

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  defp render_billing_name(nil), do: "—"
  defp render_billing_name(%{billing_name: %Samen.Masked{} = m}), do: m
  defp render_billing_name(%{billing_name: name}) when is_binary(name), do: name
  defp render_billing_name(_), do: "—"

  @doc false
  def overdue?(%{status: :open, due_date: %DateTime{} = due}),
    do: DateTime.compare(due, DateTime.utc_now()) == :lt

  def overdue?(_), do: false

  defp invoice_status_label(inv), do: if(overdue?(inv), do: gettext("overdue"), else: Samen.UI.Names.name(inv.status))

  defp invoice_status_variant(inv) do
    cond do
      inv.status == :paid -> "ok"
      overdue?(inv) -> "bad"
      inv.status == :open -> "info"
      true -> "mut"
    end
  end

  defp dollars(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  defp dollars(_), do: Samen.Format.cents(0)

  # Fail-honest tax display (ADR-014 shape applied to tax; docs/guides/*-tax.md):
  # `nil` means the provider genuinely computed no tax (not configured / not
  # applicable) — rendered as an honest "—", NEVER as "$0.00" (a `0` figure here
  # would falsely claim "tax was computed and is zero"). An explicit `0` (e.g. a
  # fully tax-exempt line the provider DID compute) renders as the real $0.00.
  defp tax_display(%{tax_amount_cents: cents} = invoice) when is_integer(cents), do: invoice_amount(invoice, cents)
  defp tax_display(_none), do: "—"

  defp format_date(nil), do: "—"
  defp format_date(%DateTime{} = dt), do: Samen.Format.date(dt, zone: "Etc/UTC")
  defp format_date(_), do: "—"
end
