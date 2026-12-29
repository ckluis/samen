defmodule Samen.Web.Billing.OverviewLive do
  @moduledoc """
  Framework Billing / Customers + Subscriptions dashboard — the inherited Billing domain
  rendered as real UI, host-agnostic (ADR-009).

  The customer's `billing_name` / `billing_email` are PII:

    * TENANT plane — CLEAR (the org reads its own customers).
    * OPERATOR plane — `%Masked{}` → •••• via `Phoenix.HTML.Safe`.

  Metric cards (MRR, active subs, outstanding, collected) are non-PII DB aggregates.
  NEVER calls the vault; renders whatever the resolver returned.

  ## A3 retrofit — ListLive + the customer-create PII write surface

  The subscription list rides the A2 kit contract: `use Samen.Web.ListLive` + the
  BOUNDED `Reads.subscriptions_page/3` (customer + plan joined AFTER paging). The
  write side (AC-G1-1/2 + MC-1/MC-2): "New customer" opens a `modal/1` hosting an
  `AshPhoenix.Form`-backed `simple_form/1` create — `billing_name` / `billing_email`
  are VAULT-ROUTED scalars, so this is a NEW PII WRITE SURFACE:

    * the tenant's plaintext submits through the vault write path — the same
      `Samen.Vault.Change` chokepoint as seeds (MC-2); never a raw column write;
    * on the operator plane the affordance is absent (posture) AND the write itself
      is REJECTED by `Samen.Pii.WriteGuard` at the Ash write path (MC-1 / RP-G1-7) —
      this LiveView adds no policy of its own and never sees a token or unwraps a
      `%Masked{}`. The kit `form_field/1` masked branch guarantees a `%Masked{}` is
      never echoed into an editable input.

  Each subscription row carries a `delete_confirm/1` (the blueprint's sanctioned
  destroy; admin-gated, so the delete goes through `Reads.write_scope/2` — same-org,
  PLANE-PRESERVING role elevation). Customer creates are member-gated and use the
  plain mount scope.
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Billing.Live, only: [assign_mount: 2, billing_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Billing.Reads

  use Samen.Web.ListLive,
    resource: Subscription,
    reads: &Samen.Web.Billing.Reads.subscriptions_page/3,
    sortable: [:status, :current_period_end],
    filter_fields: [],
    default_sort: {:status, :asc}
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
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket),
    do: assign(socket, new_form: new_customer_form(mount, scope))

  defp load_refused(socket, org_id) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, metrics: nil, metric_errors: [])
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    {metrics, metric_errors} = Reads.metrics_status(mount, scope)

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, metrics: metrics, metric_errors: metric_errors)
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign(new_form: new_customer_form(mount, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  @impl true
  TenantActor.refuse_events()

  # The kit error state's "Try again" (a failed metric read): re-run the whole load.
  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  def handle_event("new_customer", _params, socket) do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_customer_form(mount, scope))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # The customer create submit. `org_id` is the server-side fact, never client input.
  # On the tenant plane the vaulted billing_name/billing_email route through the vault
  # (MC-2); on the operator plane `Samen.Pii.WriteGuard` REJECTS the plaintext at the
  # write path (MC-1) and the error renders inline — no LiveView policy.
  def handle_event("save_new", %{"form" => params}, socket) do
    if TenantActor.member?(socket),
      do: save_customer(params, socket),
      else: {:noreply, put_flash(socket, :error, Guard.write_copy(:forbidden, gettext("save that customer")))}
  end

  # FAIL-HONEST delete: a subscription with linked invoices is refused by the DB (FK)
  # and the refusal is SURFACED on the page. Admin-gated by the kernel: it runs with the acting person's own scope.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.delete_subscription(mount, TenantActor.write_scope(mount, org_id, acting), id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply,
         assign(socket,
           delete_error: gettext("Could not delete this subscription — it still has linked records (invoices).")
         )}
    end
  end

  defp save_customer(params, socket) do
    case Guard.submit_form(:billing_save_customer, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, _customer} ->
        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that customer")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  defp new_customer_form(mount, scope) do
    Mount.resource(mount, Customer)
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
    <div id="billing">
      <.app_shell>
        <:sidebar>
          <.billing_sidebar mount={@samen_mount} org_id={@org_id} active={:billing_overview} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Billing")} crumbs={crumbs(@samen_mount, @org_id, gettext("Overview"))}>
          <:actions>
            <.button :if={@can_write and not @no_org} variant="primary" phx-click="new_customer" id="new-customer">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New customer")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Billing")} nothing={gettext("there are no customers or subscriptions to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Billing org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="metrics">
            <.metric label={gettext("MRR")} value={dollars((@metrics && @metrics.mrr_cents) || 0)} sub={gettext("monthly recurring")} error={:mrr_cents in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 2v20M17 5H9.5a3.5 3.5 0 0 0 0 7h5a3.5 3.5 0 0 1 0 7H6" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Active subscriptions")} value={(@metrics && @metrics.active_subs) || 0} error={:active_subs in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <rect x="3" y="4" width="18" height="16" rx="2" /><path d="M3 9h18" /><path d="M8 15h4M8 12h8" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Outstanding")} value={dollars((@metrics && @metrics.outstanding_cents) || 0)} sub={gettext("open invoices")} error={:outstanding_cents in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M9 14l2 2 4-4" /><rect x="3" y="3" width="18" height="18" rx="2" />
                </svg>
              </:icon>
            </.metric>
            <.metric label={gettext("Collected this month")} value={dollars((@metrics && @metrics.collected_cents) || 0)} error={:collected_cents in @metric_errors}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <circle cx="12" cy="12" r="9" /><path d="M9 12l2 2 4-4" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <div id="subscriptions">
              <div class="gtitle">
                <h3>{gettext("Customers & Subscriptions")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· billing_name / billing_email via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="subscriptions-list"
                page={@page}
                state={@list_state}
                row_class="subscription-row"
                filter_placeholder={gettext("Filter subscriptions…")}
                empty_text={gettext("No subscriptions yet.")}
                empty_icon="↻"
                empty_body={gettext("Subscriptions appear here once a customer is on a plan.")}
              >
                <:empty_actions :if={@can_write}>
                  <.button variant="primary" phx-click="new_customer" id="empty-new-customer">{gettext("New customer")}</.button>
                </:empty_actions>
                <:head>
                  <th scope="col" style="width:26%">{gettext("Customer")}</th>
                  <th scope="col" style="width:16%">{gettext("Plan")}</th>
                  <th scope="col" style="width:14%">{gettext("MRR")}</th>
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="14%" />
                  <.sort_header field={:current_period_end} label={gettext("Period end")} sort={@list_state.sort} width="16%" />
                  <th :if={@can_admin} scope="col" style="width:10%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={sub}>
                  <td class="sub-customer">
                    <div style="display:flex;align-items:center;gap:8px">
                      <div class="av" style="width:28px;height:28px;border-radius:6px;background:#EDE9FE;color:#5B21B6;font-size:10px;font-weight:700;display:flex;align-items:center;justify-content:center;flex-shrink:0">
                        {customer_initials(sub.__customer__)}
                      </div>
                      <div>
                        <div class="sub-name" style="font-weight:500;color:#3a3b45">
                          {render_billing_name(sub.__customer__)}
                        </div>
                        <div class="sub-email" style="font-size:11px;color:var(--muted)">
                          {render_billing_email(sub.__customer__)}
                        </div>
                      </div>
                    </div>
                  </td>
                  <td class="sub-plan">
                    <.pill variant={plan_variant(plan_name(sub.__plan__))}>{plan_label(sub.__plan__)}</.pill>
                  </td>
                  <td class="sub-mrr" style="font-weight:500;color:#3a3b45">
                    {plan_mrr(sub)}
                  </td>
                  <td class="sub-status">
                    <.pill variant={sub_status_variant(sub.status)}>{Samen.UI.Names.name(sub.status)}</.pill>
                  </td>
                  <td class="sub-period" style="color:var(--muted);font-size:12px">
                    {format_date(sub.current_period_end)}
                  </td>
                  <td :if={@can_admin} class="sub-actions">
                    <.delete_confirm phx-click="delete" phx-value-id={sub.id} />
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_write} id="new-customer-modal" title={gettext("New customer")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-customer-form" phx-change="validate_new" phx-submit="save_new">
              <.form_field field={f[:billing_name]} label={gettext("Billing name (🔒 PII)")} />
              <.form_field field={f[:billing_email]} label={gettext("Billing email (🔒 PII)")} type="email" />
              <.form_field
                field={f[:status]}
                label={gettext("Status")}
                type="select"
                options={[{gettext("active"), "active"}, {gettext("inactive"), "inactive"}]}
              />
              <.form_field field={f[:currency]} label={gettext("Currency")} />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save customer")}</.button>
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

  defp render_billing_email(nil), do: ""
  defp render_billing_email(%{billing_email: %Samen.Masked{} = m}), do: m
  defp render_billing_email(%{billing_email: email}) when is_binary(email), do: email
  defp render_billing_email(_), do: ""

  defp customer_initials(nil), do: "?"
  defp customer_initials(%{billing_name: %Samen.Masked{}}), do: "··"

  defp customer_initials(%{billing_name: name}) when is_binary(name) do
    name
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join("", &String.slice(&1, 0, 1))
    |> String.upcase()
  end

  defp customer_initials(_), do: "?"

  defp plan_name(nil), do: "unknown"
  defp plan_name(%{name: name}), do: name || "unknown"
  defp plan_name(_), do: "unknown"

  defp plan_label(nil), do: "—"
  defp plan_label(%{label: label}) when is_binary(label), do: label
  defp plan_label(%{name: name}) when is_binary(name), do: String.capitalize(name)
  defp plan_label(_), do: "—"

  # The subscription's plan price per month, from the plan's real active price (joined by
  # `Reads.subscriptions_page/3`); "—" when the plan has no recurring price to show.
  defp plan_mrr(%{__mrr_cents__: cents}) when is_integer(cents), do: gettext("%{amount}/mo", amount: dollars(cents))
  defp plan_mrr(_), do: "—"

  defp plan_variant("starter"), do: "mut"
  defp plan_variant("growth"), do: "info"
  defp plan_variant("scale"), do: "ok"
  defp plan_variant(_), do: "mut"

  defp sub_status_variant(:active), do: "ok"
  defp sub_status_variant(:trialing), do: "info"
  defp sub_status_variant(:past_due), do: "warn"
  defp sub_status_variant(:inactive), do: "mut"
  defp sub_status_variant(:cancelled), do: "bad"
  defp sub_status_variant(:unpaid), do: "bad"
  defp sub_status_variant(_), do: "mut"

  defp dollars(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  defp dollars(_), do: Samen.Format.cents(0)

  defp format_date(nil), do: "—"
  defp format_date(%DateTime{} = dt), do: Samen.Format.date(dt, zone: "Etc/UTC")
  defp format_date(_), do: "—"
end
