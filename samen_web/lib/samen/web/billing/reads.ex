defmodule Samen.Web.Billing.Reads do
  @moduledoc """
  The framework Billing read layer for the inherited Billing pages
  (overview, invoices, plans).

  Promoted from the driftwood-local `Driftwood.BillingReads` (ADR-009 §3.3): resource +
  repo come from `Samen.Web.Mount`, so the SAME code reads Driftwood's Billing inside
  Driftwood and PawChart's Billing inside PawChart. PII fields on the Billing `Customer`
  (billing_name / billing_email) are resolved through `Samen.Api.PiiResolution.resolve/4`:

    * `plane: :tenant`  → CLEAR (the org reads its own customers);
    * `plane: :operator` → `%Masked{}` (→ ••••) by construction.

  ## A3 read-bounding (WS-A design §1.1 "read! elimination")

  Every list page reads through a `*_page/3` built on `Samen.Web.Reads.page!/3`
  (BOUNDED BY CONSTRUCTION — `limit(page_size + 1)`, hostile page sizes clamped);
  every remaining list carries an explicit `limit(#{200})`. What a row points at (the
  customer of an invoice, the plan and the prices of a subscription) is read by the ids on
  the page. Metrics are DB aggregates (`Ash.count`/`Ash.sum`, `Samen.Web.Reads.Grouped`):
  no row set is transferred, bounded by construction.

  ## A3 write side (sanctioned domain actions only)

  The billing blueprint defines `defaults([:read, :destroy, create: :*, update: :*])`
  on Plan, Price and Customer; this module only exposes those. Invoices, subscriptions and
  entitlements are the billing engines' rows: what an admin enters by hand goes through
  `Samen.Billing.ManualEntry`, which writes an audit event with it. Plan / Price
  writes are ADMIN-gated by the kernel (`RoleAtLeast :admin`), so the
  tenant-plane write path uses `write_scope/2` — a same-org role elevation that
  PRESERVES the plane marker (see the function doc; the elevation can never bypass
  `Samen.Pii.WriteGuard`). Customer writes are member-gated and use the plain scope.

  ## MASKING INVARIANT

  Never calls `Samen.Vault.reveal/3`, never unwraps a `%Masked{}`, never has a
  "show plaintext" branch. Plaintext only reaches the LiveView if the resolver resolved
  it through the shared chokepoint.
  """

  require Ash.Query

  alias Samen.Billing.ManualEntry
  alias Samen.Web.Mount
  alias Samen.Web.Reads
  alias Samen.Web.Reads.{Grouped, Guard}

  # Bounded lookup reads (form selects, join maps). Single-org fan-outs, not hot lists.
  @detail_limit 200

  # The bounded feature-key allowlist — the single source of truth for the plan +
  # entitlement editor's FAIL-CLOSED feature validation. Mirrors, by construction, the
  # Entitlement `feature` one_of AND the intended Plan `features` map keys (blueprint
  # §Entitlement / §Plan). The Entitlement resource's one_of is the KERNEL suspenders
  # (Ash refuses an out-of-set atom); the Plan `features` attribute is a plain `:map`,
  # so Ash does NOT guard its keys — this allowlist is the load-bearing web seam that
  # keeps arbitrary keys out of a plan's entitlement map (proven refutable by
  # scripts/sabotages/26-f7-plan-editor-admin-gate-bypass.patch).
  @feature_keys ~w(basic advanced_reporting api_access custom_domains sso audit_log
                   priority_support unlimited_seats custom_metric)a

  @doc """
  Read billing customers for `scope` with billing_name/billing_email plane-resolved.
  BOUNDED to the #{@detail_limit} oldest rows (A3 read-bounding). A screen that names the
  customer of a row asks `customers_by_id/3` with the ids it shows.
  """
  def customers(mount, scope), do: customers_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `customers/2` (WP6): `{:ok, rows}` or `{:error, :unavailable | :forbidden}`; an outage is not an empty list."
  def customers_result(mount, scope), do: Guard.run(:billing_customers, scope, fn -> fetch_customers(mount, scope, :asc) end)

  @doc """
  The customers a form offers: the #{@detail_limit} newest, and whether there are more
  (`{:ok, {customers, more?}}`), so that the form can say that its list is not all of them.
  """
  def customer_choices_result(mount, scope) do
    Guard.run(:billing_customers, scope, fn ->
      {mount |> fetch_customers(scope, :desc), count_resource(Mount.resource(mount, Customer), scope) > @detail_limit}
    end)
  end

  defp fetch_customers(mount, scope, order) do
    mount
    |> customer_query()
    |> Ash.Query.sort(inserted_at: order, id: order)
    |> Ash.Query.limit(@detail_limit)
    |> Ash.read!(scope: scope)
    |> resolve_pii(mount, Customer, scope)
  end

  @doc "The customers with these ids, by id, PII-resolved on the plane of the reader. Raises; for use inside a guarded read."
  def customers_by_id(mount, scope, ids) do
    mount
    |> customer_query()
    |> Reads.by_ids!(ids, scope: scope)
    |> Map.values()
    |> resolve_pii(mount, Customer, scope)
    |> Map.new(&{&1.id, &1})
  end

  defp customer_query(mount),
    do: Mount.resource(mount, Customer) |> Ash.Query.ensure_selected([:billing_name, :billing_email, :status, :currency, :custom])

  @doc """
  Read active subscriptions for `scope`, joined to their (PII-resolved) customer + plan.
  BOUNDED to #{@detail_limit} rows; the Overview page itself reads through the
  paginated `subscriptions_page/3`.
  """
  def subscriptions(mount, scope), do: subscriptions_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `subscriptions/2` (WP6); same contract as `customers_result/2`."
  def subscriptions_result(mount, scope), do: Guard.run(:billing_subscriptions, scope, fn -> fetch_subscriptions(mount, scope) end)

  defp fetch_subscriptions(mount, scope) do
    subs =
      mount
      |> subscription_query()
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.limit(@detail_limit)
      |> Ash.read!(scope: scope)

    join_subscriptions(subs, mount, scope)
  end

  @doc """
  The subscriptions a form offers: the #{@detail_limit} newest with their customer and plan, and whether there are more
  (`{:ok, {subscriptions, more?}}`).
  """
  def subscription_choices_result(mount, scope) do
    Guard.run(:billing_subscriptions, scope, fn ->
      newest =
        mount
        |> subscription_query()
        |> Ash.Query.sort(inserted_at: :desc, id: :desc)
        |> Ash.Query.limit(@detail_limit)
        |> Ash.read!(scope: scope)

      {join_subscriptions(newest, mount, scope), count_resource(Mount.resource(mount, Subscription), scope) > @detail_limit}
    end)
  end

  defp subscription_query(mount) do
    Mount.resource(mount, Subscription)
    |> Ash.Query.ensure_selected([:status, :customer_id, :plan_id, :current_period_start, :current_period_end])
  end

  @doc """
  Read ONE keyset page of subscriptions for `scope` — the `ListLive` reads contract
  (`(mount, scope, %ListState{}) -> %Page{}`, ADR-016 §3), built on
  `Samen.Web.Reads.page!/3` so the read is BOUNDED BY CONSTRUCTION. Each item is
  joined to its customer (PII plane-resolved: tenant clear / operator ••••) + plan
  AFTER paging. Sort fields are bounded, non-vaulted attributes. On any read error
  the page is EMPTY — never unbounded, never a plaintext downgrade.
  """
  def subscriptions_page(mount, scope, state) do
    Guard.page(:billing_subscriptions_page, scope, state, fn -> fetch_subscriptions_page(mount, scope, state) end)
  end

  defp fetch_subscriptions_page(mount, scope, state) do
    page =
      mount
      |> subscription_query()
      |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [], count: true)

    %{page | items: join_subscriptions(page.items, mount, scope)}
  end

  @doc """
  Read billing invoices for `scope`, each joined to its PII-resolved customer.
  BOUNDED to #{@detail_limit} rows; the Invoices page itself reads through the
  paginated `invoices_page/3`.
  """
  def invoices(mount, scope), do: invoices_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `invoices/2` (WP6); same contract as `customers_result/2`."
  def invoices_result(mount, scope), do: Guard.run(:billing_invoices, scope, fn -> fetch_invoices(mount, scope) end)

  defp fetch_invoices(mount, scope) do
    invs =
      Mount.resource(mount, Invoice)
      |> Ash.Query.ensure_selected([
        :status,
        :amount_due_cents,
        :amount_paid_cents,
        :currency,
        :due_date,
        :paid_at,
        :customer_id,
        :subscription_id
      ])
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.limit(@detail_limit)
      |> Ash.read!(scope: scope)

    join_invoices(invs, mount, scope)
  end

  @doc """
  Read ONE keyset page of invoices for `scope` — the `ListLive` reads contract, built
  on `Samen.Web.Reads.page!/3` (BOUNDED BY CONSTRUCTION). The invoice carries no PII;
  the joined customer's billing_name is plane-resolved AFTER paging (tenant clear /
  operator ••••). On any read error the page is EMPTY.

  Selects the T22/B4+B6 tax + hosted-link fields alongside the existing amount/status
  columns — `tax_amount_cents`/`tax_lines` mirror verbatim (nil/[] when the provider
  computed no tax, never a fabricated `0`); `hosted_invoice_url`/`hosted_receipt_url`
  are the provider's hosted pages (rendered TENANT-SIDE ONLY, ADR-038 §3.5 — see
  `Samen.Web.Billing.InvoicesLive`'s render).
  """
  def invoices_page(mount, scope, state) do
    Guard.page(:billing_invoices_page, scope, state, fn -> fetch_invoices_page(mount, scope, state) end)
  end

  defp fetch_invoices_page(mount, scope, state) do
    page =
      Mount.resource(mount, Invoice)
      |> Ash.Query.ensure_selected([
        :status,
        :amount_due_cents,
        :amount_paid_cents,
        :currency,
        :due_date,
        :paid_at,
        :customer_id,
        :subscription_id,
        :tax_amount_cents,
        :hosted_invoice_url,
        :hosted_receipt_url
      ])
      |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [:currency], count: true)

    %{page | items: join_invoices(page.items, mount, scope)}
  end

  @doc """
  Read Tier-0 billing plans for `scope`. Non-PII config rows. BOUNDED to
  #{@detail_limit} rows; the Plans page itself reads through `plans_page/3`.
  """
  def plans(mount, scope), do: plans_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `plans/2` (WP6); same contract as `customers_result/2`."
  def plans_result(mount, scope), do: Guard.run(:billing_plans, scope, fn -> fetch_plans(mount, scope) end)

  defp fetch_plans(mount, scope) do
    Mount.resource(mount, Plan)
    |> Ash.Query.ensure_selected([:name, :label, :description, :interval, :enabled, :features])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.limit(@detail_limit)
    |> Ash.read!(scope: scope)
  end

  @doc """
  Read ONE keyset page of billing plans for `scope` — the `ListLive` reads contract,
  built on `Samen.Web.Reads.page!/3` (BOUNDED BY CONSTRUCTION). Plans are non-PII
  Tier-0 config rows; sort/filter fields are bounded plain attributes. On any read
  error the page is EMPTY.

  ADR-040 §5.8 (T37h) — `state.show_archived` (the `Samen.Web.ListLive` archived-
  filter toggle) switches the base query to the `:archived` read (Plan IS
  `archivable: true`, T37a). `Samen.Archival.OnlyArchived` backs that read — it is a
  TRASH view (archived rows ONLY), not a union with the live set — so the toggle is
  "View: live | archived", a filter switch, matching the substrate's own trash/
  restore convention (§5.2). `false` (the default) is the plain default read —
  byte-identical to pre-T37h behavior.
  """
  def plans_page(mount, scope, state) do
    Guard.page(:billing_plans_page, scope, state, fn -> fetch_plans_page(mount, scope, state) end)
  end

  defp fetch_plans_page(mount, scope, state) do
    base = Mount.resource(mount, Plan)
    base = if state.show_archived, do: Ash.Query.for_read(base, :archived), else: base

    page =
      base
      |> Ash.Query.ensure_selected([:name, :label, :description, :interval, :enabled, :features, :archived_at])
      |> Samen.Web.Reads.page!(state, scope: scope, filter_fields: [:name, :label], count: true)

    # A read of its own: a plan whose prices cannot be read is still on the page.
    prices = prices_by_plan_result(mount, scope, Enum.map(page.items, & &1.id))

    items =
      Enum.map(page.items, fn plan ->
        Ash.Resource.put_metadata(plan, :prices, if(Guard.unavailable?(prices), do: :unavailable, else: prices |> Guard.value(%{}) |> Map.get(plan.id, [])))
      end)

    %{page | items: items}
  end

  @doc "The prices of a plan of `plans_page/3`, cheapest first, or `:unavailable` when they could not be read."
  def plan_prices(plan), do: Ash.Resource.get_metadata(plan, :prices) || []

  @doc "Read plans with their prices joined: `[%{plan: plan, prices: [price]}]`. BOUNDED."
  def plans_with_prices(mount, scope), do: plans_with_prices_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `plans_with_prices/2` (WP6); same contract as `customers_result/2`."
  def plans_with_prices_result(mount, scope) do
    Guard.run(:billing_plans_with_prices, scope, fn ->
      plans = fetch_plans(mount, scope)
      prices = fetch_prices_by_plan(mount, scope, Enum.map(plans, & &1.id))

      Enum.map(plans, fn plan ->
        %{plan: plan, prices: Map.get(prices, plan.id, [])}
      end)
    end)
  end

  @doc """
  plan_id → [price] map, cheapest first (non-PII config rows), for joining prices to a plan page: every price of the
  plans in `plan_ids`.

  Selects `:provider_price_ref` alongside the display fields — T26/B10 needs it as the
  `price_ref` a checkout session names (ADR-038 §3.1 `create_checkout_session`); the
  attribute is the SAME T18-documented opaque vendor cross-reference `provider_customer_ref`
  already is (non-PII, public?: true on the Price blueprint), referenced under its
  CURRENT name per the billing-blueprint collision-group rule (T106 owns the rename).
  """
  def prices_by_plan(mount, scope, plan_ids), do: prices_by_plan_result(mount, scope, plan_ids) |> Guard.value(%{})

  @doc "Tagged sibling of `prices_by_plan/3` (WP6); same contract as `customers_result/2`."
  def prices_by_plan_result(mount, scope, plan_ids),
    do: Guard.run(:billing_prices_by_plan, scope, fn -> fetch_prices_by_plan(mount, scope, plan_ids) end)

  defp fetch_prices_by_plan(_mount, _scope, []), do: %{}

  defp fetch_prices_by_plan(mount, scope, plan_ids) do
    # ADR-036 §4.5(3): unit_amount_cents/currency were dropped by the H1 Money
    # migration; unit_amount is now the money_with_currency composite.
    Mount.resource(mount, Price)
    |> Ash.Query.ensure_selected([:plan_id, :unit_amount, :interval, :active, :provider_price_ref])
    |> Ash.Query.filter(plan_id in ^Enum.uniq(plan_ids))
    |> Reads.all!(scope: scope)
    |> Enum.sort_by(&Samen.Type.Money.cents(&1.unit_amount))
    |> Enum.group_by(& &1.plan_id)
  end

  @doc """
  Non-PII billing metrics (mrr_cents, active_subs, outstanding_cents, collected_cents).
  Computed as DB aggregates (`Ash.count`/`Ash.sum`) — no row set is transferred, so the
  read is bounded by construction (A3 read-bounding: this replaced unbounded
  subscription/invoice `read!`s).
  """
  def metrics(mount, scope) do
    {stats, _failed} = metrics_status(mount, scope)
    stats
  end

  @doc """
  `metrics/2` plus WHICH of its four numbers could not be read (WP6): `{stats, failed}` where
  `failed` is a subset of `[:active_subs, :mrr_cents, :outstanding_cents, :collected_cents]`. A
  failed number is `0` in `stats` (the legacy value) but is named in `failed`, so its tile shows
  an error instead of a confident `$0.00`. Each number is its own guarded read; `only: [key]` reads no other.
  """
  def metrics_status(mount, scope, opts \\ []) do
    parts = [
      active_subs: {:billing_metric_active_subs, &count_active_subscriptions/2},
      mrr_cents: {:billing_metric_mrr, &compute_mrr/2},
      outstanding_cents: {:billing_metric_outstanding, &outstanding_cents/2},
      collected_cents: {:billing_metric_collected, &collected_cents/2}
    ]

    parts
    |> Keyword.take(opts[:only] || Keyword.keys(parts))
    |> Enum.map(fn {key, {read, fun}} -> {key, Guard.run(read, scope, fn -> fun.(mount, scope) end)} end)
    |> split_status()
  end

  @doc """
  Non-PII invoice metrics for the Invoices page cards — count / paid / overdue /
  outstanding_cents, all DB aggregates (bounded by construction).
  """
  def invoice_metrics(mount, scope) do
    {stats, _failed} = invoice_metrics_status(mount, scope)
    stats
  end

  @doc "`invoice_metrics/2` plus the keys that could not be read (WP6); same contract as `metrics_status/2`."
  def invoice_metrics_status(mount, scope) do
    now = DateTime.utc_now()

    parts = [
      count: Guard.run(:billing_invoice_metric_count, scope, fn -> count_resource(Mount.resource(mount, Invoice), scope) end),
      paid:
        Guard.run(:billing_invoice_metric_paid, scope, fn ->
          Mount.resource(mount, Invoice)
          |> Ash.Query.filter(status == :paid)
          |> count_resource(scope)
        end),
      overdue:
        Guard.run(:billing_invoice_metric_overdue, scope, fn ->
          Mount.resource(mount, Invoice)
          |> Ash.Query.filter(status == :open and due_date < ^now)
          |> count_resource(scope)
        end),
      outstanding_cents: Guard.run(:billing_metric_outstanding, scope, fn -> outstanding_cents(mount, scope) end)
    ]

    split_status(parts)
  end

  defp split_status(parts) do
    {Map.new(parts, fn {key, result} -> {key, Guard.value(result, 0)} end),
     for({key, result} <- parts, Guard.unavailable?(result), do: key)}
  end

  # -- A3 write side (sanctioned defaults only) ---------------------------------

  @doc """
  The tenant-ADMIN write scope for the admin-gated Billing writes (Plan / Price carry
  `RoleAtLeast :admin`, `Samen.Billing.ManualEntry` asks for the same; the mount's
  plane scope is a `:member`, per `Samen.Web.Plane.scope/2`).

  ADR-045 §4.4 (S1a) — delegates to `Samen.Web.TenantRole.admin_scope/3`: the disarmed dev
  posture keeps `:admin` byte-for-byte; an ARMED host derives the principal's REAL
  `Identity.Membership` role (fail-closed `:member`, never `:admin`) so an ordinary member no
  longer self-elevates. The elevation still PRESERVES every plane marker (`plane`, `kind`,
  `impersonation`) from `Mount.scope/2` — an operator-plane mount keeps `plane: :operator`, so
  `Samen.Pii.WriteGuard` (MC-1 / Invariant L1) rejects a vaulted-PII write exactly as before, the
  elevation raises RBAC rank only, and `OrgScope` still confines the write to `org_id`.

  On an OPERATOR-plane mount it answers `Samen.Web.TenantActor.read_only_scope/2`, never an admin: an operator does not write a tenant's billing.
  """
  def write_scope(mount, org_id, principal \\ nil) do
    if not match?(%Samen.Web.Mount{plane: %{kind: :operator}}, mount),
      do: Samen.Web.TenantRole.admin_scope(mount, org_id, principal),
      else: Samen.Web.TenantActor.read_only_scope(mount, org_id)
  end

  @doc """
  The `Samen.Web.ListLive` `restore` elevator (ADR-040 §5.8, T37h) — the archived-Plan restore is
  `RoleAtLeast :admin`-gated, stricter than the plain list `scope` reads use. `(scope, socket)`:
  the scope the restore runs with, through `Samen.Web.TenantActor.write_scope/3` like every other admin-gated write of the
  page: armed → the page's own acting scope (the person's REAL, current role: a member's restore is refused by the kernel;
  the list's `scope` argument is not what is passed on); disarmed and operator → the posture's admin elevation.
  """
  def restore_admin_scope(%Samen.Scope{actor: %{org_id: org_id}}, socket) when is_binary(org_id) do
    Samen.Web.TenantActor.write_scope(socket.assigns.samen_mount, org_id, socket.assigns.acting_scope)
  end

  def restore_admin_scope(scope, _socket), do: scope

  @doc "Destroy one billing plan for `scope` (A3 CRUD wiring). `:ok` or `{:error, reason}`."
  def delete_plan(mount, scope, id), do: delete_record(mount, scope, Plan, id)

  @doc "Enter one invoice by hand for `scope` (`Samen.Billing.ManualEntry`, admin only). `{:ok, invoice}` or `{:error, reason}`."
  def create_invoice(mount, scope, params),
    do: Guard.write(:billing_save_invoice, scope, fn -> ManualEntry.create_invoice(Mount.resource(mount, Invoice), params, scope) end)

  @doc "Delete one invoice for `scope` (`Samen.Billing.ManualEntry`, admin only). `:ok` or `{:error, reason}`."
  def delete_invoice(mount, scope, id), do: enter(fn -> ManualEntry.delete_invoice(Mount.resource(mount, Invoice), id, scope) end)

  @doc "Delete one subscription for `scope` (`Samen.Billing.ManualEntry`, admin only). `:ok` or `{:error, reason}`."
  def delete_subscription(mount, scope, id),
    do: enter(fn -> ManualEntry.delete_subscription(Mount.resource(mount, Subscription), id, scope) end)

  defp enter(fun) do
    fun.()
  rescue
    e -> {:error, e}
  end

  @doc """
  Toggle a plan's `enabled` flag (the "plan change" edit — the blueprint's sanctioned
  `update: :*`). Goes through Ash so OrgScope + the admin role gate apply; this module
  adds NO policy of its own. `{:ok, plan}` or `{:error, reason}`.
  """
  def toggle_plan(mount, scope, id) do
    record =
      Mount.resource(mount, Plan)
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(scope: scope)

    case record do
      nil ->
        {:error, :not_found}

      plan ->
        plan
        |> Ash.Changeset.for_update(:update, %{enabled: !plan.enabled}, scope: scope)
        |> Ash.update()
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  The bounded feature-key allowlist (the Entitlement `feature` one_of + the intended
  Plan `features` map keys). The editor UI reads this to render its feature checkboxes;
  the write side validates every feature against it (fail-closed). Single source of truth.
  """
  def feature_keys, do: @feature_keys

  @doc """
  Read the usage tallies for `scope` (T163 / ADR-051 P4), newest period first. Each row
  is a `Usage` tally DERIVED from the insert-only ledger (`Samen.Billing.UsageTally`):
  `metric`, `quantity`, `reported_quantity` and the period. Quantities only, never a
  price (ADR-051 D2: money is mirrored from the provider, never computed here). Non-PII.
  BOUNDED to #{@detail_limit} rows. On any read error the list is EMPTY.
  """
  def usage(mount, scope), do: usage_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `usage/2` (WP6); same contract as `customers_result/2`."
  def usage_result(mount, scope), do: Guard.run(:billing_usage, scope, fn -> fetch_usage(mount, scope) end)

  defp fetch_usage(mount, scope) do
    Mount.resource(mount, Usage)
    |> Ash.Query.ensure_selected([:metric, :quantity, :reported_quantity, :period_start, :period_end, :subscription_id])
    |> Ash.Query.sort(period_start: :desc, metric: :asc)
    |> Ash.Query.limit(@detail_limit)
    |> Ash.read!(scope: scope)
  end

  @doc """
  Read the Tier-0 feature entitlements for `scope` (non-PII config rows). BOUNDED to
  #{@detail_limit} rows. On any read error the list is EMPTY.
  """
  def entitlements(mount, scope), do: entitlements_result(mount, scope) |> Guard.value([])

  @doc "Tagged sibling of `entitlements/2` (WP6); same contract as `customers_result/2`."
  def entitlements_result(mount, scope), do: Guard.run(:billing_entitlements, scope, fn -> fetch_entitlements(mount, scope) end)

  defp fetch_entitlements(mount, scope) do
    Mount.resource(mount, Entitlement)
    |> Ash.Query.ensure_selected([:feature, :granted, :expires_at, :subscription_id, :plan_id])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.limit(@detail_limit)
    |> Ash.read!(scope: scope)
  end

  @doc """
  The entitlements that are granted now, newest first, each with its subscription (`:__subscription__`, with the plan)
  so that a screen can name it: `{:ok, {rows, more?}}`, at most #{@detail_limit} rows.
  """
  def granted_entitlements_result(mount, scope) do
    Guard.run(:billing_entitlements, scope, fn ->
      granted = Mount.resource(mount, Entitlement) |> Ash.Query.filter(granted == true)

      rows =
        granted
        |> Ash.Query.ensure_selected([:feature, :granted, :expires_at, :subscription_id, :plan_id])
        |> Ash.Query.sort(inserted_at: :desc, id: :desc)
        |> Ash.Query.limit(@detail_limit)
        |> Ash.read!(scope: scope)

      subs = mount |> subscription_query() |> Reads.by_ids!(Enum.map(rows, & &1.subscription_id), scope: scope)
      plans = plans_by_id(mount, scope, Enum.map(Map.values(subs), & &1.plan_id))
      named = Map.new(subs, fn {id, sub} -> {id, Map.put(sub, :__plan__, plans[sub.plan_id])} end)

      {Enum.map(rows, &Map.put(&1, :__subscription__, named[&1.subscription_id])), count_resource(granted, scope) > @detail_limit}
    end)
  end

  @doc """
  Create a billing Plan through the sanctioned `create: :*` action. Admin-gated by the
  kernel (`RoleAtLeast :admin`) — pass an admin write scope (`write_scope/2`); this
  module adds NO policy of its own. The `features` entitlement map is FAIL-CLOSED
  validated against `feature_keys/0`: an unknown key is REFUSED and NOTHING is written
  (Ash does not guard plain-`:map` keys, so this is the load-bearing seam). `{:ok, plan}`
  or `{:error, reason}`.
  """
  def create_plan(mount, scope, attrs) do
    with {:ok, attrs} <- validate_feature_attrs(attrs) do
      Mount.resource(mount, Plan)
      |> Ash.Changeset.for_create(:create, attrs, scope: scope)
      |> Ash.create()
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Update a billing Plan (name/label/description/interval/enabled and the `features`
  entitlement map) through the sanctioned `update: :*` action. Admin-gated; the
  `features` map is FAIL-CLOSED validated exactly as in `create_plan/4`. `{:ok, plan}`
  or `{:error, reason}`.
  """
  def update_plan(mount, scope, id, attrs) do
    with {:ok, attrs} <- validate_feature_attrs(attrs) do
      update_record(mount, scope, Plan, id, attrs)
    end
  rescue
    e -> {:error, e}
  end

  @doc "Create a Price for a plan through the sanctioned `create: :*` action (admin-gated)."
  def create_price(mount, scope, attrs) do
    Mount.resource(mount, Price)
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create()
  rescue
    e -> {:error, e}
  end

  @doc "Update a Price through the sanctioned `update: :*` action (admin-gated)."
  def update_price(mount, scope, id, attrs), do: update_record(mount, scope, Price, id, attrs)

  @doc """
  Grant a bounded feature Entitlement on a subscription through
  `Samen.Billing.ManualEntry.set_entitlement/3`. Admin-gated (`write_scope/2`). The `feature` is FAIL-CLOSED
  validated against `feature_keys/0` (belt; the resource's `feature` one_of is the
  kernel suspenders). Idempotent per subscription+feature: an existing row is flipped
  to granted, otherwise a new row is created. `attrs` keys (atom or
  string): `subscription_id` (required), `feature` (required), `plan_id`, `expires_at`.
  `{:ok, entitlement}` or `{:error, reason}`.
  """
  def grant_entitlement(mount, scope, attrs) do
    with {:ok, feature} <- validate_feature(fetch(attrs, :feature)) do
      set_entitlement(mount, scope, attrs, feature, true)
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Revoke a feature Entitlement on a subscription — flips `granted` to false through
  `Samen.Billing.ManualEntry.set_entitlement/3` (admin-gated). Same fail-closed feature validation.
  `{:ok, entitlement}` or `{:error, reason}`.
  """
  def revoke_entitlement(mount, scope, attrs) do
    with {:ok, feature} <- validate_feature(fetch(attrs, :feature)) do
      set_entitlement(mount, scope, attrs, feature, false)
    end
  rescue
    e -> {:error, e}
  end

  # -- private -----------------------------------------------------------------

  # FAIL-CLOSED plan-features validation (the load-bearing web seam — Ash does not
  # guard plain-`:map` keys). Missing `features` → attrs unchanged; an unknown key →
  # refuse with `{:error, {:invalid_feature, key}}` so NOTHING is written.
  defp validate_feature_attrs(attrs) do
    case fetch_features(attrs) do
      :none ->
        {:ok, attrs}

      {:ok, features} when is_map(features) ->
        case Enum.find(Map.keys(features), &(not valid_feature_key?(&1))) do
          nil -> {:ok, attrs}
          bad -> {:error, {:invalid_feature, to_string(bad)}}
        end

      {:ok, _} ->
        {:error, :invalid_features}
    end
  end

  defp fetch_features(attrs) when is_map(attrs) do
    cond do
      Map.has_key?(attrs, :features) -> {:ok, Map.get(attrs, :features)}
      Map.has_key?(attrs, "features") -> {:ok, Map.get(attrs, "features")}
      true -> :none
    end
  end

  defp fetch_features(_), do: :none

  defp valid_feature_key?(key) when is_atom(key), do: key in @feature_keys

  defp valid_feature_key?(key) when is_binary(key),
    do: Enum.any?(@feature_keys, &(Atom.to_string(&1) == key))

  defp valid_feature_key?(_), do: false

  # FAIL-CLOSED single-feature validation. Returns the canonical atom on success. An
  # out-of-set / missing feature is refused BEFORE any write.
  defp validate_feature(nil), do: {:error, :missing_feature}

  defp validate_feature(feature) when is_atom(feature) do
    if feature in @feature_keys, do: {:ok, feature}, else: {:error, {:invalid_feature, feature}}
  end

  defp validate_feature(feature) when is_binary(feature) do
    case Enum.find(@feature_keys, &(Atom.to_string(&1) == feature)) do
      nil -> {:error, {:invalid_feature, feature}}
      atom -> {:ok, atom}
    end
  end

  defp validate_feature(other), do: {:error, {:invalid_feature, other}}

  defp set_entitlement(mount, scope, attrs, feature, granted) do
    attrs =
      %{subscription_id: fetch(attrs, :subscription_id), feature: feature, granted: granted}
      |> maybe_put(:plan_id, fetch(attrs, :plan_id))
      |> maybe_put(:expires_at, fetch(attrs, :expires_at))

    ManualEntry.set_entitlement(Mount.resource(mount, Entitlement), attrs, scope)
  end

  # Read-then-update through the sanctioned `update: :*` action (admin-gated by the
  # kernel; the read is member-visible but the update policy holds).
  defp update_record(mount, scope, name, id, attrs) do
    record =
      Mount.resource(mount, name)
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(scope: scope)

    case record do
      nil ->
        {:error, :not_found}

      record ->
        record
        |> Ash.Changeset.for_update(:update, attrs, scope: scope)
        |> Ash.update()
    end
  rescue
    e -> {:error, e}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp fetch(attrs, key) when is_map(attrs),
    do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp fetch(_, _), do: nil

  defp delete_record(mount, scope, name, id) do
    record =
      Mount.resource(mount, name)
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(scope: scope)

    case record do
      nil -> {:error, :not_found}
      record -> Ash.destroy(record, scope: scope)
    end
  rescue
    e -> {:error, e}
  end

  defp join_subscriptions(subs, mount, scope) do
    plan_ids = subs |> Enum.map(& &1.plan_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    custs_by_id = customers_by_id(mount, scope, Enum.map(subs, & &1.customer_id))
    plans_by_id = plans_by_id(mount, scope, plan_ids)
    prices = fetch_prices_by_plan(mount, scope, plan_ids)

    Enum.map(subs, fn sub ->
      sub
      |> Map.put(:__customer__, Map.get(custs_by_id, sub.customer_id))
      |> Map.put(:__plan__, Map.get(plans_by_id, sub.plan_id))
      |> Map.put(:__mrr_cents__, plan_mrr_cents(Map.get(prices, sub.plan_id, [])))
    end)
  end

  defp plans_by_id(mount, scope, ids) do
    Mount.resource(mount, Plan)
    |> Ash.Query.ensure_selected([:name, :label, :description, :interval, :enabled, :features])
    |> Reads.by_ids!(ids, scope: scope)
  end

  # The plan's REAL monthly recurring amount in cents, from its active price: a monthly price is
  # itself, an annual one is a twelfth (rounded). `nil` when the plan has no active recurring
  # price we can normalise (none, one-time, weekly/daily) — the UI shows "—", never a guess.
  defp plan_mrr_cents(prices) do
    Enum.find_value(prices, fn price ->
      cents = Samen.Type.Money.cents(price.unit_amount)

      case {price.active, price.interval} do
        {true, :monthly} -> cents
        {true, :annual} -> div(cents + 6, 12)
        _ -> nil
      end
    end)
  end

  defp join_invoices(invs, mount, scope) do
    custs_by_id = customers_by_id(mount, scope, Enum.map(invs, & &1.customer_id))

    Enum.map(invs, fn inv ->
      Map.put(inv, :__customer__, Map.get(custs_by_id, inv.customer_id))
    end)
  end

  defp resolve_pii(records, mount, name, scope) do
    Samen.Api.PiiResolution.resolve(
      records,
      Mount.resource(mount, name),
      actor_of(scope),
      repo: mount.repo
    )
  rescue
    e ->
      # Fail-closed (no plaintext downgrade), but not silent: a resolver outage is logged.
      Guard.report(:billing_resolve_pii, scope, e)
      records
  end

  defp actor_of(%Samen.Scope{actor: actor}), do: actor
  defp actor_of(actor) when is_map(actor), do: actor
  defp actor_of(_), do: %{}

  defp count_active_subscriptions(mount, scope) do
    Mount.resource(mount, Subscription)
    |> Ash.Query.filter(status == :active)
    |> count_resource(scope)
  end

  # MRR = Σ over the plans of (active subscriptions on the plan × the sum of its active monthly prices). Two grouped
  # statements, one row per plan in each; no subscription and no price is transferred.
  defp compute_mrr(mount, scope),
    do: mrr_cents(mount, scope, Mount.resource(mount, Subscription) |> Ash.Query.filter(status == :active))

  @doc "The monthly recurring amount of the subscriptions that `subscriptions` finds, in cents. Raises; for use inside a guarded read."
  def mrr_cents(mount, scope, subscriptions) do
    by_plan = Grouped.rows!(subscriptions, [:plan_id], [subs: :count], scope: scope, limit: :all)
    monthly = monthly_cents_by_plan(mount, scope, Enum.map(by_plan, & &1.plan_id))
    Enum.reduce(by_plan, 0, fn row, acc -> acc + row.subs * Map.get(monthly, row.plan_id, 0) end)
  end

  @doc "plan id → the sum of its active monthly prices in cents, for these plans; a plan without one is not in the map. Raises, as `mrr_cents/3`."
  def monthly_cents_by_plan(mount, scope, plan_ids) do
    case plan_ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      plan_ids ->
        mount
        |> monthly_prices()
        |> Ash.Query.filter(plan_id in ^plan_ids)
        |> Grouped.rows!([:plan_id], [cents: {:sum, :unit_amount}], scope: scope, limit: :all)
        |> Map.new(&{&1.plan_id, &1.cents})
    end
  end

  @doc false
  def monthly_prices(mount), do: mount |> Mount.resource(Price) |> Ash.Query.filter(interval == :monthly and active == true)

  defp outstanding_cents(mount, scope) do
    Mount.resource(mount, Invoice)
    |> Ash.Query.filter(status in [:open, :draft])
    |> sum_resource(:amount_due_cents, scope)
  end

  defp collected_cents(mount, scope) do
    now = DateTime.utc_now()
    month_start = %{now | day: 1, hour: 0, minute: 0, second: 0, microsecond: {0, 6}}

    Mount.resource(mount, Invoice)
    |> Ash.Query.filter(status == :paid and paid_at >= ^month_start)
    |> sum_resource(:amount_paid_cents, scope)
  end

  # Raising on purpose: every caller is inside a `Guard.run/3` (a failed aggregate is an error
  # tile, never a confident zero).
  defp count_resource(resource_or_query, scope), do: Ash.count!(resource_or_query, scope: scope)

  defp sum_resource(query, field, scope), do: Ash.sum!(query, field, scope: scope) || 0
end
