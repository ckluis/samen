# ADR-051 — Usage-metering capture: an insert-only event ledger behind one chokepoint, with tallies derived from it and the reporter keyed end to end

- **Status:** **ACCEPTED (2026-09-25).** Drafted 2026-09-24 as issue #55; the operator took the
  recommended answer on all four decisions (§5: D1 (a), D2 (a), D3 caller `source_ref`, D4 yes).
- **Date:** 2026-09-24 (drafted) · 2026-09-25 (accepted)
- **Build status:** **P1 BUILT** in the change that lands this file: the `UsageEvent` ledger
  (`Samen.Scopes.Billing.Blueprint.define_usage_event/5`), `Samen.Billing.Meter.record/3` +
  `Samen.Billing.Meter.ChokepointGuard`, migrations in all four hosts that mount Billing
  (seven mounts), the `Samen.Gen.App` templates, red paths R1/R2/R3/R5
  (`demo/test/usage_event_ledger_test.exs`), sabotages **373–376**.
  **P2 BUILT** (2026-09-26): `Samen.Billing.UsageTally.rebuild/5` + its guard and the
  forward-only `:mark_reported` validation, `reported_quantity` + the tally identity on every
  `Usage` table, delta reporting in `Samen.Billing.UsageReporter` / the `UsageMirror` port
  (`demo/test/usage_tally_test.exs`, `samen_core/test/billing_usage_reporter_test.exs`),
  sabotages **377–380**. **§2.4 and §2.5 carry as-built corrections** — §2.5's drafted key
  scheme would have double-billed.
  **P3 BUILT** (2026-10-05): `Samen.Billing.Quota.within_limit?/4` + a nullable `metric` /
  `limit` on every `Entitlement` table (`demo/test/usage_quota_test.exs`), sabotage **381**
  (R6). **§2.6 carries an as-built note**: usage is summed from the ledger, not the tally.
  P4 is not built.
- **Task:** backlog **T163** (`_orch/plan/backlog.yaml:173`; OSS-scan shortlist item 3,
  `docs/research/oss-scan/capability-parse.md:117`; confirmed OPEN by mechanism in issue #33 and
  re-confirmed on `f8fcd79`: zero hits for `Billing.Meter` / `within_limit?` in `samen_core/lib`
  + `samen_core/test`, positive control `idempotency_key` hits `webhook.ex`,
  `webhook/delivery_worker.ex`, `usage_reporter.ex`). Closes the keyless samen-side half of G13
  usage rating. The reporting pipe (T25/T108) exists; **capture does not.**
- **Deciders:** the operator, on §5 D1–D4 (decided 2026-09-25).

---

## 1. Context — what exists, read on `f8fcd79`

**The Usage resource is a mutable tally, not a ledger.**
`Samen.Scopes.Billing.Blueprint.define_usage/6` (`samen_core/lib/samen/scopes/billing/blueprint.ex:636`)
documents itself as "one row per metric per billing window per subscription" and ships
`defaults([:read, :destroy, create: :*, update: :*])`. Any `:member` may update `quantity`. It
has no idempotency column and no uniqueness identity. A retried capture therefore **double-counts**,
and an update can silently rewrite history that has already been reported.

**The reporter is keyed on the tally row, not the event.**
`Samen.Billing.UsageReporter.idempotency_key/1` (`usage_reporter.ex:95`) is `"usage:" <> usage_record_id`.
That is sound against the *provider* for one row. It says nothing about whether the row's
`quantity` was captured once.

