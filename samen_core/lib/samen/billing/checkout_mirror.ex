defmodule Samen.Billing.CheckoutMirror do
  @moduledoc """
  The **checkout-activation mirror port** the `Samen.Billing.Checkout` reconciler (B2;
  T20) writes through (ADR-038 §3.1 `create_checkout_session` + §3.4 convergence model,
  the `:checkout_completed`/`:checkout_expired` branch).

  ## Why a separate port from `Samen.Billing.Mirror`

  `Samen.Billing.Mirror` converges a subscription that exists: update, upgrade and cancel. This port makes a new one, with its
  entitlements, from a completed checkout.

  A `:checkout_completed` event is the only thing that creates a subscription row, through this port. Every later event of the
  subscription changes that row through `Samen.Billing.Mirror`. `activate/2` never changes a row that exists, so the two do not
  write over each other. `Samen.Billing.PlatformMirror` implements both, for what organisations pay the app's own company.

  ## The contract

    * `subscription_exists?/2` — idempotency read: has THIS provider subscription id
      already been activated? (Done-criterion 2: "success delivered twice ⇒ ONE
      subscription".)
    * `activate/2` — create the Subscription + one Entitlement row per plan feature.
      MUST be idempotent by `provider_subscription_id` (a second call after an
      existing activation is a safe no-op — `{:ok, :duplicate}` — never a second row).

  ## Implementations

    * `Samen.Billing.FakeCheckoutMirror` — in-memory, ships in lib (test infra
      precedent). Proves `Samen.Billing.Checkout`'s routing/idempotency hermetically
      (no DB, no Ash resources) — mirrors the `Samen.Billing.FakeMirror` shape.
    * `Samen.Billing.AshCheckoutMirror` — the REAL, resource-module-agnostic impl.
      References ONLY Ash (already a `samen_core` dependency, not a vendor — INV-4
      concerns the billing vendor/HTTP deps, not the Ash framework itself) — never a vendor
      module. The host's concrete resource modules are resolved via the `ref` map
      (mirrors how `Samen.Billing.WebhookDispatch` resolves `:billing_provider` /
      `:billing_mirror` from host config).
  """

  @type ref :: term()

  @type activation_attrs :: %{
          required(:org_id) => String.t(),
          required(:snapshot) => map(),
          optional(:plan_id) => String.t() | nil,
          optional(:customer_ref) => String.t() | nil,
          optional(:event_id) => String.t()
        }

  @doc """
  Has a Subscription already been activated for this `provider_subscription_id`? The
  idempotency read (done-criterion 2) — checked BEFORE any authoritative re-fetch, so a
  replayed `:checkout_completed` short-circuits without a wasted provider round-trip.
  """
  @callback subscription_exists?(ref(), provider_subscription_id :: String.t()) ::
              {:ok, boolean()} | {:error, term()}

  @doc """
  Activate (create) a Subscription + its Entitlement rows from a completed checkout.
  `attrs.snapshot` is the AUTHORITATIVE subscription snapshot (the same shape
  `Samen.Billing.Provider.fetch_object/3` returns — never trust the raw webhook
  payload for state, ADR-038 §3.4(1)).

  MUST be idempotent by `snapshot.provider_subscription_id`: a second `activate/2` call
  for an already-activated subscription returns `{:ok, :duplicate}`, never a second row.
  """
  @callback activate(ref(), activation_attrs()) ::
              {:ok, map()} | {:ok, :duplicate} | {:error, term()}
end
