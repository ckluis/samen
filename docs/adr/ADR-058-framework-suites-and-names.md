# ADR-058 — The framework's suites use the tables the app already has

- **Status:** **Accepted (2026-12-23); the names BUILT.** The names map, the ownership rule, the former names and the recorded
  map are built and proven with a fixture suite. No scope of the framework is a suite yet: Approvals, Primitives and Identity
  follow, each with its own schema step.
- **Date:** 2026-12-23
- **Amends:** ADR-004 (a scope is a blueprint the host instantiates; a suite is instantiated once, by the framework), ADR-023 and
  ADR-006 (one owner per abbrev: the reserved and the adopted abbrev below are the two exceptions), ADR-055 §2 (the version
  table's `sch_names`).
- **Governs:** `Samen.Suite` (`samen_core/lib/samen/suite.ex`), `Samen.Suite.Names`, `Samen.Suite.Reserved`,
  `samen_core/priv/samen/reserved_abbrevs.json`, `Samen.AbbrevRegistry.authorize/2`, the names functions of
  `Samen.Schema.Version`, the `:names` refusal of `Samen.Schema.Status.check/2`.
- **Builds on:** ADR-001 (self-qualifying storage), ADR-055 (one versioned schema).

---

## 1. Context

A scope such as Identity is a blueprint. Each app instantiates it, so the resource modules (`MyApp.Operator.Org`), the abbrevs
(`doo`) and the migrations are the app's, and no two apps have the same table names. A **suite** is the same scope as a domain of
the framework: one module (`Samen.Scopes.Identity.Org`), one policy text, one schema step for every app. Apps that run today have
rows in tables under their own names.

## 2. Decision: keep the tables, record a map

**No table is renamed.** An app that has the tables says so in `config/config.exs`:

    config :samen_core, Samen.Scopes.Identity,
      adopted_from: MyApp.Operator,
      prefixes: [org: "doo", user: "dou", api_key: "dok", ...]

The framework's resources compile against those names. An app without the tables configures nothing and gets the suite's
declared abbrevs. Renaming was refused: it takes an exclusive lock on every table of the suite, needs the app stopped, makes a
return to the earlier release a second rename, and breaks every reader outside the app.

The cost is lasting: each older app keeps its own table names, a query written for one app does not run on another, and a
framework migration names a table by the resource's role, never by a literal.

`prefixes` names **every** resource of the suite. One that is missing stops the build, and the error prints the whole block with
the abbrevs the registry holds for the app's modules. A default is not assumed: the schema step would find no table under it
and create an empty one beside the app's rows.

## 3. Who may use an abbrev

The registry keeps one owner per abbrev, and its rows are not edited. Two cases let a framework resource use an abbrev whose
registered owner is another module; `Samen.AbbrevRegistry.authorize/2` decides, for the macro and for the verifier:

1. **Adopted.** The map gives this resource the abbrev, and the registry's owner is the module of the same name under
   `adopted_from`. A map cannot name the abbrev of an unrelated module.
2. **Reserved.** The app adopts nothing, and the abbrev is the resource's declared default. `reserved_abbrevs.json` holds these; it is
   generated from the declarations, and a test keeps it equal to them. Each is in the registry too, so the allocator hands
   none of them out. In an app that adopts the suite the reserved abbrev is refused, for the reason in section 2.

Only a module of the framework (`Samen.*`) may use either. An app's own module never takes an abbrev through a map.

## 4. The map is recorded, and the app checks it at the start

The names are compiled in, written in the config, and held by the tables. A stale build or a wrong prefix would read another
table or none, so the three are compared. The schema step that moves a suite writes the map into its component's row in
`samen_schema_version`:

    sch_names jsonb NOT NULL DEFAULT '{}'
    -- {"Samen.Scopes.Identity": {"adopted_from": "MyApp.Operator", "prefixes": {"org": "doo", ...}}}

- The step that records the first map adds the column. Step V01 and its `CREATE TABLE` are frozen, and a step for an empty column
  alone would cost every app a migration. A table without the column has recorded nothing.
- The table is shared. Another component (the managed key store of ADR-057 has its own) keeps its own row and its own version line,
  and neither reads nor writes the column. Either may be installed first.
- `down` removes the suite's entry, gives `tam_resource` its former value, and drops the column when no component has an entry.

`Samen.Schema.Status.check/2` compares the three after the version, for each suite the app lists in `:host_domains`. A
disagreement refuses the start, answers `/readyz` with a failure and shows in `mix samen.doctor --db`; the message gives both
values. `mix samen.schema.status` prints a line per suite. A suite the app does not list is not checked and does nothing.

## 5. Former names

Table names stay, so whatever stores a table name stays right. Module names change. `Samen.Suite.Names` is the one place that
knows which module replaced which: `current/1` and `resolve/1` answer the module a name means now, `names_of/1` every name a reader
has to match.

| Where a module name is stored | After the move |
|---|---|
| `tam_table.tam_resource` | rewritten by the step; it is derived data |
| search registrations (`resource_name`) | read under both names |
| workflows (`resource_key`), their queued events and pinned definitions | read under both names |
| embeddings (`aie_source_resource`) | read under both names; a new vector replaces the former one of the same field |
| approvals of a gated action (`kind`), and the kinds a host registers | read under both names |
| record references (`crm.person`) | no module name; the module they resolve to goes through the same place |
| old migrations (`catalog_sync`, the index helpers) | the former name resolves, so a fresh database can be built after the module is deleted |
| reveal requests and grants | shown as they were written |
| `aud_event.detail` | never touched: append-only history |

A test lists the text columns that may hold a module name. A new one fails it until its meaning after a move is decided.

## 6. Consequences

- A suite is inert until the app lists its domain, so an app can take a release and move later, one suite at a time.
- The old and the new module read the same tables, so the earlier release runs on the moved database.
- A change of the map needs a new build of `samen_core`. `config/runtime.exs` is too late.
- Not decided here: the schema steps of each suite, and the generator's templates.
