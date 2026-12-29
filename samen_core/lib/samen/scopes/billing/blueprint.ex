defmodule Samen.Scopes.Billing.Blueprint do
  @moduledoc false
  # Resource-definition macros for the Billing scope (T3.3; ADR-004 blueprint).
  #
  # Objects: `customer🔒 · subscription · plan · price · invoice · payment · usage · entitlement`
  # (doc §"The inherited 80%" scope table).
  #
  # ## Shape — provider-mirror
  #
  # The Billing scope is modelled as a **provider-mirror shape**: the eight objects map
  # to a hosted billing provider's Customer / Subscription / Plan / Price / Invoice /
  # PaymentIntent / UsageRecord / Entitlement surface. No live provider calls happen in
  # the resources — that is the concern of the `Samen.Billing.Provider` adapter
  # (ADR-038 §3), implemented in a separate, first-party-but-separate adapter package.
  # The mirror shape is the internal, governed representation.
  #
  # ## External-reference naming (ADR-038 §3.5 + T106 addendum)
  #
  # Each provider-mirror resource carries ONE opaque external-reference attribute in the
  # vendor-neutral `provider_<object>_ref` shape (`provider_customer_ref`,
  # `provider_subscription_ref`, `provider_plan_ref`, `provider_price_ref`,
  # `provider_invoice_ref`, `provider_payment_ref`). These are the sole cross-references
  # to whatever billing provider a host wires; the value is opaque and NOT PII (the
  # provider generates it — it never names or identifies a natural person by itself).
  # The former vendor-branded names were renamed under T106 (INV-4 ratchet 24→0):
  # `samen_core/lib` now carries ZERO vendor strings and the
  # `test/billing_vendor_free_test.exs` probe asserts a strict zero (no carve-out).
  # The `provider_subscription_ref` column carries a DB-unique fence (T106 decision (e);
  # the checkout-seeded + lifecycle mirror idempotency guard) in each host migration.
  #
  # ## PII map (🔒)
  #
  # | Resource | Field         | Vault      | Column type                        |
  # |----------|---------------|------------|------------------------------------|
  # | customer | billing_name  | :pii_name  | scalar (column: pii_bcu_billing_name)  |
  # | customer | billing_email | :pii_email | scalar (column: pii_bcu_billing_email) |
  #
  # Scalar `pii_attribute`s carry the `pii_` prefix per the scope-authoring guide §5.
  # All other resources carry only opaque IDs and bounded data — no subject PII.
  #
  # ## Tier-0 config rows
  #
  # `Plan` and `Price` are the Tier-0 config-row resources (malleability ladder §7):
  # one row per plan/price per org. Tenants set up their billing catalog without forking
  # the product. Admin-gated writes.
  #
  # ## Soft-delete adoption (ADR-040 §5.9, T37a)
  #
  # `Plan` and `Price` are the billing scope's `archivable` roster row — `archivable: true`
  # (T36's `use Samen.Resource, archivable: true` convention, backed by ash_archival) gives
  # both `:archive`/`:restore`/`:archived` + a default-read filter that hides archived rows,
  # including through relationship loads and aggregates from `Subscription`/`Entitlement`
  # (§5.5's standing leak-red-test duty; proven in `billing_scope_archival_leak_red_path_test.exs`).
  # `customer`/`subscription`/`invoice`/`payment`/`usage`/`entitlement`/`subscription_event`
  # are excluded per §5.9 (provider mirrors, derived state, or append-only ledgers) and stay
  # hard-delete-only. No cascades declared (§5.4) — archiving `plan` leaves its `price`/
  # `subscription`/`entitlement` rows live. Neither resource carries a vault-routed field, so
  # INV-1 masking-on-archive is not applicable to this scope's adoption.
  #
  # ## Storage-name discipline
  #
  # Every column is `<abbrev>_<name>` (self-qualifying storage, injected by the Samen
  # base macro). PII scalar fields carry the `pii_` prefix FIRST — the canonical shape
  # `pii_<abbrev>_<name>` the `MaterializePii` transformer emits (e.g. `pii_bcu_billing_name`).
  # The public API/catalog only ever sees the logical name.
  #
  # ## Provider seam
  #
  # Adapter packages that want to sync with an external billing provider implement
  # the `Samen.Billing.Provider` behaviour (ADR-038 §3). The resource layer here is
  # the governed internal mirror; the provider is a separate, opt-in adapter package
  # — never a dependency of `samen_core` itself (INV-4).

  @doc """
  The resources of the scope that a definition takes, by role and in the order of its last arguments (`Samen.Suite`).
  """
  @spec links() :: keyword([atom()])
  def links do
    [
      subscription: [:customer, :plan, :subscription_event, :price],
      price: [:plan],
      invoice: [:customer, :subscription],
      payment: [:invoice, :customer],
      usage: [:subscription],
      entitlement: [:subscription, :plan]
    ]
  end

  @doc """
  The definitions that take, last, whether they are the framework's own domain (`Samen.Suite`). The suite holds the operator's customers
  and those of every organisation in one table, so its customer has a column that says which organisation it stands for.
  """
  @spec suite_roles() :: [atom()]
  def suite_roles, do: [:customer]

  # ---------------------------------------------------------------------------
  # Customer — 🔒 PII: billing_name (vault :pii_name), billing_email (vault :pii_email).
  # Org-scoped. A provider-mirror customer record.
  # ---------------------------------------------------------------------------
  defmacro define_customer(module, otp_app, domain, repo, abbrev, suite? \\ false) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Customer — a billing customer record 🔒 (doc scope table `customer🔒`).

        `billing_name` and `billing_email` are vault-routed PII (masked by default;
        plaintext only via the declared reveal action under a grant). Org-scoped.

        Maps to the billing provider's Customer. The provider customer ref
        (`provider_customer_ref`) is an opaque external reference — NOT PII, NOT
        vault-routed (it is a vendor reference, not subject identity data).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "Somebody an organization bills, mirrored from the customer the payment provider holds, with a vault-routed name and email address. Writes need the member role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["billing customer", "payer"])
        end

        postgres do
          table("#{unquote(abbrev)}_customer")
          repo(unquote(repo))
        end

        attributes do
          # Opaque provider vendor ref. Not PII (it is a vendor reference, not a subject
          # identity field). Non-pii! by design: the provider generates it, it never
          # names or identifies a natural person by itself.
          attribute(:provider_customer_ref, :string, public?: true,
            description: "The payment provider's id for this customer, an opaque reference; empty while the provider does not know the customer."
          )
          attribute(:status, :atom,
            public?: true,
            default: :active,
            constraints: [one_of: [:active, :inactive, :deleted]],
            description: "Where the relationship with the customer stands; active by default."
          )
          # Non-PII currency preference.
          attribute(:currency, :string, public?: true, default: "USD",
            description: "Currency code of the customer, such as USD, which is the default. It is stored as text; every price and invoice carries its own currency."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)

          if unquote(suite?) do
            # Not public: no action takes it from a caller. `Samen.Billing.Platform` writes and reads it.
            attribute(:account_org_id, :uuid,
              description: "The organization an operator's customer stands for; empty on a customer of an organization of its own. Only the billing engines set it."
            )
          end
        end

        pii do
          vault(:pii_name)
          vault(:pii_email)

          # Scalar PII: columns carry the pii_ prefix (pii_bcu_billing_name, pii_bcu_billing_email).
          pii_attribute(:billing_name, :string, vault: :pii_name,
            description: "Name the customer is billed under; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )
          pii_attribute(:billing_email, :string, vault: :pii_email,
            description: "Address invoices are meant for; vault-routed, so a plain read returns a masked vault reference and code resolving it through Samen.Api.PiiResolution gets clear text on the planes that rule allows. AI egress masks it."
          )

          reveal(:reveal_customer)
          # a company of the CRM finds its customer by it (`Samen.CRM.AccountLink`)
          lookup(:billing_email, by: :domain)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])

          # The declared reveal action (plaintext under a grant only).
          action :reveal_customer, :map do
            argument(:subject_id, :string, allow_nil?: false)

            run({Samen.Reveal.GrantProbe, label: :billing_email})
          end
        end

        policies do
          policy action_type([:read, :create, :update, :destroy]) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # The reveal action's grant gate (inside run/2) is the real control.
          # Allow it to run for any actor — the grant check denies by default.
          policy action(:reveal_customer) do
            authorize_if(actor_present())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Subscription — active/inactive billing subscription. Org-scoped. No PII.
  # Belongs to a customer + plan.
  # ---------------------------------------------------------------------------
  defmacro define_subscription(
             module,
             otp_app,
             domain,
             repo,
             abbrev,
             customer_mod,
             plan_mod,
             event_mod,
             price_mod
           ) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Subscription — an active billing subscription (doc scope table
        `subscription`). Tied to a customer and a plan. Org-scoped. No PII.

        Maps to the billing provider's Subscription. `provider_subscription_ref` is an
        opaque vendor reference, not PII. It carries a DB-unique fence (T106 decision
        (e)) in each host migration — the mirror idempotency guard.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :status,
          abbrev: unquote(abbrev)

        resource do
          description(
            "A customer's subscription to one plan, with its state and billing period. Every create and update is also recorded as a subscription movement. Written by the billing engines, and by an admin on the billing pages; reads are limited to the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_subscription")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_subscription_ref, :string, public?: true,
            description: "The payment provider's id for the subscription, an opaque reference. No two rows hold the same one, by a database index."
          )
          attribute(:status, :atom,
            public?: true,
            default: :active,
            constraints: [one_of: [:active, :inactive, :trialing, :past_due, :cancelled, :unpaid]],
            description: "State of the subscription, active by default. Active, trialing and past_due count towards recurring revenue; the other states count as none."
          )
          attribute(:current_period_start, :utc_datetime, public?: true,
            description: "Start of the billing period that is running, as the payment provider reports it."
          )
          attribute(:current_period_end, :utc_datetime, public?: true,
            description: "End of the billing period that is running, as the payment provider reports it. A usage quota gives no answer once it has passed."
          )
          attribute(:trial_end, :utc_datetime, public?: true,
            description: "When the trial ends or ended; empty when there is none."
          )
          attribute(:cancel_at, :utc_datetime, public?: true,
            description: "When the subscription is set to end; empty when no end is set."
          )
          attribute(:cancelled_at, :utc_datetime, public?: true,
            description: "When the subscription was cancelled. It can lie before the day the subscription ends."
          )
          attribute(:subscription_items, :map, public?: true,
            description: "The items of the subscription at the payment provider: under the provider's id of each item its price and the metric it counts, at most 20. Usage is reported to an item. Empty when the provider named none."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to :customer, unquote(customer_mod) do
            description("The customer who holds the subscription; a write is refused unless the customer is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end

          belongs_to :plan, unquote(plan_mod) do
            description("The plan subscribed to; a write is refused unless the plan is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        # F3.2 same-org FK: a subscription may only reference a same-org customer/plan.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:customer, :plan]})

          # WS-B / G7 (ADR-017): the movement-capture seam. On every subscription
          # create/update, append ONE bounded, non-PII `mov` row via the pure
          # MovementClassifier — best-effort (an append failure NEVER aborts the
          # subscription write; the state is load-bearing, the ledger rides along),
          # exactly like the Invoice StatusChange seam. Verticals inherit emission
          # at 0 LOC (the change is on the kernel blueprint).
          change(
            {Samen.Billing.SubscriptionMovement,
             event_resource: unquote(event_mod),
             plan_resource: unquote(plan_mod),
             price_resource: unquote(price_mod)}
          )
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            description("no actor writes this row: the billing engines do (authorize?: false), and an admin through Samen.Billing.ManualEntry")
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Plan — Tier-0 config rows: the per-org billing plan catalog. Org-scoped.
  # Admin-gated writes. The malleability ladder's bottom rung.
  # ---------------------------------------------------------------------------
  defmacro define_plan(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Plan — Tier-0 config rows (doc scope table `plan`; malleability
        ladder §7 "config rows cover ~70%"). One row per billing plan per org.
        Tenants set up their plan catalog (Free / Pro / Enterprise) without forking
        the product. Admin-gated writes. Org-scoped.

        Maps to the billing provider's Plan/Product. `provider_plan_ref` is an opaque vendor reference.

        ADR-040 §5.9 roster: `plan` adopts E6 soft-delete (`archivable true`). No
        cascades declared for billing (§5.4) — Plan archives independently of its
        Price/Subscription/Entitlement consumers, which stay live (no PII on this
        resource, so INV-1 masking is not applicable here).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :name,
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "A plan an organization sells, with the features it includes; its prices are rows of their own. Archivable. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["pricing tier"])
        end

        postgres do
          table("#{unquote(abbrev)}_plan")
          repo(unquote(repo))
        end

        attributes do
          attribute(:name, :string, public?: true, allow_nil?: false,
            description: "Key of the plan, such as team, by which the code that writes an app's plan list finds the row again; required."
          )
          attribute(:label, :string, public?: true,
            description: "Name of the plan as customers read it; the plan page shows the key when it is empty."
          )
          attribute(:description, :string, public?: true,
            description: "Text the plan page shows below the name of the plan."
          )
          attribute(:provider_plan_ref, :string, public?: true,
            description: "The payment provider's id for the plan or product, an opaque reference; it may be empty."
          )
          attribute(:interval, :atom,
            public?: true,
            default: :monthly,
            constraints: [one_of: [:monthly, :annual, :weekly, :daily, :one_time]],
            description: "How often the plan is billed, monthly by default. Each price carries an interval of its own."
          )
          attribute(:enabled, :boolean, public?: true, default: true,
            description: "Whether the plan is on offer, true by default. The plan page lists enabled plans only."
          )
          # Feature entitlements granted by this plan (bounded map: %{feature_key => true}).
          attribute(:features, :map, public?: true, default: %{},
            description: "Map from feature key to true for each feature the plan includes. A completed checkout turns each of them into an entitlement of the new subscription."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Price — Tier-0 config rows: a price point for a plan. Org-scoped.
  # Admin-gated writes. Belongs to a Plan.
  # ---------------------------------------------------------------------------
  defmacro define_price(module, otp_app, domain, repo, abbrev, plan_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Price — Tier-0 config rows (doc scope table `price`). One price
        point per plan per org (e.g. $29/mo for Pro Monthly, $290/yr for Pro Annual).
        Admin-gated writes. Org-scoped.

        Maps to the billing provider's Price. `provider_price_ref` is an opaque vendor reference.

        ADR-040 §5.9 roster: `price` adopts E6 soft-delete (`archivable true`). No
        cascades declared for billing (§5.4) — Price archives independently of its
        parent Plan (no PII on this resource, so INV-1 masking is not applicable here).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev),
          archivable: true

        resource do
          description(
            "What a plan costs per interval, as one amount with its currency. Archivable. Writes need the admin role; reads are limited to the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_price")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_price_ref, :string, public?: true,
            description: "The payment provider's id for the price, an opaque reference. The plan page can start a plan only when its price has one."
          )
          # ADR-036 H1/D7: the paired `unit_amount_cents :integer` + `currency :string`
          # convention is replaced by ONE Money composite attribute (destructive,
          # pre-1.0, single data-copy migration — no deprecation window; T12). No
          # default (matches the prior `unit_amount_cents`'s no-default, allow_nil?:
          # false — a price must always be set explicitly, currency included).
          attribute(:unit_amount, Samen.Type.Money, public?: true, allow_nil?: false,
            description: "Amount charged per interval, with its own currency; required."
          )
          attribute(:interval, :atom,
            public?: true,
            default: :monthly,
            constraints: [one_of: [:monthly, :annual, :weekly, :daily, :one_time]],
            description: "How often the amount is charged, monthly by default. The ledger of subscription movements counts monthly prices only."
          )
          attribute(:active, :boolean, public?: true, default: true,
            description: "Whether the price is in use, true by default. When the plan list of an app changes an amount, the earlier price stays as an inactive row."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to :plan, unquote(plan_mod) do
            description("The plan this is a price of; a write is refused unless the plan is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        # F3.5 same-org FK: a price may only reference a same-org plan.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:plan]})
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            forbid_unless(Samen.Policy.OrgScope)
            forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})
            authorize_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Invoice — a billing invoice. Org-scoped. No PII. Belongs to customer + subscription.
  # ---------------------------------------------------------------------------
  defmacro define_invoice(module, otp_app, domain, repo, abbrev, customer_mod, subscription_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Invoice — a billing invoice (doc scope table `invoice`). Linked to a
        customer and subscription. Line items stored as a bounded jsonb map.
        Org-scoped. No PII (customer references are opaque IDs).

        Maps to the billing provider's Invoice. `provider_invoice_ref` is an opaque vendor reference.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          keyset_sort: :due_date,
          abbrev: unquote(abbrev)

        resource do
          description(
            "An invoice to a customer, mirrored from the payment provider with its amounts, tax and links. A change to open, paid, void or uncollectible raises a notification. Written by the billing engines, and by an admin on the billing pages; reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["bill"])
          field(:amount_due_cents, units: "minor units of the currency")
          field(:amount_paid_cents, units: "minor units of the currency")
          field(:tax_amount_cents, units: "minor units of the currency")
        end

        postgres do
          table("#{unquote(abbrev)}_invoice")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_invoice_ref, :string, public?: true,
            description: "The payment provider's id for the invoice, an opaque reference. The invoice mirror finds the row to update by it."
          )
          attribute(:status, :atom,
            public?: true,
            default: :draft,
            constraints: [one_of: [:draft, :open, :paid, :void, :uncollectible]],
            description: "State of the invoice, draft by default. The invoice list shows an open invoice past its due date as overdue."
          )
          attribute(:amount_due_cents, :integer, public?: true, default: 0,
            description: "Amount to be paid for the invoice, 0 by default."
          )
          attribute(:amount_paid_cents, :integer, public?: true, default: 0,
            description: "Amount paid on the invoice so far, 0 by default."
          )
          attribute(:currency, :string, public?: true, default: "USD",
            description: "Currency code of the amounts on the invoice, such as USD, which is the default."
          )
          attribute(:period_start, :utc_datetime, public?: true,
            description: "Start of the period the invoice covers, as the payment provider reports it."
          )
          attribute(:period_end, :utc_datetime, public?: true,
            description: "End of the period the invoice covers, as the payment provider reports it."
          )
          attribute(:due_date, :utc_datetime, public?: true,
            description: "When payment is due. An open invoice past this time is overdue."
          )
          attribute(:paid_at, :utc_datetime, public?: true,
            description: "When the invoice was paid; empty until then."
          )
          # Line items as bounded jsonb: [%{description:, amount_cents:, quantity:}]
          attribute(:line_items, {:array, :map}, public?: true, default: [],
            description: "Lines of the invoice, each a map with description, amount_cents and quantity; empty when the provider sent none."
          )
          # B4/B6 (T22; ADR-038 §3.5) — tax mirror, fail-honest (ADR-014 shape applied
          # to tax): `nil` means the provider genuinely computed no tax for this
          # invoice (automatic tax not enabled / not applicable) — NEVER a fabricated
          # `0`. Only an authoritative fetch that returns an explicit tax figure (which
          # may itself be zero, e.g. a fully-exempt line) ever populates this column.
          # Mirrored verbatim from the provider's snapshot; never computed here.
          attribute(:tax_amount_cents, :integer, public?: true,
            description: "Tax the payment provider computed. Empty means that it computed none, which is not the same as zero; Samen never computes it."
          )
          # Itemized tax breakdown lines (bounded jsonb), mirrored verbatim:
          # [%{"amount_cents" =>, "display_name" =>, "percentage" =>, "jurisdiction" =>}].
          # Empty when the provider computed no per-line tax breakdown (fail-honest —
          # an empty list, never invented line items).
          attribute(:tax_lines, {:array, :map}, public?: true, default: [],
            description: "Breakdown of the tax, each line a map with amount_cents, display_name, percentage and jurisdiction; empty when the provider gave none."
          )
          # B6 (T22) — the provider's HOSTED invoice/receipt pages (tenant-facing
          # links only; no PDF mirroring, ADR-038 §3.5). Absent until the invoice is
          # finalized; nil is the honest "not yet available", never a placeholder URL.
          attribute(:hosted_invoice_url, :string, public?: true,
            description: "Link to the payment provider's own page for the invoice; empty until the provider gives one."
          )
          attribute(:hosted_receipt_url, :string, public?: true,
            description: "Link to the payment provider's receipt; empty until the provider gives one."
          )
          # T22 mirror-write idempotency marker (the applied event's id) — an
          # internal bookkeeping field, NOT the Tier-1 `custom` bag (that engine is
          # a closed-world, org-declared field set; this is a framework-owned
          # column, the same opaque-reference shape as this resource's other
          # provider-reference attribute above).
          attribute(:last_event_id, :string, public?: true,
            description: "Id of the provider event that was applied last, kept so that the same event delivered again is recognised."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to :customer, unquote(customer_mod) do
            description("The customer who is billed; a write is refused unless the customer is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end

          belongs_to :subscription, unquote(subscription_mod) do
            description("The subscription the invoice bills, empty for an invoice without one; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        # F3.2 same-org FK: an invoice may only reference a same-org customer/subscription.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:customer, :subscription]})

          # WS-A A4 event source (design §2.3 "invoice events"): a status TRANSITION
          # to open/paid/void/uncollectible emits an in-app notification through
          # Samen.Notifications.Engine.emit/1 — best-effort (an unwired engine or an
          # engine error never aborts the invoice write) and preference-gated (a
          # suppressed event type writes NO record). Bounded ids + framework copy
          # only; the subject travels as an object REF, never denormalized data.
          change(
            {Samen.Notifications.StatusChange,
             event_prefix: "invoice",
             ref_key: "billing.invoice",
             statuses: [:open, :paid, :void, :uncollectible]}
          )
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            description("no actor writes this row: the billing engines do (authorize?: false), and an admin through Samen.Billing.ManualEntry")
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Payment — a payment record. Org-scoped. No PII. Belongs to invoice + customer.
  # ---------------------------------------------------------------------------
  defmacro define_payment(module, otp_app, domain, repo, abbrev, invoice_mod, customer_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Payment — a payment record (doc scope table `payment`). Linked to an
        invoice and a customer. Org-scoped. No PII.

        Maps to the billing provider's PaymentIntent. `provider_payment_ref` is an
        opaque vendor reference. Card/bank details are NEVER stored here — those live in
        the provider's vault. This record carries only amounts, status, and opaque IDs.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "A payment by a customer, with its outcome, for an invoice or on its own. Samen's own mirrors write invoices and no payments, so rows come from the app or an adapter. No actor writes these rows; reads are limited to the actor's own organization."
          )
        end

        meaning do
          field(:amount_cents, units: "minor units of the currency")
        end

        postgres do
          table("#{unquote(abbrev)}_payment")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_payment_ref, :string, public?: true,
            description: "The payment provider's id for the payment, an opaque reference; it may be empty."
          )
          attribute(:status, :atom,
            public?: true,
            default: :pending,
            constraints: [
              one_of: [:pending, :succeeded, :failed, :cancelled, :requires_action, :processing]
            ],
            description: "Outcome of the payment, pending by default."
          )
          attribute(:amount_cents, :integer, public?: true, allow_nil?: false,
            description: "Amount of the payment; required."
          )
          attribute(:currency, :string, public?: true, default: "USD",
            description: "Currency code of the amount, such as USD, which is the default."
          )
          attribute(:payment_method_type, :atom,
            public?: true,
            default: :card,
            constraints: [one_of: [:card, :bank_transfer, :sepa, :ach, :other]],
            description: "Kind of payment method used, card by default."
          )
          # Last 4 digits of card (non-PII metadata safe to display; never full PAN).
          attribute(:last4, :string, public?: true,
            description: "Last four digits of the card or account, for display. The full number has no place in the catalog: the gate refuses a column for it."
          )
          attribute(:paid_at, :utc_datetime, public?: true,
            description: "When the payment went through; empty until then."
          )
          attribute(:failure_code, :string, public?: true,
            description: "Code the payment provider gave for a payment that failed; empty otherwise."
          )
          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to :invoice, unquote(invoice_mod) do
            description("The invoice that is paid, empty for a payment without one; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end

          belongs_to :customer, unquote(customer_mod) do
            description("The customer who pays; a write is refused unless the customer is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        # F3.2 same-org FK: a payment may only reference a same-org invoice/customer.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:invoice, :customer]})
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            description("no actor writes this row: the billing engines do (authorize?: false)")
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Usage — metered usage for a subscription. Org-scoped. No PII.
  # ---------------------------------------------------------------------------
  defmacro define_usage(module, otp_app, domain, repo, abbrev, subscription_mod) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Usage — metered usage for a subscription (doc scope table `usage`).
        One row per metric per billing window per subscription. Org-scoped. No PII.

        Maps to the billing provider's UsageRecord. Used to track seat-count, API calls, storage, etc.
        for usage-based billing plans.

        ## A derived tally (T163; ADR-051 P2)

        A `Usage` row is never written by a caller. `Samen.Billing.UsageTally.rebuild/5`
        RECOMPUTES it from the insert-only `UsageEvent` ledger (the sum of the period's
        captured quantities — never an increment of the previous value), through the
        guarded `:rebuild_tally` upsert on the `(org, subscription, metric, period_start)`
        identity. The ledger is insert-only, so a tally only ever grows.

        `reported_quantity` is the total the provider was sent last. A larger one is sent
        whole, because the provider bills the last total of a period. `:mark_reported` is the
        one other mutation, and it only ever moves `reported_quantity` forward, never past
        `quantity`.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "Total of one metric a subscription used in one billing period, computed again from the usage events by Samen.Billing.UsageTally. Nobody writes a total directly. Reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["usage total", "metered usage"])
        end

        postgres do
          table("#{unquote(abbrev)}_usage")
          repo(unquote(repo))
        end

        attributes do
          # The metric being measured (e.g. :api_calls, :seats, :storage_gb).
          # Bounded atom to prevent free-text cardinality explosion.
          attribute(:metric, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [
              one_of: [:api_calls, :seats, :storage_gb, :events, :messages, :custom_metric]
            ],
            description: "What is counted; one row holds one metric."
          )
          attribute(:quantity, :integer, public?: true, allow_nil?: false, default: 0,
            description: "Sum of the usage events of the period. A rebuild replaces it by the sum computed again and never adds to it."
          )
          attribute(:period_start, :utc_datetime, public?: true,
            description: "Start of the period; an event at this very moment belongs to it."
          )
          attribute(:period_end, :utc_datetime, public?: true,
            description: "End of the period; an event at this very moment belongs to the next one."
          )
          attribute(:reported_at, :utc_datetime, public?: true,
            description: "When usage was last reported to the payment provider; empty until then."
          )

          # How much of `quantity` the provider has already been sent (ADR-051 P2).
          attribute(:reported_quantity, :integer,
            public?: true,
            allow_nil?: false,
            default: 0,
            constraints: [min: 0],
            description: "Part of the quantity the payment provider has been sent. It only moves forward, never past the quantity, and the next report sends the difference."
          )
        end

        identities do
          identity(:unique_tally, [:org_id, :subscription_id, :metric, :period_start])
        end

        relationships do
          belongs_to :subscription, unquote(subscription_mod) do
            description("The subscription that used it; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end
        end

        # F3.5 same-org FK: a usage row may only reference a same-org subscription.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:subscription]})
        end

        actions do
          # A derived tally: read, the guarded rebuild upsert, and the reporter's
          # forward-only stamp. No generic create/update/destroy (ADR-051 §2.4).
          defaults([:read])

          create :rebuild_tally do
            accept([:org_id, :subscription_id, :metric, :quantity, :period_start, :period_end])
            change(Samen.Billing.UsageTally.Guard)
          end

          update :mark_reported do
            accept([:reported_quantity, :reported_at])
            require_atomic?(false)
            validate(Samen.Billing.UsageTally.ForwardOnly)
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # The tally and the reporter write with authorize?: false; no actor writes a total or says what was reported.
          policy action_type([:create, :update, :destroy]) do
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # SubscriptionEvent (`mov`) — the append-only subscription-movement ledger
  # (WS-B / G7; ADR-017). One row per subscription create/update, appended by the
  # `Samen.Billing.SubscriptionMovement` change. Token-blind by construction: every
  # column is a bounded id / enum / integer / timestamp — NO PII. Org-scoped.
  # Belongs (soft ref, id only) to a subscription/customer/plan.
  # ---------------------------------------------------------------------------
  defmacro define_subscription_event(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.SubscriptionEvent (`mov`) — the append-only subscription-movement
        ledger (ADR-017; WS-B / G7 revenue analytics). One row is appended per
        subscription create/update by `Samen.Billing.SubscriptionMovement`, carrying
        the movement `kind` (new/expansion/contraction/churn/reactivation/noop), the
        SIGNED `mrr_delta_cents`, and the `mrr_before_cents`/`mrr_after_cents` so the
        ledger reconciles without a re-join to price history (Invariant R1).

        ## Append-only

        No `:update` / `:destroy` action is exposed — a movement is an immutable
        historical fact. Rows shred via the standard rollup erasure arm (subject-keyed
        on `customer_id`), never mutated in place.

        ## No PII by construction

        Every column is a bounded id (uuid ref), an enum, a signed integer, or a
        timestamp — the same discipline as `Samen.WideEvent`. A name/email/freeform
        string CANNOT enter a `mov` row; the resource carries no `pii do` block and no
        plain string attribute. This is what lets `mov` mirror cleanly through the
        vault-excluded CDC projection and feed cross-tenant revenue tiers under the
        k-anon floors without a masking fork (ADR-017 §3).

        Org-scoped: `OrgScope` read; no actor creates a row (the change writes with
        `authorize?: false` as a framework emit, like the notifications engine).
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "One movement of a subscription and what it did to monthly recurring revenue, appended when a subscription is created or updated. No actor writes, changes or deletes a row."
          )
        end

        meaning do
          synonyms(["subscription movement", "revenue movement"])
          field(:mrr_delta_cents, units: "minor units of the currency")
          field(:mrr_before_cents, units: "minor units of the currency")
          field(:mrr_after_cents, units: "minor units of the currency")
        end

        postgres do
          table("#{unquote(abbrev)}_subscription_event")
          repo(unquote(repo))
        end

        attributes do
          # Bounded soft refs (id only — NOT belongs_to, so a shredded/deleted
          # subscription never blocks the immutable historical row). No FK cascade:
          # the ledger outlives the mutable subscription row it describes.
          attribute(:subscription_id, :uuid, public?: true, allow_nil?: false,
            description: "Id of the subscription that moved, without a foreign key, so the row outlives the subscription."
          )
          attribute(:customer_id, :uuid, public?: true,
            description: "Id of the customer who holds the subscription, without a foreign key."
          )
          attribute(:plan_id, :uuid, public?: true,
            description: "Id of the plan after the movement, without a foreign key."
          )
          attribute(:from_plan_id, :uuid, public?: true,
            description: "Id of the plan before the movement; empty for a new subscription."
          )

          # The classified movement kind (bounded enum — from MovementClassifier).
          attribute(:kind, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [
              one_of: [:new, :expansion, :contraction, :churn, :reactivation, :noop]
            ],
            description: "What the movement did to revenue: started it, raised it, lowered it, ended it, brought it back, or nothing (noop)."
          )

          # The reconciliation quantity: signed MRR delta + self-contained before/after.
          attribute(:mrr_delta_cents, :integer, public?: true, allow_nil?: false, default: 0,
            description: "Change of monthly recurring revenue, negative when it fell; 0 for a noop."
          )
          attribute(:mrr_before_cents, :integer, public?: true, allow_nil?: false, default: 0,
            description: "Monthly recurring revenue of the subscription before the movement: the monthly price of its plan, or 0 when it did not count."
          )
          attribute(:mrr_after_cents, :integer, public?: true, allow_nil?: false, default: 0,
            description: "Monthly recurring revenue of the subscription after the movement: the monthly price of its plan, or 0 when it does not count."
          )

          # The from/to status pair the movement was classified from (bounded enums —
          # auditability of the classification without a re-derivation).
          attribute(:from_status, :atom,
            public?: true,
            constraints: [
              one_of: [:active, :inactive, :trialing, :past_due, :cancelled, :unpaid]
            ],
            description: "State of the subscription before the movement; empty for a new one."
          )

          attribute(:to_status, :atom,
            public?: true,
            constraints: [
              one_of: [:active, :inactive, :trialing, :past_due, :cancelled, :unpaid]
            ],
            description: "State of the subscription after the movement."
          )

          # The bounded reason for the movement (why the row exists).
          attribute(:reason, :atom,
            public?: true,
            default: :status_change,
            constraints: [
              one_of: [:status_change, :price_change, :backfill_snapshot]
            ],
            description: "Why the row exists: price_change when the subscription counted before and after, status_change otherwise, backfill_snapshot for a row written afterwards."
          )

          # MICROSECOND precision (T121): the movement ledger is a REVENUE-reconciliation
          # ledger whose read guarantees a total, chronological order. Second-precision
          # `:utc_datetime` collapses every movement written inside the same wall-clock
          # second to ONE tied sort key (rapid lifecycle transitions — new → upgrade →
          # downgrade → cancel → reactivate — all land in the same second), leaving the
          # `sort(inserted_at, occurred_at)` read with NO discriminating key and Postgres
          # free to return an ARBITRARY permutation of the tied group. `id` is a random
          # UUIDv4 (not time-ordered), so it cannot recover chronology. Microsecond
          # `occurred_at` gives each append a distinct business-time instant, so the
          # ledger read is a strict total order that respects real chronology. (Mirrors
          # the T104 session-eviction fix: widen the ordering timestamp to usec.)
          attribute(:occurred_at, :utc_datetime_usec, public?: true, allow_nil?: false,
            description: "When the movement happened, to the microsecond, so that movements within one second keep their order."
          )
        end

        actions do
          # Append-only: read + a bounded create action ONLY. No update/destroy — a
          # movement is an immutable fact. (Erasure shreds via the rollup arm, not a
          # per-row destroy exposed to callers.)
          defaults([:read])

          create :append do
            accept([
              :subscription_id,
              :customer_id,
              :plan_id,
              :from_plan_id,
              :kind,
              :mrr_delta_cents,
              :mrr_before_cents,
              :mrr_after_cents,
              :from_status,
              :to_status,
              :reason,
              :occurred_at,
              :org_id
            ])
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type(:create) do
            description("no actor writes this row: the change on Subscription appends it (authorize?: false)")
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # UsageEvent — the insert-only usage-capture ledger (T163; ADR-051). One row per
  # captured usage event, written ONLY through `Samen.Billing.Meter.record/3`. Every
  # column is a bounded id / enum / integer / timestamp — NO PII, no plain string.
  # Org-scoped. Soft ref (id only) to a subscription.
  # ---------------------------------------------------------------------------
  defmacro define_usage_event(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.UsageEvent — the insert-only usage-capture ledger (T163; ADR-051 §2).
        One row per captured usage event. The per-period `Usage` tally is DERIVED from
        these rows; it is never the thing a caller writes.

        ## One write path

        `Samen.Billing.Meter.record/3` is the only sanctioned writer. The `:record`
        action carries `Samen.Billing.Meter.ChokepointGuard`, which refuses any create
        that did not come through the Meter, so a direct `Ash.create` fails closed.

        ## Insert-only, idempotent

        No `:update` / `:destroy` action exists — a captured event is an immutable fact.
        The identity `(org_id, idempotency_key)` makes a replayed capture a no-op: the
        Meter upserts on it with no fields to change, so the second capture returns the
        first row and never a second one. `idempotency_key` is a UUID DERIVED from the
        caller's event identity (`Meter.idempotency_key/2`), so it is stable across
        retries by construction and carries no free text.

        ## No PII by construction

        Every column is a bounded id, an enum, a positive integer or a timestamp (the
        `mov` discipline): the default-deny CDC classifier mirrors all of them without
        a `non_pii!` clearance. The caller's `source_ref` is hashed into the key and is
        NEVER stored.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "One use of a metered feature, written only by Samen.Billing.Meter and never changed or deleted. The same event captured twice is one row. Reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["metered event"])
        end

        postgres do
          table("#{unquote(abbrev)}_usage_event")
          repo(unquote(repo))
        end

        attributes do
          # The metric — the same bounded set as the Usage tally, so a tally rebuild
          # (ADR-051 P2) groups events without translation.
          attribute(:metric, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [
              one_of: [:api_calls, :seats, :storage_gb, :events, :messages, :custom_metric]
            ],
            description: "What was used; the usage totals count the same metrics."
          )

          # A capture is a positive quantity. A decrease is not a usage event — the
          # tally is derived, so there is nothing to "undo" by writing a negative row.
          attribute(:quantity, :integer, public?: true, allow_nil?: false, constraints: [min: 1],
            description: "How much was used, 1 or more. There are no negative events."
          )

          # Soft ref (id only — NOT belongs_to): usage can be captured before, and must
          # outlive, the subscription row it will be billed against.
          attribute(:subscription_id, :uuid, public?: true,
            description: "Id of the subscription that used it, without a foreign key; empty when the capture named none, and such an event is in no usage total."
          )

          # The derived dedup key (see `Samen.Billing.Meter.idempotency_key/2`).
          attribute(:idempotency_key, :uuid, public?: true, allow_nil?: false,
            description: "Key computed from the metric and the caller's own name for the event. It is unique within the organization, which is how a repeated capture is recognised."
          )

          # Microsecond business time (the T121 lesson from `mov`): events inside one
          # wall-clock second must keep a total order.
          attribute(:occurred_at, :utc_datetime_usec, public?: true, allow_nil?: false,
            description: "When the use happened, to the microsecond; it decides which period the event counts for."
          )
        end

        identities do
          identity(:unique_idempotency_key, [:org_id, :idempotency_key])
        end

        actions do
          # Insert-only: read + ONE guarded create. No update/destroy.
          defaults([:read])

          create :record do
            accept([
              :metric,
              :quantity,
              :subscription_id,
              :idempotency_key,
              :occurred_at,
              :org_id
            ])

            change(Samen.Billing.Meter.ChokepointGuard)
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          # The Meter writes with authorize?: false (a framework capture, like the
          # `mov` change); no actor records an event, and the chokepoint guard refuses
          # a direct caller regardless.
          policy action_type(:create) do
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Entitlement — a feature entitlement for a subscription. Org-scoped. No PII.
  # Belongs to subscription + plan.
  # ---------------------------------------------------------------------------
  defmacro define_entitlement(
             module,
             otp_app,
             domain,
             repo,
             abbrev,
             subscription_mod,
             plan_mod
           ) do
    quote do
      defmodule unquote(module) do
        @moduledoc """
        Billing.Entitlement — a feature entitlement for a subscription (doc scope table
        `entitlement`). One row per feature per subscription; the `entitled?/3` check
        helper gates feature access by querying these rows.

        Org-scoped. No PII. Feature keys are bounded atoms.

        Example check:

            Samen.Billing.Entitlements.entitled?(org_id, :advanced_reporting, repo)
            # => {:ok, true} | {:ok, false}

        ## Numeric limits (T163; ADR-051 P3, D2 option (a))

        A row may also carry a usage `metric` and a `limit` on it: the most of that
        metric the subscription may use per billing period, with `nil` meaning
        unlimited. The limit is MIRRORED from the provider's plan like every other
        entitlement field, never computed here. `Samen.Billing.Quota.within_limit?/4`
        reads it.
        """
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "Permission for a subscription to use one feature, optionally until a date and with a limit on one metric. Written by the billing engines, and by an admin on the billing pages; reads are limited to the actor's own organization."
          )
        end

        postgres do
          table("#{unquote(abbrev)}_entitlement")
          repo(unquote(repo))
        end

        attributes do
          # The feature this entitlement grants. Bounded atom: product-defined feature
          # keys. A plan grants a set of features (Plan.features map); this row is the
          # per-subscription materialized entitlement.
          attribute(:feature, :atom,
            public?: true,
            allow_nil?: false,
            constraints: [
              one_of: [
                :basic,
                :advanced_reporting,
                :api_access,
                :custom_domains,
                :sso,
                :audit_log,
                :priority_support,
                :unlimited_seats,
                :custom_metric
              ]
            ],
            description: "The feature that may be used, one of a fixed list of keys."
          )
          attribute(:granted, :boolean, public?: true, default: true,
            description: "Whether the permission stands, true by default. A row that is not granted gives no access."
          )
          attribute(:expires_at, :utc_datetime, public?: true,
            description: "When the permission ends; empty means that it has no end."
          )

          # ADR-051 P3: the usage metric this row limits (same bounded set as Usage),
          # and the per-period limit on it, mirrored from the plan. nil = unlimited.
          attribute(:metric, :atom,
            public?: true,
            constraints: [
              one_of: [:api_calls, :seats, :storage_gb, :events, :messages, :custom_metric]
            ],
            description: "The metric the limit is for; empty for a permission without a limit."
          )

          attribute(:limit, :integer, public?: true, constraints: [min: 0],
            description: "Most of the metric the subscription may use in one billing period. With a metric, empty means unlimited; Samen.Billing.Quota answers from it and never stops a capture."
          )

          # Tier-1 custom bag.
          attribute(:custom, :map, public?: true)
        end

        relationships do
          belongs_to :subscription, unquote(subscription_mod) do
            description("The subscription that has the permission; a write is refused unless it is in the same organization.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(false)
          end

          belongs_to :plan, unquote(plan_mod) do
            description("The plan the permission comes from; it may be empty.")
            public?(true)
            attribute_type(:uuid)
            allow_nil?(true)
          end
        end

        # F3.5 same-org FK: an entitlement may only reference a same-org subscription/plan.
        changes do
          change({Samen.Policy.SameOrgFk, relationships: [:subscription, :plan]})
        end

        actions do
          defaults([:read, :destroy, create: :*, update: :*])
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            description("no actor writes this row: the billing engines do (authorize?: false), and an admin through Samen.Billing.ManualEntry")
            forbid_if(always())
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # DunningCase: one invoice of the provider that could not be collected. Only `Samen.Billing.PlatformDunningMirror` writes it.
  # ---------------------------------------------------------------------------
  defmacro define_dunning_case(module, otp_app, domain, repo, abbrev) do
    quote do
      defmodule unquote(module) do
        @moduledoc "Billing.DunningCase: an invoice that could not be collected, with the provider's own schedule. No PII."
        use Samen.Resource,
          framework: true,
          otp_app: unquote(otp_app),
          domain: unquote(domain),
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          abbrev: unquote(abbrev)

        resource do
          description(
            "An invoice of the payment provider that could not be collected, with how often the provider tried and when it tries again. The provider's events write it; it stays when it closes, with a status that says how. Reads are limited to the actor's own organization."
          )
        end

        meaning do
          synonyms(["failed payment", "payment retry"])
        end

        postgres do
          table("#{unquote(abbrev)}_dunning_case")
          repo(unquote(repo))
        end

        attributes do
          attribute(:provider_invoice_ref, :string, public?: true, allow_nil?: false,
            description: "The payment provider's id for the invoice, an opaque reference. An invoice has one case, however often it fails."
          )
          attribute(:provider_subscription_ref, :string, public?: true,
            description: "The payment provider's id for the subscription the invoice is for; empty when it is for none."
          )
          attribute(:status, :atom,
            public?: true,
            allow_nil?: false,
            default: :open,
            constraints: [one_of: [:open, :recovered, :void, :uncollectible]],
            description: "Open while the invoice is unpaid, recovered once it was paid, void or uncollectible when the payment provider closed it without a payment."
          )
          attribute(:attempt_count, :integer, public?: true,
            description: "How often the payment provider has tried to collect the invoice, as it reports it."
          )
          attribute(:next_payment_attempt, :utc_datetime, public?: true,
            description: "When the payment provider tries again; empty when it does not."
          )
          attribute(:grace_until, :utc_datetime, public?: true,
            description: "Until when the subscription keeps its features although the invoice is unpaid: a number of days from the first failure, and never before the end of what is paid."
          )
          attribute(:last_event_ref, :string, public?: true,
            description: "The payment provider's id for the event the row was last written from."
          )
          attribute(:last_event_at, :utc_datetime_usec, public?: true,
            description: "When that event happened; an event before it changes nothing."
          )
        end

        identities do
          identity(:unique_invoice, [:org_id, :provider_invoice_ref])
        end

        actions do
          defaults([:read])

          create :mirror do
            accept([:org_id, :provider_invoice_ref, :provider_subscription_ref, :status, :attempt_count, :next_payment_attempt, :grace_until, :last_event_ref, :last_event_at])
          end

          update :follow do
            accept([:provider_subscription_ref, :status, :attempt_count, :next_payment_attempt, :grace_until, :last_event_ref, :last_event_at])
          end
        end

        policies do
          policy action_type(:read) do
            authorize_if(Samen.Policy.OrgScope)
          end

          policy action_type([:create, :update, :destroy]) do
            description("no actor writes this row: the events of the payment provider do (authorize?: false)")
            forbid_if(always())
          end
        end
      end
    end
  end
end
