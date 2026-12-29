# ADR-055 — One framework-owned, versioned schema

- **Status:** **Accepted (2026-11-30); step 1 BUILT** (the kernel tables a generated app needs). Later steps (the substrate
  tables, then the suite tables, then deleting the hosts' copied migrations) are not built.
- **Date:** 2026-11-30
- **Amends:** ADR-004 (migrations are no longer only copied templates) and ADR-005 (the operator-plane body modules now
  also feed the framework schema).
- **Governs:** `Samen.Schema` (`samen_core/lib/samen/schema.ex`), `Samen.Schema.Component`, `Samen.Schema.Step`,
  `Samen.Schema.V01`, `Samen.Schema.Introspect`, `Samen.Schema.Diff`, `Samen.Schema.Adopt`, `Samen.Schema.Snapshot`,
  `Samen.Schema.Rollback`, `Samen.Schema.Status`, `Samen.Schema.TableCoverage`, `mix samen.schema.status`,
  `samen_core/priv/samen/schema/v01.json`, the generated `20260705120000_samen_kernel.exs`.

---

## 1. Decision

The framework owns one versioned schema. It is ONE component, id `samen`, with ONE version line, in
`Samen.Schema` (`use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01]`; later steps follow it in the list). An app's database records the version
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

**The one exception (ADR-057).** The tables of the managed key store are a component of their own, `samen_kms_store`, with its own
row in `samen_schema_version`. An app installs it when it chooses that store. A step of `samen` would give every app key tables it
does not use, and an empty key table beside a vault that holds data is a finding, not a normal state. Any other framework table
joins `samen`.

## 2. The version table

    samen_schema_version (
      sch_component  text        NOT NULL,   -- 'samen'
      sch_version    integer     NOT NULL CHECK (sch_version >= 0),
      sch_release    text        NOT NULL,   -- the samen_core release that wrote it
      sch_groups     jsonb       NOT NULL DEFAULT '{}',  -- per table group: "created" or "adopted" (section 5)
      sch_updated_at timestamptz NOT NULL DEFAULT now(),
      PRIMARY KEY (sch_component))

ADR-058 §4 adds one column, `sch_names`, written by the step that moves the first suite.

The abbrev is `sch` (reserved through the allocator for `Samen.Schema.Version`); `ssv` is already owned by a samen_core test
fixture, and abbrevs are permanent. Step V01 creates the table. **The stamp is queued in the same migration as the DDL it
records**, so it commits or rolls back with it: a database never says "version n" about a schema that is not at n. A delegate
that disables the DDL transaction is refused. The component always queries the repo the migration runs against (the
`:repo` option only names the app's repo for the role lookup), so `mix samen.verify.migrations` can run a delegate on a scratch
repo.

## 3. The adoption rule

A database built by the old copied migrations must be taken over, not recreated. Each step groups the tables one body module
creates together and applies `Samen.Schema.Adopt.ensure/4` to the group:

| the group's tables | result |
|---|---|
| none exist | the step creates them (with their catalog rows); the group is recorded `created` |
| all exist and equal the committed snapshot (`priv/samen/schema/v01.json`) | nothing is changed; the group is recorded `adopted`; the version is stamped |
| all exist and are one of the group's **known variants** | the variant's SQL runs in the migration's transaction, the group is introspected AGAIN and must equal the snapshot exactly, else the migration raises and nothing is stamped; recorded `adopted` |
| all exist and differ | `Samen.Schema.AdoptionError`: the migration's transaction rolls back, nothing is changed or stamped, and the message lists every difference |
| only some exist | the same error, naming the absent tables |

**What adoption compares.** Per table, `Samen.Schema.Introspect` reads: columns (type, precision, length, nullability,
default); index, constraint and trigger definitions (the schema qualifier removed); for each trigger whether it is **enabled**
and its function (name, language, result type and the body as trimmed, whitespace-collapsed, schema-qualifier-free lines, so a
function in another schema or indented differently is the same function, and a changed body is refused with the changed lines
printed, `-` the framework's and `+` the one found); the table's **persistence** (an UNLOGGED table is refused); **row-level
security** (enabled, forced, policies); and the **app role's privileges**, read as the fixed set SELECT, INSERT, UPDATE, DELETE,
TRUNCATE, REFERENCES and TRIGGER (a privilege a newer Postgres adds to owner defaults, such as MAINTAIN in Postgres 17, is not
part of a shape, so one snapshot serves every supported server). Adoption also refuses a table that carries a **rewrite rule**
(`pg_rules`): a rule can turn a write into nothing with no trigger or privilege to show for it. It ignores: comments, column
order, partition keys, the table's owner, and every grantee other than the app role.

**The grant rule.** The owner of a table (the migration role) and the app's Postgres role (`:aud_event_app_role`, else the
repo's `:username`) are separate things. Only the app role's privileges are compared, and only for being too many: holding a
privilege the framework withholds (UPDATE, DELETE and TRUNCATE on `aud_chain`) refuses adoption. The rule itself is also
asserted directly with `has_table_privilege`: the app role must not have those privileges by any route (its own entry, PUBLIC, a
role it is a member of). Every other grantee (the owner, a reporting role, PUBLIC) never causes a refusal and is **listed in
the adoption report** (`Samen.Schema.up/2` returns `{:ok, %{notes: [...]}}` and logs them; `mix samen.schema.status` prints
them). When the app role is the table's owner (directly or by membership in the owning role), or a superuser, adoption
proceeds, and the adoption report, a warning logged once at boot, `mix samen.doctor --db` and `mix samen.schema.status` say
plainly that the REVOKE cannot bind that role: an owner can grant itself the privileges back, a superuser needs no grant, and
either can remove the triggers. Only a role that is neither the owner nor a superuser is bound by the REVOKE and cannot remove
the triggers; the remedy is to run the app as one (upgrade guide C11, sub-step 7). No HTTP response carries the role.

**Known variants.** A variant is a historical shape a host really deployed: a fingerprint that must match EXACTLY the
differences from the snapshot (nothing more, nothing less) and the SQL that converges it. V01 declares two: the samen_core test
host's Ecto-DSL `aqb_query_ledger` (`timestamp` columns without defaults, a `varchar(255)` actor id, the index under Ecto's
name) and an `aud_chain` built before TRUNCATE was guarded. Row data survives a converge (`USING ... AT TIME ZONE 'UTC'`).
Anything that is not a known variant is refused. `mix samen.schema.status` is the dry run: per group "absent -> will create",
"matches -> will adopt", "known variant X -> will converge" with the changes listed, or "differs -> will refuse" with the
differences, plus the grant report; it exits non-zero when the migration would refuse.

`Samen.Schema.KernelV01Test` proves the snapshot equals what V01 builds; the adoption tests run the delegate against databases
built by the migrations of demo, driftwood, pawchart, the samen_web test host and the samen_core test host.

Catalog rows (`tam_table`, `fld_field`) are written only for the tables a step creates. Adoption does not touch them.

## 4. Frozen steps

**A released step is never edited.** A change to the kernel schema is a new step, V02, whose delegate is a new migration. The
snapshot of a released version is never rewritten (`SAMEN_UPDATE_GOLDEN=1` rewrites it only while the step is unreleased). The
generated delegate pins its version, and `Samen.Gen.AppTest` fails when `Samen.Schema.current_version/0` moves past it, so a new
step that every app needs forces the template to be revisited. V02 and V03 move suites (ADR-058 §7) and are needed only by an app that lists one. V09 makes the list of stopped addresses (ADR-014 §7) and adds the column for tokens written to the prompt cache to a table of model calls made without it (ADR-043 §3.2c); it is needed only by an app with a scope that writes to people or with the AI domain; the generated delegate names it, so a new app has the table before it adds one. V13 makes the table of fingerprints that a record is found by (ADR-046 §4.8); it is needed only by an app with a resource that has a `lookup`. V01 is unreleased: it was adjusted once, before any release, when the adoption proof
showed the shape demo and driftwood deployed for the query ledger (raw SQL, `timestamptz` columns with `now()` defaults, the
index `aqb_query_ledger_cohort_idx`), which the framework definition follows.

## 5. Down policy

Expand steps (`meta/0`: `phase: :expand`) must be reversible. A step that is not (`:contract`, `:data`, `reversible: false`) is
never rolled back: `down` raises `Samen.Schema.Irreversible` naming the step, and point-in-time recovery is the control. V11 is such a step: it removes the columns
of the earlier engines (ADR-061 D46). `mix samen.upgrade` writes the delegate over it with `use Samen.Migration, phase: :contract` and without a `down/0`.

**Created versus adopted.** The version row records, per table group, whether the component CREATED it or ADOPTED it
(`sch_groups`; one row per component, the record is a column of it, so it commits with the stamp). A rollback is the inverse of
what the migration did, no more:

- `down` drops only the groups recorded `created`. An adopted table belongs to the host, which built it with its own migration:
  it stays, with its rows, and the host's own older `down` still finds it. A group with no record is read as adopted.
- A created table that holds rows is refused (`Samen.Schema.RollbackRefused`, nothing changed) unless consent is given **when
  the rollback runs**: `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` in the environment of the process that runs it, named in the error.
  Consent is never read from the migration file; the `allow_data_loss:` option is gone and raises if passed.
- V09 does not ask: a list of stopped addresses with entries stays, whatever the consent, and the next `up` takes it over. It says who asked for no more emails, and a release before the step does not read it.
- A non-empty `aud_chain` is never dropped, with or without consent; the error says to restore from a backup.
- The emptiness check locks each table it inspects (`ACCESS EXCLUSIVE`, held to the end of the migration's transaction) and reads
  it with `row_security = off`, so no row arrives between the check and the drop and a policy that would hide rows from the
  rolling-back role makes the check fail instead of reading the table as empty. A consented drop logs the tables it removed with
  their rows.
- The version table loses only this component's row; the table itself is dropped when no other component's row remains.

## 6. Table coverage

`Samen.Schema.TableCoverage` scans `samen_core/lib` and `samen_web/lib` (documentation heredocs excluded) for every Ecto
`schema "..."`, every AshPostgres `table("...")`, every table named by a module attribute that the module interpolates into SQL
(`@table`, `@rollup_table`, or an attribute right after `FROM`, `JOIN`, `INTO`, `UPDATE` or `TABLE`), every table named as a
literal in SQL text (`FROM`, `JOIN`, `INTO` or `UPDATE` in capitals, followed by a name made of a 2 to 4 letter abbrev, an underscore
and the rest) and every Ecto string source (`from(r in "abc_thing")`). Postgres's own catalogs (`pg_*`) are not app tables. It
fails when a table is in no list: created by the `samen` component, a **substrate** table (still laid by the app's own migrations or
by the generator: the vault, reveal, erasure, catalog, `aud_event`, replay tables and Oban's `oban_jobs`), a **suite** table (listed
by scope directory; "join the component in a later step"), or **optional** with the behaviour when it is absent written beside it
(today the AI plane), or a **runtime** table the framework creates and drops itself within one operation. A list entry nothing
defines also fails. Those forms are exactly what it reads. The two rollups the operator revenue and analytics panes read by
default (`mrr_revenue_rollup`, `paf_product_event_rollup`) are V01 groups; the AI plane's `aie_embedding` and
`ai_agent_fold_source` are optional: no default generated-app path reads `aie_embedding` while no embedder is configured, and
`ai_agent_fold_source` is read only after a `to_regclass` check.

## 7. The audit writer

`Samen.AuditChain.Writer.write/2` used to land the `aud_event` row alone and return success when `aud_chain` was absent. The
chain is part of what an audited write promises (ADR-002: an event without its chain entry never exists), so a missing table
is now `{:error, :audit_chain_unavailable}` with nothing written, reported value-free through `Samen.Observability.Failure`
(`audit_chain_absent`, with the fix: `mix samen.schema.status`, then `mix ecto.migrate`). The chain is looked up in the current
schema, like every other kernel read. This is the same answer a failed existence probe already gave. The suspension check is unchanged: an
unreadable `osp_operator_suspension` still reads as "suspended", so every reveal is denied (fail closed).

## 8. Loud failure with a named fix

`Samen.Schema.Status.check/2` says whether the database is at the version this release needs (ok, not installed, behind, or
unreadable, which is never "ok"), and `describe/1` turns a refusal into one message: the component, the version the database has
and the version the code needs, `mix samen.schema.status` then `mix ecto.migrate`, and the upgrade-guide step. It is used by
`Status.checked/3`, which every generated application's `start/2` (and demo, driftwood, pawchart and the two test hosts) ends with:
an app whose database lacks the kernel schema **refuses to boot in every environment**, stopping its supervisor and raising
`Samen.Schema.NotReady`. No setting skips the check: `mix ecto.migrate`, the generated `Release.migrate`, `mix samen.schema.status`
and `mix samen.doctor` never start the application, so none of them reaches it. A database that does not answer at boot stops the
app the same way. `/readyz` gains a gating `schema` component whose 503 line carries the message; `mix samen.doctor --db` adds the
same row. The append-only limitation of the grant rule is logged once at boot and printed by `mix samen.doctor --db`; `/readyz`
never carries it.

## 9. What step 1 does not do

- The substrate tables (vault, reveal grants, erasure, catalog, `aud_event`, `tnt_*`, replay) and every suite table stay in the
  app's own migrations. The generator keeps their templates; the in-repo hosts keep their copied migrations (deleting them is
  a later step that relies on this adoption rule).
- An app that has no delegate yet adds the first one by step C11 of `docs/upgrade/from-v0.1.0.md`; a later version's delegate is written by
  `mix samen.upgrade --apply` (ADR-062 section 5).

## 10. Consequences

- A generated app has every kernel table the framework code reads, from one delegate migration, and the flagship probe
  performs a real reveal and verifies the audit chain in its own database.
- An existing generated app adds one delegate migration; it creates what is missing and raises, listing differences, where a
  kernel table exists but differs.
- A new kernel table is a new step plus a snapshot, not a template per table in the generator and a copy in every host.
