# ADR-058 — The framework's suites use the tables the app already has

- **Status:** **Accepted (2026-12-23); the names, the operator's fields, the suites Approvals, Primitives and Identity, and the generator BUILT.** The names map, the
  ownership rule, the former names and the recorded map are built. Approvals and Primitives are suites, moved by schema step V02
  (section 7), Identity by V03. Work, Calendar, Docs, Tags, Locations, Analytics and Views are suites too, moved by V06 (section 7.5); Crm, SalesOps, Marketing, Outreach and Mailbox
  by V07 (section 7.6); Automation, Chat and Cms by V08 (section 7.7). With Billing (V04) and Support (V05) every scope is a suite.
  demo, driftwood, pawchart and the test host of samen_web use them on the tables they had.
  A generated app has no module and no migration of its own for Approvals, Primitives and Identity (section 7.4).
- **Date:** 2026-12-23
- **Amends:** ADR-004 (a scope is a blueprint the host instantiates; a suite is instantiated once, by the framework), ADR-023 and
  ADR-006 (one owner per abbrev: the reserved and the adopted abbrev below are the two exceptions), ADR-055 §2 (the version
  table's `sch_names`).
- **Governs:** `Samen.Suite` (`samen_core/lib/samen/suite.ex`), `Samen.Suite.Names`, `Samen.Suite.Reserved`,
  `samen_core/priv/samen/reserved_abbrevs.json`, `Samen.AbbrevRegistry.authorize/2`, the names functions of
  `Samen.Schema.Version`, the `:names` and `:operator_fields` refusals of `Samen.Schema.Status.check/2`, `Samen.OperatorFields` and
  `config :samen_core, :operator_fields`, `mix samen.gen.operator_fields`, `Samen.Scopes.Approvals`, `Samen.Scopes.Primitives`,
  `Samen.Scopes.Identity`, `Samen.Scopes.{Work,Calendar,Docs,Tags,Locations,Analytics,Views}`, `Samen.Scopes.{Crm,SalesOps,Marketing,Outreach,Mailbox}`, `Samen.Scopes.{Automation,Chat,Cms}`, `Samen.Schema.V02`, `Samen.Schema.V03`, `Samen.Schema.V06`, `Samen.Schema.V07`, `Samen.Schema.V08`, `Samen.Schema.SuiteMove`, `config :samen_core, :schema_extras` and `:schema_index_row_limit`.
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

The same file lists the prefixes of the kernel's tables, and the allocator refuses an app all of these names (ADR-062).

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
| record references (`crm.person`) | no module name; the module they resolve to goes through the same place, and a moved resource keeps the key of its former module |
| a router's namespace (`samen_files_routes :files, MyApp.Primitives`) | not stored; `Samen.Web.Mount` answers the suite's resource |
| old migrations (`catalog_sync`, the index helpers) | the former name resolves, so a fresh database can be built after the module is deleted |
| reveal requests and grants | shown as they were written |
| `aud_event.detail` | never touched: append-only history |

A test lists the text columns that may hold a module name. A new one fails it until its meaning after a move is decided.

## 6. The operator's own fields

An app that uses the framework's resource instead of its own copy still needs fields of its own on it. Three ways were compared: a key
in the tenant's `custom` bag (no type of its own, no vault, and it belongs to the organisation, not to the operator), an own table
beside it (a join and a second policy in every reader), and a column of its own. **It is a column**, declared in config and compiled into
the resource (`Samen.OperatorFields`):

    config :samen_core, :operator_fields, %{
      "Samen.Scopes.Identity.Org" => [
        credit_limit: [type: :money, not_personal: "a commercial term"],
        tax_id: [type: :text, vault: :pii_tax_id]
      ]
    }

- **The name.** `credit_limit` is the attribute `x_credit_limit`, in the column `<abbrev>_x_credit_limit` (vaulted:
  `pii_<abbrev>_x_…`). No attribute of a resource itself may start with `x_`, so a later release never takes a name an operator uses.
- **Privacy is part of the declaration.** `vault:` or `not_personal: "<reason>"`; neither is a compile error. A vaulted field is a
  `pii_attribute`, so masking, export and erasure need no code for it. The reason is the text of the clearance two people sign;
  it does not replace the clearance.
- **The declaration says who writes it.** `written_by: :operator` is the default, `written_by: :tenant` opens the field to whoever the
  resource's policies let write the record. A tenant's own people update many resources, the organisation among them, so a term
  the operator sets (a credit limit) has to be closed without anybody thinking of it. A first policy of the resource
  (`Samen.Policy.OperatorFieldRefused`) refuses the whole write that sets such a field, unless it carries
  `context: %{samen_operator_write: true}` or runs with `authorize?: false`. The context is the caller's statement that it checked
  the operator's role; being on the operator plane is not enough. A resource without policies cannot have an operator's field.
- **Optional in the database, `required:` for people.** The column is nullable, because the framework inserts rows without knowing the
  field. `required: true` holds a person's form, the CSV import and an API key to it (`Samen.OperatorFields.Required`). It needs
  `written_by: :tenant`: a person cannot be asked for a value they may not write.
- **Shown on pages, `api: true` for the API.** The record screens, CSV, the CRM's company page and the page of a task show every field to whoever reads the
  record, masked per plane. The API serves one only with `api: true`, which adds it to the resource's `show_fields`; the
  payload, the help, the contract, MCP and webhooks all read that one list. Without it the attribute is not public, so no filter
  or sort of the API reaches it. The pages of a contact, a campaign, a workflow, a run, a conversation and an article of the knowledge base have the same section.
- **Not in the vault where an upsert writes.** The vault keeps a value under the record's id, which an upsert does not know before it wrote. The run of a
  workflow is written that way, so a vaulted field on it is a compile error; a clear one is taken.
- **Not on sign-in data.** A resource with a password, the digest of a token, or the counter of failed attempts takes none. The rule
  looks at the attributes, so it holds under any module name; it includes the invitation and the survey link, which hold a digest.
- **The column comes first.** `mix samen.gen.operator_fields` writes the migration with literal names. Migrate, then deploy: the
  check at the start (section 4) compares config, build and database, and names the field that is missing. A resource of another repo
  is not looked for in this database. `Samen.Schema.Diff` leaves a nullable operator column out of its comparison.
- **Removing** is a config change; the column stays until somebody drops it, which destroys the values.

## 7. How a schema step moves a suite

`Samen.Schema.SuiteMove` holds the rules, a step such as `Samen.Schema.V02` the tables of its suites.

- **By role.** The DDL, the indexes and the committed shape (`priv/samen/schema/v02.json`, `v03.json`) say `{file}_filename`; the app's abbrevs are put in
  when the step runs. A test fails on an abbrev written out in any of them.
- **Only what the app lists.** A step that no listed suite needs is not needed: `Samen.Schema.current_version/0` answers the version
  this app needs, so an app without the suites stays at version 1. A suite listed after its step ran is moved by another
  delegate of the same version; the database's record of names says which are done.
- **Equal, or lacking lookup indexes, or refused.** The one known variant is a subset of the lookup indexes: which of them an app has
  depends on the release that generated it. They are built in the migration's transaction, with a lock wait of five seconds. A
  table above a row limit is refused with the `CREATE INDEX CONCURRENTLY` to run first, and a unique index with the list of the
  rows that share its columns. The alternatives were to build concurrently (the step could then stop half way, and could not be
  one transaction with its stamp) and to remove duplicates (which one is right is the operator's knowledge).
- **What the app added** to such a table is refused until it is declared in `:schema_extras`, because an undeclared trigger or column can
  just as well be a mistake. A declaration covers only what no write of the framework can fail on.
- **A map without its tables is refused.** Creating them would start an empty table beside the rows the map speaks of.
- **Identity adds lookup indexes only.** A unique index is what makes a session, a key or an invitation belong to one row, so V03 never
  builds a missing one: it refuses the table, and the upgrade guide's steps C6 and C12 come first. Building it would make the step
  decide about duplicate credentials.
- **V03 also sets the database default of a file's status** to `'quarantined'`, the resource's own default, for an app that lists
  Primitives. It is a new step and not a change of V02, because a step that apps have run is not edited. Existing rows keep their
  status: a default speaks of new rows only.
- **`down`** takes the record and the former names back, keeps every adopted table with the indexes that were built, and drops a table
  the step created under the rules of ADR-055 §5.

### 7.1 A scope that leaves part of a domain behind

A generated app has Identity, Billing and Support in one domain, `MyApp.Operator`. When Identity moves, that domain stays listed with
the rest. A former domain the app still lists is itself (`Samen.Suite.Names.current/1`), its Identity resources are the suite's, and
a page or CSV route on it serves both (`Samen.Suite.Names.domains/1`). One function builds a resource's name from a namespace,
`Samen.Suite.Names.resource/2`; a test fails when another file builds the name of an Identity module.

### 7.2 The API of a suite

The blueprint says which of its resources have an API, and the app asks for it with `json_api: true` in the suite's config. An adopted
suite keeps the scope family of the former domain (`samen_api_family/0`), so the scopes stored in API keys keep their meaning; a new
app has the framework's name.

### 7.3 A suite the app had twice

Billing and Support exist twice in an older app that has an operator: once for the organisations and once for the app's own company. The second
set of tables goes into the first (`Samen.Schema.SuiteMerge`); the rows of the app's own company are those of its operator organisation.

- **One table for each record**, because two sets need two of every declaration, index and step, and because the organisation on the row
  already tells them apart.
- **In one transaction, with the app stopped.** Views under the former names would let the release before go on, at the price of a second
  step that takes them away and a period in which both must work. The step is minutes long at most, and the upgrade that brings it
  needs the app stopped for other reasons.
- **The rows keep their ids**, so the cells in the vault belong to them as before, and what the operator's records referred to stays right.
- **Refused when a row could not be told apart afterwards**: a row of another organisation in the operator's set, a row of the operator
  organisation in the other set, or a value both sets have where the table allows one. Whose row it is, is the operator's knowledge.
- **The database's record keeps the DDL of the tables that went**, so `down` makes them again as they were and gives them every row the
  operator organisation has by then, those written since included.
- **An API key keeps its scope.** A family is the name of one former domain, that of the set whose tables stayed. A scope with the name of the other opens what else goes by that name, and
  `Samen.Scope.ApiKeyReach` lists such keys with what they open. No key is given more or less by the move.

Billing is the first (`Samen.Schema.V04`). What it needed beside the move:

- **Whom a customer of the operator stands for is a column**, `account_org_id`, on the framework's customer. The operator's customers named their organisation in a custom field, whose
  definition belongs to one table and one organisation; the field that access depends on should not. It is not public, so no form, import or API of an organisation sets it. The
  step fills it from the custom field of the operator's rows, leaves a value that names no organisation where it was, and `down` puts all back.
- **Its index is not unique.** Two customers can stand for one organisation: one entered by hand, one made by a checkout. The reads look at the subscriptions of both, and take a live one before the newest.
- **A foreign key is why the order of the resources matters**: the way back drops the tables a new app got in the reverse order.
- **What reads a table without asking whose rows they are** changes meaning. In the framework every read of Billing is scoped by organisation; the revenue rollup of an app is the app's SQL, and gets
  the operator organisation as a condition.

Support is the second (`Samen.Schema.V05`), and needed less, because each of its reads was scoped by organisation already:

- **A ticket of the operator's desk stays the operator's.** An organisation filed it, and `requester_org_id` in its custom bag says which; it reads its own desk only, as before.
- **The scan of the deadlines runs once.** It had to be told which ticket table to read, once for each mount. The suite's table is known, so the worker needs no config, and an abbrev of a former set in
  a job or in the config means the suite's.
- **A record can be filed under two keys.** Rows that point to a record by key and id, such as tags, hold the key of the mount they were written for: `support.ticket` or `operator.ticket`. They are not
  rewritten. A new row gets the key of the set whose tables stayed, and a reader asks for all of them (`Samen.ObjectKey.same/1`).
- **An index that a resource declares and a set lacks** is built after its values were compared, when it is unique: a chat must not have two tickets.

### 7.4 A generated app

`mix samen.gen.app` lists the five suites in the config (a headless app: Approvals and Billing) and writes one delegate migration at the
newest version. It writes no names map: a new app has the reserved abbrevs. It has no module, no abbrev and no migration of its own for
any of them, and its router names the suites: `Samen.Scopes.Identity` for sign-in, settings and the operator workspace, `Samen.Scopes.Primitives`
for notifications, files and flags, `Samen.Scopes.Billing` for what an organisation pays.

- **The operator's records are the rows of the operator organisation**, in the same tables as those of the organisations, as after §7.3. A
  new app never has the second set.
- **The billing pages of an organisation are off.** The tables are there, because the operator workspace needs them; the pages are in the
  router and answer 404 until an app whose organisations bill customers of their own switches the suite on (ADR-059, D19).
- **One namespace serves a workspace that spans suites** (`Samen.Suite.Names.resource/2`): in a domain the app lists, a name it has no resource
  for is the resource of the listed suite that has one and that is not adopted. The domain's own resource comes first, and a namespace that is
  no listed domain answers for itself. The rule finds a resource by its name; it does not widen what a page or a CSV route on the domain
  serves (`Samen.Suite.Names.domains/1`). It also keeps an app generated earlier working, whose router names `MyApp.Operator`.

`mix samen.gen.resource`, `mix samen.gen.field` and `mix samen.gen.agent` name the Identity the app has
(`Samen.Gen.AppSource.identity/2`): the framework's when the config lists it, else the app's own mount.

### 7.5 Scopes that find each other

A CRM page lists tasks, a tag goes on any record, and the owner of a record must be a member. Each looks for a scope beside its own, and each
of the two may be the app's module or a suite. `Samen.Suite.Names.sibling/3` answers for all of them, in this order:

1. the module beside it: under the asking scope's own namespace, or, for an adopted suite, where its tables came from;
2. the suite that module moved into;
3. the suite the app lists and did not adopt, as a new app does.

A suite the app does not list is never found, so the framework's `Samen.Scopes.Work.Task` is not a task of an app without Work. A reference kept in a
row (`work.task`) resolves the same way (`resolve_key/2`), the app's own domains before the suites.

An app that lists a suite and still mounts the scope would have two modules for one table, and each caller would find the one it names. The check at
the start refuses it and names the module (section 4).

A resource that emits signals has its signal module in the suite (`signals/0` of the blueprint). `Ash.Signals` compiles one dispatch module for each,
and it must know the app's listeners, so the app compiles it and the libraries do not.

V06 adds lookup indexes only, like V03. The unique indexes of a tag's name, of a tag on a record and of a saved view's name are refused when missing:
which of two equal rows stays is the operator's knowledge.

### 7.6 Suites that refer to each other, and names that leave the app

A lead refers to the contact it became, and an enrollment to the contact it writes to. The suite says so (`linked:` of `Samen.Suite`), and its
blueprint names the role in the other suite (`{:crm, :person}`). The reference is a foreign key, so the check at the start and the schema step
refuse an app that lists SalesOps or Outreach without Crm. The step takes the suites in one order (Crm, SalesOps, Marketing, Outreach, Mailbox) and
goes back in the reverse; the tables of one suite are dropped in one statement, because they refer to each other. The compiler does not see the
other suite: the name is expanded and nothing of it is read, so a change in Crm does not compile Outreach again.

Some names leave the app: a job in the queue names the Marketing domain it sends for, an unsubscribe link is signed over that name, and the
scheduler of the sequences names its worker modules. As long as a suite is adopted, all of these keep the former name (`Samen.Suite.Names.stored/1`), and
the reader takes either (`mounted/2`). So the release before finishes what the new one queued, and a link stays valid for years. A new app has no
former name, and writes the framework's.

V07 adds lookup indexes on the organisation of a table, and nothing else.

### 7.7 A history that is a table, and an engine that finds its resources

The history of a page is a resource that the versioning makes (`Page.Version`), with a table and an abbrev of its own. It belongs to the suite
under the role `page_version`, and the versioning asks the suite's map for the abbrev before it asks the registry
(`Samen.Suite.Names.abbrev_of/1`). Its table is named after its source, so the step is told that name.

The history of the runs of a workflow refuses a change by a trigger. The trigger and its function are part of the step: a table without them is
refused, and a way back that drops the empty table drops the function too.

The engine of the workflows was told each of its resources in the config. It finds those of a listed suite by itself (`Samen.Automation.resource/2`);
a line that names the app's former module means the suite, and an app with a mount of its own goes on writing the lines. The scans of an adopted suite keep
the worker names of the app's own module, for the reason of section 7.6: a job either release queued runs in the other.

V08 adds lookup indexes, and nothing else.

### 7.8 Indexes for much data

V10 adds indexes to tables that another step made or took over: those that a page, a scan or a job reads by, measured on an organisation with 200,000 contacts. It names them by
role, as the other steps do, and has no table of its own, so it is pending for a suite the app lists later too. It builds an index inside the migration on a table of up to
`:schema_index_row_limit` rows, and refuses a larger one with the statement that builds it beside the running app.

### 7.9 A column that the framework needs on a suite's table

V12 gives `org` and `user` a `language`. It takes a column of that name that is there already when it is nullable text, records per role whether it made the column, and its way back drops
only what it made. It goes back to version 10 when version 11 was not applied by itself.

### 7.10 A table that a resource asks for

V13 makes `pii_lookup`, the fingerprints a vaulted value is found by (ADR-046 §4.8). An app needs it when one of its resources says `lookup` in its `pii` section, which Person of CRM and Customer of
Billing do. It goes back to version 12.

## 8. Consequences

- A suite is inert until the app lists its domain, so an app can take a release and move later, one suite at a time.
- The old and the new module read the same tables, so the earlier release runs on the moved database.
- A change of the map needs a new build of `samen_core`. `config/runtime.exs` is too late.
- A new app is shorter by what the suites were in it, and an upgrade of the framework reaches those parts without an edit in the app.
