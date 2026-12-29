# samen_stripe

Stripe implementation of `Samen.Billing.Provider` (ADR-038 §3) — a first-party-but-separate
adapter package (ADR-038 §8.1). Path-deps on `samen_core` ONLY (never `samen_web`); owns its
own HTTP client dep (`req`, pinned per ADR-038 §8.2).

## What it does

`SamenStripe.Provider` calls Stripe's REST API through `SamenStripe.Transport`:

| Callback | At Stripe |
|---|---|
| `create_checkout_session/2`, `create_portal_session/2` | the hosted pages where an organization starts and manages its plan |
| `change_subscription/3`, `cancel_subscription/3` | another price, and the end of a subscription, at once or at the end of the period |
| `refund_invoice/3` | money back for a paid invoice, once for one key |
| `fetch_object/3` | a subscription, a customer or an invoice, as it is now |
| `report_usage/2` | metered usage as meter events (experimental) |
| `verify_and_parse_event/3` | checks the signature of a webhook event and reads it |
| `redact_payload/1` | keeps only the fields on a list before an event is stored |

Without `:secret_key` every call but the last answers `{:error, :not_configured}`. `{:error, :not_implemented}` answers an event while no `:webhook_secret` is set, and a
kind of object that `fetch_object/3` does not read. Nothing says `{:ok, _}` for work it did not do (ADR-014).

The tests use answers written by hand and need no account. **No call of this package was tried against a real Stripe account**, in test mode or live. A first run in test mode is
section 6 of [real-accounts.md](../docs/runbooks/real-accounts.md).

## Running the tests

Standalone, no other samen app required:

```
cd samen_stripe
mix deps.get
mix test
```

## Wiring

`samen_core` never references this package (INV-4). A host selects it via config:

```elixir
config :samen_core, :billing_provider, {SamenStripe.Provider, %{secret_key: "sk_...", webhook_secret: "whsec_..."}}
```

An app made with `mix samen.gen.app --billing stripe` has the keys, the webhook route and the plans set up.
