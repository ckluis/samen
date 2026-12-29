defmodule Samen.Scopes.Billing do
  @moduledoc """
  The **Billing** universal scope (T3.3; doc §"The inherited 80%" scope table:
  `customer🔒 · subscription · plan · price · invoice · payment · usage · entitlement`).

  This module is the framework's own domain of the scope, a suite (`Samen.Suite`, ADR-058): it holds the ten resources
  `Samen.Scopes.Billing.{Customer, Subscription, Plan, Price, Invoice, Payment, Usage, Entitlement, SubscriptionEvent, UsageEvent}`,
  compiled on the app's repo and with the app's table names. They do nothing until the app lists the domain:

      config :samen_core, :host_domains, [MyApp.Support, Samen.Scopes.Billing]

  and step 4 of the framework schema (`Samen.Schema.V04`) has moved its tables.

  ## Whose rows

  `org_id` says whose book a row is in. An organisation has its own customers, plans and invoices here; what it pays the app's own
  company is in the operator organisation's rows (`config :my_app, :operator_org_id`), and `Samen.Billing.Platform` is how the app asks
  for it. An organisation reads its own rows only (`Samen.Policy.OrgScope`), so never the operator's, also not those about itself.

  An app that mounted the scope twice, for its organisations and for its operator, names both sets in the map. The rows of the second
  move into the first (`Samen.Schema.SuiteMerge`):

      config :samen_core, Samen.Scopes.Billing,
        adopted_from: MyApp.Billing,
        prefixes: [customer: "mbc", subscription: "mbs", ...],
        merged_from: MyApp.Operator,
        merged_prefixes: [customer: "mpc", subscription: "mps", ...]

  ## Mounting Billing in a host's own domain (the older form)

  The older form stays valid: `use`-ing this module inside a host's Ash domain expands the same **library-authored blueprint**
  (ADR-004) into ten host-owned resources in the host's namespace, each a normal `use Samen.Resource` with the host's `otp_app`,
  `repo`, and `domain`.

  ## Provider-mirror shape

  Billing is modelled as a **provider-mirror shape**: the eight objects map directly
  to a hosted billing provider's Customer / Subscription / Plan / Price / Invoice /
  PaymentIntent / UsageRecord / Entitlement surface. **No live provider calls are
  made here** — this is the internal mirror. Synchronization with the external
  provider is the concern of the `Samen.Billing.Provider` behaviour (ADR-038 §3),
  which a separate, first-party-but-separate adapter package implements; core
  tests select the honest `Samen.Billing.FakeProvider` double instead of a live
  vendor.

  ## PII — customer🔒

  `customer🔒` is the only 🔒 object in this scope. It carries:

    * `billing_name`  → vault `:pii_name`  (scalar; column `pii_bcu_billing_name`)
    * `billing_email` → vault `:pii_email` (scalar; column `pii_bcu_billing_email`)

  All other resources carry only opaque IDs and bounded data — no subject identity.

  ## Tier-0 config rows

  `Plan` and `Price` are the Billing scope's Tier-0 config-row resources: one row per
  plan/price per org. Admins set up their billing catalog without forking the product
  (malleability ladder bottom rung, doc §"A malleability ladder").

  ## Entitlement check helper

  `Samen.Billing.Entitlements.entitled?/3` checks whether an org is entitled
  to a named feature given its active subscription:

      Samen.Billing.Entitlements.entitled?(org_id, :feature_name, repo)
      # => {:ok, true} | {:ok, false} | {:error, reason}

  ## The older form, in full

      defmodule MyApp.Billing do
        use Ash.Domain, validate_config_inclusion?: false

        use Samen.Scopes.Billing,
          otp_app: :my_app,
          repo: MyApp.Repo,
          namespace: MyApp.Billing
      end

  This defines, in the host's namespace:

    * `MyApp.Billing.Customer`     — 🔒 (billing_name/billing_email vault-routed)
    * `MyApp.Billing.Subscription` — active/inactive sub tied to a customer
    * `MyApp.Billing.Plan`         — Tier-0: a billing plan config row
    * `MyApp.Billing.Price`        — Tier-0: a price point for a plan
    * `MyApp.Billing.Invoice`      — a billing invoice (lines as jsonb)
    * `MyApp.Billing.Payment`      — a payment record (provider-mirror)
    * `MyApp.Billing.Usage`        — metered usage for a subscription
    * `MyApp.Billing.Entitlement`  — feature entitlement for a subscription
    * `MyApp.Billing.SubscriptionEvent` — the append-only movement ledger (ADR-017)
    * `MyApp.Billing.UsageEvent`   — the insert-only usage-capture ledger, written only
      by `Samen.Billing.Meter.record/3` (T163; ADR-051)

  ## Abbrevs (permanent, registry-checked)

  Each resource carries a permanent 3-letter abbrev. These are the framework's own (`priv/samen/reserved_abbrevs.json`), which a
  new app uses: `Customer` `bcu`, `Subscription` `bsb`, `Plan` `bpl`, `Price` `bpr`, `Invoice` `bin`, `Payment` `bpy`, `Usage` `bus`,
  `Entitlement` `ben`, `SubscriptionEvent` `mov`, `UsageEvent` `bux`, `DunningCase` `qat`. A host's own mount passes `abbrevs:`, each reserved in the
  registry for the host's module.
  """

  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Billing.Blueprint,
    # a table comes after those it refers to: the way back drops them in reverse
    resources: [
      customer: "bcu",
      plan: "bpl",
      price: "bpr",
      subscription: "bsb",
      invoice: "bin",
      payment: "bpy",
      usage: "bus",
      entitlement: "ben",
      # ADR-017: the append-only subscription-movement ledger.
      subscription_event: "mov",
      # ADR-051: the insert-only usage-capture ledger.
      usage_event: "bux"
    ],
    # step 15 brings it: a mount in a domain of the app does not have it
    added: [dunning_case: "qat"]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults ++ __samen_suite__().added_defaults)

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app) |> Macro.expand(__CALLER__)
    repo = Keyword.fetch!(opts, :repo) |> Macro.expand(__CALLER__)
    namespace = Keyword.fetch!(opts, :namespace) |> Macro.expand(__CALLER__)
    domain = __CALLER__.module

    # Resolve abbrevs to a plain %{atom => string} map AT EXPANSION TIME so each
    # blueprint call receives a LITERAL abbrev string (the base macro validates abbrevs
    # caller-side and requires a compile-time literal — do NOT pass an `abbrevs.foo` AST
    # expression into the blueprint).
    abbrevs = resolve_abbrevs(Keyword.get(opts, :abbrevs), __CALLER__)

    customer_mod = Module.concat(namespace, Customer)
    subscription_mod = Module.concat(namespace, Subscription)
    plan_mod = Module.concat(namespace, Plan)
    price_mod = Module.concat(namespace, Price)
    invoice_mod = Module.concat(namespace, Invoice)
    payment_mod = Module.concat(namespace, Payment)
    usage_mod = Module.concat(namespace, Usage)
    entitlement_mod = Module.concat(namespace, Entitlement)
    subscription_event_mod = Module.concat(namespace, SubscriptionEvent)
    usage_event_mod = Module.concat(namespace, UsageEvent)

    quote do
      require Samen.Scopes.Billing.Blueprint

      # Register the Billing resources in the host domain.
      resources do
        resource(unquote(customer_mod))
        resource(unquote(subscription_mod))
        resource(unquote(plan_mod))
        resource(unquote(price_mod))
        resource(unquote(invoice_mod))
        resource(unquote(payment_mod))
        resource(unquote(usage_mod))
        resource(unquote(entitlement_mod))
        resource(unquote(subscription_event_mod))
        resource(unquote(usage_event_mod))
      end

      # Materialize resource modules in the host namespace. Each is a normal Samen
      # resource; the blueprint threads the host's otp_app/repo/domain and the
      # resource's literal, registry-checked abbrev.
      Samen.Scopes.Billing.Blueprint.define_customer(
        unquote(customer_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.customer)
      )

      Samen.Scopes.Billing.Blueprint.define_subscription(
        unquote(subscription_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.subscription),
        unquote(customer_mod),
        unquote(plan_mod),
        unquote(subscription_event_mod),
        unquote(price_mod)
      )

      # WS-B / G7 (ADR-017): the append-only subscription-movement ledger (`mov`).
      Samen.Scopes.Billing.Blueprint.define_subscription_event(
        unquote(subscription_event_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.subscription_event)
      )

      Samen.Scopes.Billing.Blueprint.define_plan(
        unquote(plan_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.plan)
      )

      Samen.Scopes.Billing.Blueprint.define_price(
        unquote(price_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.price),
        unquote(plan_mod)
      )

      Samen.Scopes.Billing.Blueprint.define_invoice(
        unquote(invoice_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.invoice),
        unquote(customer_mod),
        unquote(subscription_mod)
      )

      Samen.Scopes.Billing.Blueprint.define_payment(
        unquote(payment_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.payment),
        unquote(invoice_mod),
        unquote(customer_mod)
      )

      Samen.Scopes.Billing.Blueprint.define_usage(
        unquote(usage_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.usage),
        unquote(subscription_mod)
      )

      # T163 (ADR-051): the insert-only usage-capture ledger, written only by
      # `Samen.Billing.Meter.record/3`.
      Samen.Scopes.Billing.Blueprint.define_usage_event(
        unquote(usage_event_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.usage_event)
      )

      Samen.Scopes.Billing.Blueprint.define_entitlement(
        unquote(entitlement_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.entitlement),
        unquote(subscription_mod),
        unquote(plan_mod)
      )
    end
  end

  # Resolve the abbrev override (an AST map literal or nil) to a plain
  # %{atom => string} map, merged over the defaults. Fail closed if a caller passes
  # a non-map or a non-string abbrev.
  defp resolve_abbrevs(nil, _caller), do: default_abbrevs()

  defp resolve_abbrevs({:%{}, _, pairs}, caller) do
    override =
      Map.new(pairs, fn {k, v} ->
        {Macro.expand(k, caller), Macro.expand(v, caller)}
      end)

    Map.merge(default_abbrevs(), override)
  end

  defp resolve_abbrevs(other, _caller) do
    raise ArgumentError,
          "use Samen.Scopes.Billing, abbrevs: must be a compile-time map literal " <>
            "(%{customer: \"abc\", ...}). Got: #{Macro.to_string(other)}"
  end
end