**The reporter's production mirror does not exist.**
`Samen.Billing.UsageMirror` (`usage_mirror.ex:30-37`) names the real Ash-backed impl a documented
GAP (T25-G1 → T106, operator-deferred as issue #6). Only `FakeUsageMirror` ships.
`UsageReportWorker` is an honest `:ok` no-op until a host wires `:billing_usage_mirror`.

**Entitlements are boolean, so there are no numeric limits to check against.**
`Samen.Billing.Entitlements` (`entitlements.ex`) answers "is this org entitled to
feature X" from `feature` / `granted` / `expires_at`. The T163 row's "`within_limit?` joining
tallies to typed numeric entitlement limits" assumes a column that does not exist
(`capability-parse.md` Part 5 carries the idea as the "F7-P2-2 typed limits" residue, unbuilt).

**Money is mirrored, never computed.**
`Samen.Billing.Mirror` (`mirror.ex:54`): `proration_amount_cents` is "MIRRORED from the provider,
never computed". The row's "honestly-labeled estimated spend receipts" would be the first local
price computation in samen.

**Blast radius.** The Billing scope is mounted, with its own migrations, by `demo`
(`20260706020000_add_billing_scope.exs`), `driftwood` (`…110000_mount_billing_support_scopes.exs`,
`…140000_mount_operator_scopes.exs`), `pawchart` (`20260709100000_pawchart_resources.exs`,
`20260807120000_mount_operator_scopes.exs`) and `samen_web` (`…130000_mount_billing_support_scopes.exs`,
`…140000_mount_operator_scopes.exs`), and emitted by `Samen.Gen.App` (`samen_core/lib/samen/gen/app.ex:170`,
`:542`). Any schema choice below lands in all of them.

## 2. Decision

1. **One chokepoint.** `Samen.Billing.Meter.record(org_id, event, opts)` is the only sanctioned
   write path for usage, in the same shape as `Samen.Files.upload/3` and `Delivery.Chokepoint`.
   A `Samen.Billing.Meter.ChokepointGuard` change refuses any other create, so a direct
   `Ash.create` on the ledger fails closed.
2. **An insert-only event ledger** (`<abbrev>_usage_event`, D1): `metric`, `quantity`,
   `occurred_at`, `subscription_id`, `idempotency_key`, with an identity on
   `(org_id, idempotency_key)`. The resource defines **no update and no destroy action at all**.
   A replay of the same event is a no-op that reports `{:ok, :duplicate}`, never a second row and
   never an error the caller must special-case.
   *As built:* the Meter upserts on the identity with **no fields to change**. That returns the
   existing row, and `record/3` tells a replay from a new event by the row id it assigned. A bare
   `ON CONFLICT DO NOTHING` returns no row, and catching a unique violation instead would abort
   the caller's enclosing transaction (Postgres 25P02). R1 pins the in-transaction case.
3. **The idempotency key is the caller's event identity** (D3). `record/3` requires
   `event.source_ref` (e.g. `"api_call:<request_id>"`, `"seat:<membership_id>:<period>"`). The
   stored key is the first 128 bits of `sha256(metric <> 0x00 <> source_ref)` stamped as an
   RFC 9562 **UUIDv8** (`Meter.idempotency_key/2`), so it is bounded, carries no free text, and
   is the same on every retry by construction. *As built, why a UUID:* the default-deny CDC
   classifier (`Samen.Cdc.Projection`) treats any string column as `:plaintext_pii` unless it
   carries a two-reviewer `non_pii!` clearance. A UUID column is a structural-safe bounded id, so
   the whole ledger mirrors token-blind with no clearance. `source_ref` is never stored. A missing `source_ref` is
   `{:error, :idempotency_ref_required}`, never a generated UUID (a random key is exactly the
   double-count this ADR exists to remove).
4. **Tallies are derived, never written.** The existing `Usage` row becomes the per-period tally,
   **rebuilt from the ledger** by a `Samen.Rollup` `source: :domain` spec (ADR-018: always the
   rebuild arm) at period rollover and on demand. Its generic `update: :*` is replaced by exactly
   two narrow actions: `:rebuild_tally` (Rollup only) and `:mark_reported` (the reporter's
   `reported_at` stamp, the one mutation `UsageMirror.mark_reported/3` needs).
   *As built (P2):* a dedicated `Samen.Billing.UsageTally.rebuild/5`, not a `Samen.Rollup` spec.
   `Samen.Rollup` is the erasure-governed rollup registry: a `:domain` spec must declare a
   subject column and a subject-delete hook for the destruction oracle, and usage has no
   subject. The rebuild sums the ledger over the half-open period `[start, end)` per metric
   and upserts that sum on the `(org, subscription, metric, period_start)` identity,
   REPLACING the quantity (R4: recompute, never increment). `:rebuild_tally` carries
   `Samen.Billing.UsageTally.Guard` (a direct write is refused). `:mark_reported` carries
   `Samen.Billing.UsageTally.ForwardOnly`, and the table bounds `0 <= reported_quantity <= quantity`.
   Events captured with no subscription are not tallied.
5. **The reporter's key goes end to end** (Part 5, T25/B8 annotation). A tally's report key
   becomes `sha256` over its period, metric, subscription and the sorted ledger keys it sums, so
   a rebuilt-but-unchanged tally re-reports under the **same** key and the provider dedups it,
   while a tally that genuinely grew gets a new one.
   *Corrected in P2 — the drafted scheme above would DOUBLE-BILL.* The provider's
   metered-usage call INCREMENTS (`samen_stripe` sends `"action" => "increment"`), so
   re-sending a grown tally's whole quantity under a new key bills the already-reported part
   again. As built: the tally carries `reported_quantity`. The reporter sends only the delta
   `quantity - reported_quantity`, under `"usage:<id>:<from>-<to>"`, so a retried delta keeps
   its key AND its quantity (a key never names two different amounts). On success,
   `mark_reported` moves `reported_quantity` to exactly the `to` that was SENT, not the tally's
   current quantity, so growth that lands mid-report goes out as the next delta instead of
   being dropped. A fully reported, unchanged tally is not sent at all. Because the ledger is
   insert-only, a tally never shrinks, so a delta is never negative. The `UsageMirror` port
   changes with it: `pending_record` gains `reported_quantity`, pending means
   `quantity > reported_quantity`, and `mark_reported/3` takes `[{id, to}]`.
   *Since the step to billing meters (ADR-038-A):* the call no longer increments. The whole total goes out, the provider bills the last one of the billing
   period, and the key names the total and the time it was counted. Pending, `reported_quantity` and `mark_reported/3` are as above.
6. **Quota is a read, never a lock.** `within_limit?/4` answers from the current tally plus the
   limit in D2. It never blocks capture: usage that happened is recorded, and over-limit is a
   policy decision for the caller. Fail-closed semantics apply only to the *check*: an
   unreadable limit is `{:error, _}`, never `{:ok, true}`.
   *As built (P3):* `Samen.Billing.Quota.within_limit?(org_id, metric, quantity, opts)` answers
   whether `used + quantity <= limit`. The limit is the nullable `limit` on the org's one active
   `Entitlement` row carrying that `metric` (D2 (a); `nil` = unlimited). The period is that
   row's subscription's `[current_period_start, current_period_end)`. **Usage is summed from the
   ledger, not read from the tally:** the tally is only rebuilt at rollover and on demand, so
   mid-period it can lag the ledger, and a lagging tally would let a quota under-count. The sum
   takes the subscription's events plus the org's unsubscribed ones (which no tally holds).
   Fail-closed errors: `:no_limit` (no row, so an absent limit is never treated as unlimited),
   `:ambiguous_limit` (several subscriptions limit the metric; `subscription_id:` picks one),
   and `:no_current_period` (no subscription, no period, or a period the mirror has not yet
   rolled over).

## 3. Red paths (each ships with a sabotage patch, next free number at build time)

| # | Guarantee | Red | Sabotage |
|---|---|---|---|
| R1 | A replayed event never double-counts | record the same `source_ref` twice → one ledger row, tally = 1× | drop the identity's `on_conflict: :nothing` → the second insert must error, or the dedup test flips |
| R2 | The chokepoint is the only write path | direct `Ash.create` on the ledger → refused | remove the guard change |
| R3 | The ledger is immutable | there is no update/destroy action; a raw `Ash.update` → `NoSuchAction` | re-add `update: :*` → the "no mutation surface" test flips |
| R4 | The tally is derived | mutate a ledger row out of band, rebuild → tally matches the ledger, not the stale value | make `:rebuild_tally` additive instead of recomputing. *As built:* the ledger has no mutation to observe, so the red is a late capture that must grow the tally on the next rebuild; sabotage 377 stops the upsert replacing `quantity` (the under-count twin of "additive"). 378 sends the whole tally instead of the delta; 379 lets `:mark_reported` go backwards; 380 admits a direct tally write |
| R5 | No generated key | `record/3` without `source_ref` → `{:error, :idempotency_ref_required}` | default `source_ref` to `Ecto.UUID.generate()` → R1's replay test double-counts |
| R6 | The limit check fails closed | an unreadable/absent limit row under D2 option (a) → `{:error, _}` | return `{:ok, true}` on the error arm |

Every red pairs with a positive control that must stay green under its sabotage (a distinct
`source_ref` is **not** deduped; a rebuilt, unchanged tally re-reports under the same key).

## 4. Phasing (one PR each, all off `main`, none stacked)

- **P1 — capture substrate:** ledger resource + `Meter.record/3` + guard + R1/R2/R3/R5, host
  migrations for demo/driftwood/pawchart/samen_web, `Samen.Gen.App` template. Depends on D1
  and D3 only.
- **P2 — derived tallies + end-to-end key:** the Rollup spec, the two narrow Usage actions,
  R4, reporter key switch. Depends on P1 and D4.
- **P3 — quota:** `within_limit?/4` + R6. Depends on D2.
- **P4 — tenant usage panel:** quantities only, unless D2's spend question resolves otherwise.
  samen_web, ≈0-LOC vertical mount.
  *Built (2026-10-05):* `Samen.Web.Billing.UsageLive` at `<billing path>/usage`, declared in
  `Router.__routes__(:billing)`, so every `samen_module_routes(:billing, ...)` host inherits it
  with no host change. It reads the derived tallies (`Samen.Web.Billing.Reads.usage/2`) and
  shows used and sent-to-provider quantities per metric and period. It shows no amount and
  links to the provider's invoices instead (D2). Read-only on both planes, non-PII.
  `samen_web/test/samen/web/usage_live_test.exs`; sabotage **382** (a local spend estimate).

## 5. Decisions (taken 2026-09-25: the recommended option on each)

- **D1 — New ledger table, or make `Usage` itself insert-only?**
  (a) **Recommended:** a new `usage_event` ledger, with `Usage` kept as the derived tally. Usage's
  documented grain is a period tally, and the reporter's `mark_reported` needs one mutation on it.
  (b) Make `Usage` insert-only with an idempotency column. That's one table fewer, but it breaks
  `mark_reported` and leaves nothing for the reporter to report except raw events. That is a
  provider-API change (many small usage records instead of one per period).
- **D2 — Where do numeric limits live, and is there a spend estimate at all?**
  (a) **Recommended:** a nullable integer `limit` + `metric` on `Entitlement` (`nil` = unlimited),
  mirrored from the provider's plan like every other entitlement field, and **no local spend
  estimate**: the panel shows quantities and the provider's own last invoice line, keeping
  `mirror.ex:54`'s doctrine intact.
  (b) A separate `Quota` resource, if limits should be settable independently of the plan.
  (c) Also ship the "estimated spend" line from the backlog row. This is the first local price
  computation in samen, and it would need its own ADR amendment to ADR-038.
- **D3 — Caller-provided `source_ref` (recommended), or a server-derived key** from
  `(org, metric, occurred_at truncated to a window)`? The derived key can't tell two real events
  in the same window apart, so it under-counts. That's the opposite failure, but still a wrong bill.
- **D4 — Ship P1–P3 before issue #6 (the real `UsageMirror`)?** **Recommended: yes.** Capture and
  quota are useful on their own (a quota needs no provider). The reporter remains the honest no-op
  it is today until #6 lands, and the P2 key switch is proven against `FakeUsageMirror`, the same
  way T25 was.

## 6. Out of scope

Local rating and proration (mirror doctrine, `mirror.ex:54`). AI-spend metering (T169 is
`blocked_by` T163 and must reuse this ledger's shape, per the backlog row, but it is not built
here). Erasure: usage rows carry no PII and no subject column. They are org-scoped and go with
the org, so no `Samen.Rollup.erase_subject/3` arm is needed. If D1(a)'s ledger ever gains a
per-user dimension, that changes and this line must be revisited.
