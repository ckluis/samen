# ADR-055 — One framework-owned, versioned schema

- **Status:** **Accepted (2026-11-30); step 1 BUILT** (the kernel tables a generated app needs). Later steps (the substrate
  tables, then the suite tables, then deleting the hosts' copied migrations) are not built.
- **Date:** 2026-11-30
- **Amends:** ADR-004 (migrations are no longer only copied templates) and ADR-005 (the operator-plane body modules now
  also feed the framework schema).
- **Governs:** `Samen.Schema` (`samen_core/lib/samen/schema.ex`), `Samen.Schema.Component`, `Samen.Schema.Step`,
  `Samen.Schema.V01`, `Samen.Schema.Introspect`, `Samen.Schema.Diff`, `Samen.Schema.Adopt`, `Samen.Schema.Snapshot`,
  `Samen.Schema.TableCoverage`, `samen_core/priv/samen/schema/v01.json`, the generated `20260705120000_samen_kernel.exs`.

---

## 1. Decision

The framework owns one versioned schema. It is ONE component, id `samen`, with ONE version line, in
`Samen.Schema` (`use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01]`). An app's database records the version
it is at in `samen_schema_version`, and the app owns one short **delegate migration** per version that calls the framework:

    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :my_app, repo: MyApp.Repo)

A step is an Elixir module (`Samen.Schema.Step`: `up/1`, `down/1`, `tables/0`, `meta/0`). It queues `Ecto.Migration` commands, so
its DDL runs inside the delegate migration's DDL transaction. Where a table's DDL already has a framework body module
(`Samen.OperatorPlane.Migration`, `Samen.Webhook.EventMigration`, `Samen.Delivery.DeliverabilityMigration`) the step calls it;
the DDL that was copied into host migrations (suspension flag, break-glass ledgers, impersonation sessions, the query ledger)
now has a framework module too (`Samen.BreakGlass.Migration`, `Samen.Impersonation.Migration`,
`Samen.Aggregate.QueryLedgerMigration`, `Samen.OperatorPlane.Migration.create_operator_suspension/0`). There is no second
copy of any DDL that has a framework module.

Why one component and one line: every suite is mounted in every app, so a per-mount version would carry nothing a single
number does not. The version table therefore has no mount column.

## 2. The version table

    samen_schema_version (
      sch_component  text        NOT NULL,   -- 'samen'
      sch_version    integer     NOT NULL CHECK (sch_version >= 0),
      sch_release    text        NOT NULL,   -- the samen_core release that wrote it
      sch_updated_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (sch_component))

The abbrev is `sch` (reserved through the allocator for `Samen.Schema.Version`); `ssv` is already owned by a samen_core test
fixture, and abbrevs are permanent. Step V01 creates the table. **The stamp is queued in the same migration as the DDL it
records**, so it commits or rolls back with it: a database never says "version n" about a schema that is not at n. A delegate
that disables the DDL transaction is refused. The component always queries the repo the migration runs against (the
`:repo` option only names the app's repo for the role lookup), so `mix samen.verify.migrations` can run a delegate on a scratch
repo.

## 3. The adoption rule

A database built by the old copied migrations must be taken over, not recreated. Each step groups the tables one body module
creates together and applies `Samen.Schema.Adopt.ensure/3` to the group:

| the group's tables | result |
|---|---|
| none exist | the step creates them (with their catalog rows) |
| all exist and equal the committed snapshot (`priv/samen/schema/v01.json`) | nothing is changed; the version is stamped |
| all exist and differ | `Samen.Schema.AdoptionError`: the migration's transaction rolls back, nothing is changed or stamped, and the message lists every difference |
| only some exist | the same error, naming the absent tables |

The snapshot is `Samen.Schema.Introspect` data (columns with type, precision, nullability and default; index, constraint and
trigger definitions; the trigger function's hash; the table's grants, with the app's role written `$app_role`). `Diff` compares
two of them. `Samen.Schema.KernelV01Test` proves the file equals what V01 builds; the adoption tests run the delegate against
databases built by the migrations of demo, driftwood, pawchart, the samen_web test host and the samen_core test host.

What that proof found: demo and driftwood deployed `aqb_query_ledger` as raw SQL (timestamptz columns with `now()` defaults,
index `aqb_query_ledger_cohort_idx`), and the samen_core test host as an Ecto-DSL variant (plain `timestamp`). The framework
definition follows the two real verticals, so a database built from them is adopted unchanged; the test host's variant is
refused, naming the differences, and has a test saying so.

Catalog rows (`tam_table`, `fld_field`) are written only for the tables a step creates. Adoption does not touch them.

## 4. Frozen steps

**A released step is never edited.** A change to the kernel schema is a new step, V02, whose delegate is a new migration. The
snapshot of a released version is never rewritten (`SAMEN_UPDATE_GOLDEN=1` rewrites it only while the step is unreleased). The
generated delegate pins its version, and `Samen.Gen.AppTest` fails when `Samen.Schema.current_version/0` moves past it, so adding
V02 forces the template to be revisited. V01 is unreleased: it was adjusted once, before any release, when the adoption proof
showed the query-ledger shape above.

## 5. Down policy

Expand steps (`meta/0`: `phase: :expand`) must be reversible. A step that is not (`:contract`, `:data`, `reversible: false`) is
never rolled back: `down` raises `Samen.Schema.Irreversible` naming the step, and point-in-time recovery is the control.
Rolling the component back to version 0 drops the framework tables and their rows, and needs `allow_data_loss: true`; the
generated delegate's `down` passes it because a rollback of that migration is that act.

## 6. Table coverage

`Samen.Schema.TableCoverage` scans `samen_core/lib` and `samen_web/lib` for every Ecto `schema "..."` and AshPostgres
`table("...")` and fails when a table is in no list: created by the `samen` component, a **substrate** table (still laid by
the app's own migrations), a **suite** table (listed by scope directory; "join the component in a later step"), or **optional**
with the behaviour when it is absent written beside it (today the AI plane). A list entry nothing defines also fails. A
table a framework module defines that no migration of a generated app creates can no longer be added unnoticed.

## 7. The audit writer

`Samen.AuditChain.Writer.write/2` used to land the `aud_event` row alone and return success when `aud_chain` was absent. The
chain is part of what an audited write promises (ADR-002: an event without its chain entry never exists), so a missing table
is now `{:error, :audit_chain_unavailable}` with nothing written, reported value-free through `Samen.Observability.Failure`
(`audit_chain_absent`). This is the same answer a failed existence probe already gave. The suspension check is unchanged: an
unreadable `osp_operator_suspension` still reads as "suspended", so every reveal is denied (fail closed).

## 8. What step 1 does not do

- The substrate tables (vault, reveal grants, erasure, catalog, `aud_event`, `tnt_*`, replay) and every suite table stay in the
  app's own migrations. The generator keeps their templates; the in-repo hosts keep their copied migrations (deleting them is
  a later step that relies on this adoption rule).
- There is no boot check yet that the database is at the version the code needs.
- There is no `mix samen.upgrade` yet; `docs/upgrade/from-v0.1.0.md` C11 is the manual step.

## 9. Consequences

- A generated app has every kernel table the framework code reads, from one delegate migration, and the flagship probe
  performs a real reveal and verifies the audit chain in its own database.
- An existing generated app adds one delegate migration; it creates what is missing and raises, listing differences, where a
  kernel table exists but differs.
- A new kernel table is a new step plus a snapshot, not a template per table in the generator and a copy in every host.
