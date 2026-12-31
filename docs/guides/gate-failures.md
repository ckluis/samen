# Gate-Failure Index

*Error message → which verifier fired → what it means → the fix* (WS-D D9 / AC-G10-4), for
every `samen.verify.*` verifier plus the gate's drift check. Every quoted error string below
is lifted from the verifier's source, and `samen_core/test/doc_recipes_test.exs` asserts (a)
every `samen_core/lib/mix/tasks/samen.verify.*.ex` task has an entry here and (b) each
quoted load-bearing string still exists in the cited source — the index cannot drift from
what the gate actually prints.

**The shared failure shape.** Every verifier except `metric_labels`, `erasure_completeness` and `oban_queues` (each prints its own shape; see its entry) reports through
`Samen.Verifier.halt_if_violations/2` (`samen_core/lib/samen/verifier.ex`) and exit
non-zero via `:erlang.halt(1)`:

```text
FAIL: <task name> found N violation(s):
  • <violation>
```

On success each prints `<task name>: OK — no violations found.` Step numbers below are the
generated app's <!--count:gate_steps_app-->18<!--/count-->-step `ci.sh` (emitted by `mix samen.gen.app`; the `--api` variant has <!--count:gate_steps_app_api-->19<!--/count-->); Driftwood's
<!--count:gate_steps_driftwood-->20<!--/count-->-step and PawChart's <!--count:gate_steps_pawchart-->17<!--/count-->-step gates run the same tiers in the same order. There are <!--count:verifiers-->42<!--/count--> `samen.verify.*` tasks in
total; each has an entry below (`doc_recipes_test.exs` enforces it).

---

## Step 1b — `schema.dict.json` drift check

**Error** (from the emitted `ci.sh`, `samen_core/lib/samen/gen/templates.ex`):

```text
FAILED: schema.dict.json is stale — run 'mix samen.catalog.dump --output schema.dict.json' and commit.
```

**Meaning:** the committed schema dictionary no longer matches what `mix samen.catalog.dump`
regenerates from the live catalog — you changed a resource/migration without re-baselining.
**Fix:**

```bash
mix samen.catalog.dump --output schema.dict.json
```

and commit the result. (If you did NOT intend a schema change, the diff printed under the
failure shows what drifted — revert that instead.)

---

## Step 2 — `mix samen.verify.catalog_parity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.catalog_parity.ex`):

```text
uncatalogued column: <table>.<column>
orphan fld_field row: <table>.<column>
ghost table: <table> (resource <Module> not in tam_table)
hand-made table: <table> is in the database, but no resource declares it, ...
config :uncatalogued_tables names "<table>" without a reason — ...
money in a small column: <table> (<columns>) ends at 21.4 million dollars. ...
```

**Meaning:** the physical DB and the `tam_table`/`fld_field` catalog disagree — a migration
created a table/column without `catalog_sync`, or a catalog row outlived its DDL.
**Fix:** every migration must `use Samen.Migration`, end `up/0` with
`catalog_sync(@resources)` and start `down/0` with `catalog_sync_down(@resources)` — the
catalog writes ride the same transaction as the DDL (scope-authoring guide §8). For an
orphan row, remove it via the migration's down/`catalog_sync` pair, not by hand-editing.
A hand-made table is one a plain `create table` made: no check sees what its columns hold and no erasure reaches them. Make it
with `mix samen.gen.resource`, or drop it. A table that must stay outside (another library's, an import buffer) takes a written
reason, `config :samen_core, :uncatalogued_tables, %{"<table>" => "why"}`; the gate prints it, and fails once it excuses nothing.
Money in a small column is an `INTEGER` whose name ends in `_cents`. Make it `:bigint` in the migration that adds it, or put the printed `ALTER TABLE` into a new one.
The attribute stays `:integer`.

---

## Step 3 — `mix samen.verify.prefixes`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.prefixes.ex`):

```text
unprefixed column: <table>.<column> [expected prefix: <abbrev>_, resource: <Module>]
unprefixed fld_field row: <table>.<column> [expected prefix: <abbrev>_]
```

**Meaning:** a physical column (or its catalog row) does not carry the resource's reserved
3-letter abbrev prefix — the global column-naming invariant that makes every storage name
self-identifying.
**Fix:** name the column `<abbrev>_<name>` in the migration (scalar vault fields:
`pii_<abbrev>_<name>`). The abbrev is the one reserved for this resource in the app's abbrev
registry; `mix samen.gen.resource` gets this right by
construction.

**Error:** `abbrev not in the app's registry: dbs of dbs_broker_summary [resource: …, file: …]`
**Meaning:** a table of the database uses an abbrev that the app's abbrev registry does not hold for it,
so another resource could take it.
**Fix:** bring a lost row back from the history of the file. A table without a resource, such as a rollup, has no row
yet: the message has the `mix samen.abbrev.reserve` command.

---

## Step 4 — `mix samen.verify.pii_reads`

**Errors** (`samen_core/lib/samen/pii_reads/harness.ex`):

```text
PII LEAK  <file>:<line>  <sink>(...) <- :<pii_field>  [outside :reveal, <Module>]
PARSE ERR <file>:<line>  <message>
```

and the fail-closed refusal (`samen_core/lib/mix/tasks/samen.verify.pii_reads.ex`):

```text
FAIL: samen.verify.pii_reads refusing to run against an EMPTY PII registry (0 PII attributes discovered).
```

**Meaning:** source code passes a PII-declared attribute to a sink call (`Logger`,
telemetry, inspect-into-string, …) outside a declared `:reveal` action — a plaintext leak
path. `LAUNDERED …` lines are advisories only (never fail). The empty-registry refusal
means no PII resources were discovered at all — a vacuous check would pass every leak, so it
refuses instead of printing a misleading OK.
**Fix:** route the value through the resource's declared `reveal` action (under a grant), or
stop sinking it — log the bounded ID/token, not the field. For the refusal: configure
`ash_domains` so your PII resources are discoverable.

---

## Step 5 — `mix samen.verify.pii_classify`

**Error** (`samen_core/lib/samen/pii_classify.ex`):

```text
likely-PII column: <table>.<column> (<Module>, logical :<name>, type: :string) — <reasons>
```

**Meaning:** a NEW column (absent from the committed `schema.dict.json` baseline) is
plain-typed but its logical name matches the PII heuristic token-list
(email/ssn/dob/phone/name-ish/…) — you probably forgot the `pii do` vault declaration.
A clear-text or date column with an identifier's name (`email`, `phone`, `address`, `ssn`, `dob`, …) fails even when it is in
the baseline: `schema.dict.json` is regenerated with every schema change, so being in it is no review. A registered blind index
(`email_bidx`) is not such a name.
**Fix:** either vault it (cookbook Recipe 5: `pii_attribute` + `pii_<abbrev>_` column) or,
if it is genuinely not PII, register a reviewed `non_pii!` exemption (`Samen.NonPii.register/1`, two different people) in
your app's CI bootstrap script, which `ci.sh` runs first. Then re-baseline with `mix samen.catalog.dump`.

---

## Step 6 — `mix samen.verify.no_plaintext_pii`

**Errors** — violations print as `[<tier>] <subject> — <detail>` per surface tier
(`domain_rows`, `aud_event`, `audit_chain`, `trace_sink`, `oban_jobs`, `rollup`, `catalog`,
`log_telemetry`, `vault_declarations`; `samen_core/lib/samen/no_plaintext_pii/tier.ex`),
e.g. a domain row holding plaintext where a `vt_*` token must be. Registered exemptions
print as `[<tier>] EXEMPT (non_pii!): …` and do not fail. Mode misuse fails with
(`samen_core/lib/mix/tasks/samen.verify.no_plaintext_pii.ex`):

```text
samen.verify.no_plaintext_pii post-shred mode requires `--tiers all` (got ...).
```

**Meaning:** the at-rest oracle found plaintext PII on a surface that must carry only
tokens/bounded values — a write bypassed the `Samen.Vault.Change` chokepoint (raw SQL, a
seed not going through `Samen.Factory`, an un-vaulted 🔒 field). A tier that cannot
introspect its surface reports a violation too (never a silent pass).
**Fix:** write through the resource action path (the vault chokepoint) — for seeds, use the
`Samen.Factory.create!/3` idiom the generated `Seeds` module uses. If the flagged column is
truly non-PII, register `non_pii!` (exempt-but-listed). In post-shred (game-day) mode,
always pass `--tiers all` — a partial post-shred scan is not supported, fail-closed.

---

## Step 7 — `mix samen.verify.migrations`

**Errors** (`samen_core/lib/samen/migration/down_check.ex`):

```text
<Module> (v<version>): down/0 FAILED — <exception>. Every :expand migration must ship a tested, reversible down/0 (doc §runs 2b).
<Module> (v<version>): rolling down to v<n-1> did not roll back this expand (rolled ...) — check migration ordering / down/0.
<Module> (v<version>): re-apply after down did not re-run this migration (re-applied ...) — down/0 is not a clean round trip.
```

plus config failures: `migrations path does not exist: <path>` and
`no repo: pass --repo or set config :samen_core, :verify_repo`.
**Meaning:** an `:expand`-phase migration's `down/0` is missing, raises, or is not a clean
down→up round trip when exercised in a throwaway scratch DB (`<db>_downcheck_<rand>`).
`:contract`-phase migrations are covered by PITR, not `down/0`, and are skipped.
**Fix:** write the real reverse DDL in `down/0` (including `catalog_sync_down`), and keep
expand migrations additive so the reverse is possible. Never mark an expand migration
`:contract` just to dodge the check.

**`--min-expand` floor (OPT-IN, per-gate):**

```text
--min-expand <N> declared but found only <count> :expand migration(s) under <path> (observed <count>, floor <N>).
```

**Meaning:** the gate declared `mix samen.verify.migrations --min-expand N` and the
discovered `:expand`-phase migration count fell below `N` — e.g. an app's one known expand
migration lost its `phase: :expand` tag (the tag makes it disappear from discovery, not
just from the down/0 exercise). This is OPT-IN: a gate that passes no `--min-expand` keeps
today's behaviour byte-for-byte, including a count of 0 staying green.
**Fix:** restore the `phase: :expand` tag on the migration that should carry it, or lower
the declared floor if the app's expand-migration count has legitimately changed.

---

## Step 8 — `mix samen.verify.sink_schema`

**Errors** (`samen_core/lib/samen/wide_event/schema.ex`):

```text
field :<name> is typed :string — a FORBIDDEN (name-carrier) type. Wide-event/span fields must be one of [...] (bounded ID / token / enum / number). ...
enum field :<name> declares no closed `allowed:` set. ...
```

**Meaning:** the wide-event/span sink schema declares a field that could carry laundered
plaintext PII into the trace sink — a `:string`/`:binary`/`:map` name-carrier, or an enum
without a closed `allowed:` set.
**Fix:** retype the field as a bounded ID, token, closed enum or number; if you need a
label, make it a closed `allowed: [...]` enum. Free text never enters the sink schema.

### Step 8 (same step) — `mix samen.verify.replay_schema`

**Errors** (`samen_core/lib/samen/replay/frame_schema.ex`):

```text
payload <kind>: field :<name> is typed :string — a FORBIDDEN (name-carrier) type. Replay frame fields must be one of [...]. ...
<where>: enum field :<name> declares no closed `allowed:` set.
<where>: :keep_listed field :<name> must declare max_length: 1..200 ...
```

**Meaning:** the session-replay frame schema (ADR-052 §2.2) declares a field that could
carry tenant plaintext into the replay tables — a free-string/map name-carrier, an open enum
outside the reserved fields, or an unbounded keep-listed text field.
**Fix:** retype the field as an opaque id, a closed enum, a number, a timestamp, a sanitized
`:tree` or a `:shape`; the only text type is `:keep_listed` with a bounded `max_length`. A
view that wants a string kept declares the ASSIGN on its keep-list (`use Samen.Replay,
keep_assigns: [...]`) — it never widens the schema.

### Step 8 (same step) — `mix samen.verify.signals_no_pii`

**Errors** (`samen_core/lib/samen/signals/no_pii.ex`):

```text
<SignalModule> :<signal> argument :<name> — type <Type> classifies :pii; a signal argument must be a bounded non-PII type ...
<Resource> action :<action> emits <SignalModule> :<signal> — signal field :<field> is taken from the PII attribute :<attr>; ...
discovered ZERO resources — cannot check their signals. ...
```

**Meaning:** an `Ash.Signals` signal could carry PII (issue #96 D2). A listener may run in
a job (`AshOban.Signals`), which writes the signal's arguments into `oban_jobs.args`, and
the emitter cannot know which delivery its listeners use. So every signal argument must be
a type `Samen.Pii.Classification` calls `:non_pii`. Unknown types count as PII, so a free
`:string` fails. Separately, no `emit` may fill a signal field from a declared
`pii_attribute`, by the same name or through `fields:`. "ZERO resources" means the host's
`:ash_domains` is mis-keyed.
**Fix:** carry the record's id and let the listener read what it needs on its own plane,
which keeps the masking rules in force. A label belongs in a closed enum (an `:atom` with
`one_of:`), never a string. A type that is genuinely not PII goes through the reviewed
two-party type clearance (ADR-034); this check has no allow-list of its own.

---

## Step 9 — `mix samen.verify.metric_labels`

**Error** (`samen_core/lib/mix/tasks/samen.verify.metric_labels.ex` — its own format, not
the shared shape):

```text
[label-lint] FAIL:
  - <Module>: "<metric.name>" uses forbidden tag :org_id
Raw org_id/actor_id/subject_id labels cause unbounded Prometheus cardinality.
Use bounded labels: action, route, result, tenant_tier.
** (Mix) label-lint: forbidden metric tags found — exit 1
```

**Meaning:** a telemetry metric declares a raw per-entity tag (`org_id` / `actor_id` /
`subject_id`) — unbounded Prometheus label cardinality.
**Fix:** drop the tag or replace it with a bounded one (`action`, `route`, `result`,
`tenant_tier`). Per-org analysis belongs in the analytics tier, not metric labels.

---

## Step 9b — `mix samen.verify.oban_queues`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.oban_queues.ex`):

```text
[oban-queue-parity] FAIL: queues enqueued to but NOT configured:
  - :webhooks_in <- Samen.Webhook.IngestWorker
Jobs on an unconfigured queue sit `available` FOREVER — no error, no retry, no DLQ.
Register the queue in Samen.Jobs.default_queue_config/0 (the single source of truth).
** (Mix) oban-queue-parity: unconfigured worker queues — exit 1

[oban-queue-parity] FAIL: discovered ZERO Oban workers.
A parity check that discovers nothing verifies nothing — this is a FAILURE, not a pass.
** (Mix) oban-queue-parity: empty discovery — exit 1
```

**Meaning:** a compiled `Oban.Worker` (hand-written, or one of the worker/scheduler
modules AshOban generates per `trigger`) enqueues to a queue that has no producer in
this app's resolved runtime Oban config. This never surfaces at runtime: `Oban.insert`
returns `{:ok, job}`, the row sits at `state = 'available'` forever, nothing claims it,
and the DLQ stays empty because nothing was ever attempted — so the enqueuing surface
(a webhook ingress answering 200, an operator "replay" button) reports success while the
work silently never happens.

**Fix:** add the queue to `Samen.Jobs.default_queue_config/0` — the single source of
truth. Do NOT add it to a host's `config :samen_core, Oban` `queues:` list: hosts derive
the taxonomy at boot through `Samen.Jobs.install_defaults/1`, and hand-maintained
per-host lists are what caused the drift this gate exists to prevent. A host may list a
queue ONLY to retune its limit (host limits win; omissions are backfilled).

The empty-discovery variant means the `Oban.Worker` introspection itself broke (e.g. a
dependency stopped emitting real worker modules). It fails closed on purpose: containment
over an empty set is trivially true, so a green line there would verify nothing.

---

## Step 13b — `mix samen.verify.erasure_completeness`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.erasure_completeness.ex`):

```text
[erasure-completeness] FAIL: out-of-envelope residues with NO erasure arm:
  - UNREGISTERED derived-linkable column <table>.<col>_bidx (...): a `_bidx`-shaped blind index that is NOT in Samen.DerivedLinkable ...
  - UNREACHED derived-linkable column <table>.email_bidx (...): registered ... but NO :blind_index_erasure_specs entry covers it ...
  - UNREACHED storage_key blob on <resource> (...): NO :file_erasure_specs entry names this file_module ...
** (Mix) erasure-completeness: unreached residues — exit 1

[erasure-completeness] FAIL: discovered ZERO derived_linkable residues.
** (Mix) erasure-completeness: empty derived_linkable discovery — exit 1
```

**Meaning (ADR-046 §6):** `Samen.Erasure.shred/2` is a KEY-destruction job — it makes
every *vaulted* value undecryptable at once, but a plaintext-or-linkable value that lives
OUTSIDE the per-subject-DEK envelope is not reached by key destruction. This gate
DISCOVERS every such residue from the LIVE schema + registries (never `schema.dict.json`,
which grandfathers pre-existing columns — the exact mechanism that let `email_bidx` ship
un-erasable) and ASSERTS a registered `subject_id`-keyed arm reaches each:

- **derived-linkable (`_bidx`) columns** — blind indexes (keyed HMAC of PII) leave an
  equality oracle over the input space that survives a shred. Discovered via the
  `Samen.DerivedLinkable` marker registry plus the structural `_bidx` backstop; each must
  be registered there AND covered by a `:blind_index_erasure_specs` tombstone arm. An
  UNREGISTERED `_bidx` column fails — a new blind index cannot ship silently.
- **`storage_key` blobs** — raw file bytes. A subject-linked blob (the resource carries a
  data-subject field, e.g. `uploaded_by_id`) must be covered by a `:file_erasure_specs`
  blob-delete arm. An **org-asset** blob (no data-subject field, e.g. CRM `attachment` /
  CMS `media`) is NOT a per-subject-erasure residue; it is a NOTE-level org-lifecycle
  residual (deleted on row destroy / retention), named in the output, not gated.
- **`pii_declared`-capable `:custom` bags** — masking is automatic (the resolver reads
  every org's `tnt_field`) and erasure is guaranteed at the `define_field` chokepoint (a
  `pii_declared: true` field is REFUSED unless a `:custom_bag_erasure_specs` arm covers
  the table). The gate asserts both mechanisms are live.

**Fix:** register the missing arm framework-first, never per-host by hand. The specs are
DERIVED from each host's live schema by `Samen.Erasure.install_default_specs/1` (the
`Samen.Jobs.install_defaults/1` twin, called at `application.ex` boot), so a fresh
`gen.app` is complete by construction. A new blind index goes in `Samen.DerivedLinkable`
(logical name → owning-principal subject column); a new subject-linked file resource is
picked up automatically once it carries a recognized subject field.

The empty-discovery variant fails closed on purpose: `email_bidx` + `storage_key` columns
exist in every host that mounts identity + primitives, so an empty residue set is a broken
verifier (containment over an empty set is trivially true), never a green line.

**An app that has none of a class.** An app without identity and primitives (`mix samen.gen.app --headless`) has no `_bidx` and no
`storage_key` column. The task asks the database, which does not depend on what the discovery reads. When every resource's table is
there and no table has such a column, it prints `<class>: NOT APPLICABLE` and goes on. Otherwise zero fails, and the last line says why:

```text
The database has them, in tables the discovery did not see: <table>.<column>. Register their domain in :ash_domains.
These tables are not in the database, so it proves nothing: <table>. Run the migrations.
No resource with a table was found: configure the app's :ash_domains.
The database could not be read, so it is not known whether this app has such a column.
```

---

## Step 10 — `mix samen.verify.vault_declared_parity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.vault_declared_parity.ex`):

```text
de-vaulted PII column: <table>.<column> matches the vault storage shape ...
FAIL: samen.verify.vault_declared_parity discovered ZERO resources — cannot verify vault parity. ... A vacuous parity check must not pass (fail-closed).
```

**Meaning:** a physical `pii_<abbrev>_*` column exists in the DB with no matching `pii do`
declared route on any resource — someone dropped the vault declaration while the column
survived (the *de-vault* defect; this verifier reads DB truth, so it catches free-text 🔒
fields the `pii_classify` heuristic cannot). The ZERO-resources refusal is the same
fail-closed anti-vacuity stance as `pii_reads`.
**Fix:** restore the `pii do` block (vault + `pii_attribute` + reveal), or if the field is
being removed for real, drop the column in a proper contract-phase migration. For the
refusal: fix `ash_domains` discovery.

---

## Step 11 — `mix samen.verify.tnt_catalog`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tnt_catalog.ex`):

```text
orphan tnt_field: org=<org> table=<table> field=<field> (table not in tam_table)
uncatalogued custom field: <table>.<key> (org=<org>, no tnt_field row)
orphan custom-object field: org=<org> object=<key> field=<field> ...
orphan tnt_record: org=<org> object=<key> (no tnt_object row)
```

**Meaning:** the Tier-1/Tier-2 tenant-malleability catalog (`tnt_*`) disagrees with reality
— a jsonb bag carries a custom-field key with no `tnt_field` row, or `tnt_*` rows point at
objects/tables that no longer exist.
**Fix:** custom fields/objects are only ever created through the governed Tier-1/Tier-2
write paths (which maintain `tnt_field`/`tnt_object` rows transactionally) — never write the
jsonb bag or the `tnt_*` tables directly. Repair by replaying the governed path or removing
the orphan through it.

---

## Step 12 — `mix samen.verify.tnt_boundary`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tnt_boundary.ex`):

```text
system resource <Module> declares relationship <name> ...
FK constraint <name> targets tenant-regime table <table> — no system ...
```

**Meaning:** a system-regime (operator-plane) resource or FK reaches across the two-plane
boundary into a tenant-regime table — the planes must stay referentially separate.
**Fix:** remove the cross-plane relationship/FK; cross-plane reads go through the sanctioned
interfaces (impersonation, the token-blind aggregate plane), never a direct FK.

---

## Step 13 — `mix samen.verify.same_org_fk`

**Error** (`samen_core/lib/mix/tasks/samen.verify.same_org_fk.ex`):

```text
<Module> declares belongs_to :<rel> → <Target> ... `change {Samen.Policy.SameOrgFk, relationships: [:<rel>, ...]}` — the scope-authoring guide §10 mandates a SameOrgFk guard on every org-scoped belongs_to FK (F3.5). ...
```

**Meaning:** a tenant-plane, org-scoped `belongs_to` FK has no `SameOrgFk` change guard — a
write could store a dangling cross-org reference.
**Fix:** add `change {Samen.Policy.SameOrgFk, relationships: [:<rel>]}` to the resource's
create/update actions (exactly what the error message prints).

---

## Step 13a — `mix samen.verify.read_scope`

**Error** (`samen_core/lib/mix/tasks/samen.verify.read_scope.ex`, scanner `samen_core/lib/samen/lint/read_scope.ex`):

```text
UNSCOPED `authorize?: false` READ(S) (T132 defense-in-depth): ...
lib/<app>/x.ex:42 — fun/1
lib/<app>/y.ex — could not be scanned: ...
N reads carry a `# authz-scope:` marker, over the ceiling of M (--max-sanctioned) ...
```

**Meaning:** tenant isolation is Ash policy (`OrgScope`) and `authorize?: false` turns it off, so a direct read with it and no
`org_id`/`id` narrowing returns every org's rows. This runs in every host (`demo`, `driftwood`, `pawchart`) and every generated
app, over that app's own `lib/`. A file it cannot read or parse, a subdirectory it cannot list, a missing or empty source dir, and more sanctioned reads
(`# authz-scope:` markers) than the ceiling in `ci.sh` all fail: it never passes on a tree it could not inspect.
**Fix:** pin the read with an `org_id`/`id` filter (or a by-id `Ash.get`, or a scalar aggregate). A read that is deliberately
org-less (a system sweep, a pre-auth credential lookup) takes a `# authz-scope: <why it is safe>` marker on the read and a ceiling
raised by one in `ci.sh`. Run it by hand: `mix samen.verify.read_scope [--source-dirs lib] [--max-sanctioned N]`.
A read is judged the same when the option sits on the query it is built from: `Ash.Query.for_read(…, authorize?: false) |> Ash.read!()`.

---

## Step 13c — `mix samen.verify.read_scope` (writes and raw repo calls)

**Error** (same task, with `--max-sanctioned-writes N --max-sanctioned-raw N`):

```text
lib/<app>/x.ex:42 — fun/1: `create!` with `authorize?: false` writes without the tenant policy — ...
lib/<app>/y.ex:7 — fun/0: the repo call `MyApp.Repo.all` passes by every Ash policy and reaches every organisation's rows — ...
N raw repo call(s) carry a written reason, over the ceiling of M (--max-sanctioned-raw): ...
lib/<app>/z.ex:9: this authz-scope marker covers no call any more — remove it
```

**Meaning:** a write with `authorize?: false` skips the policy that keeps it in the actor's organisation, and Ecto knows nothing of
Ash policies at all: `Repo.all(Invoice)` returns every organisation's invoices.
**Fix:** use an Ash action and pass the actor (`scope: scope`). When the call must stay (seeds, a rebuild of a summary table),
write why it is safe: `# authz-scope: <why>` on or just above one call, or `# authz-scope-file: <why>` once in a file made of such
calls, and raise the ceiling in `ci.sh`. A file marker covers no read. `Repo.transaction` is not a finding. Not seen: a call through
`apply/3`, and a wrapper with a name of its own.

---

## Step 13d — `mix samen.verify.resources`

**Error** (`samen_core/lib/samen/resource_governance.ex`):

```text
MyApp.Crm.Note: is not declared with `use Samen.Resource`, so it has no `org_id`, no prefixed columns, ...
MyApp.Crm.Note: has no policy authorizer, so every caller may do everything — ...
MyApp.Crm.Deal: has an `org_id`, but no tenant policy always narrows :read — ...
MyApp.Crm.Deal: is served over JSON:API, but its first policy is not the API-key scope check, ...
config :ungoverned_resources names MyApp.Crm.Old, but it has no problem any more — remove the entry
MyApp.Crm.Deal: a lower role than member may run :create, :update — put `forbid_unless {Samen.Policy.RoleAtLeast, role: :member}` ...
```

**Meaning:** the other steps look at registered Samen resources, so a plain Ash resource, or one outside `:ash_domains`, would pass
them unseen. An action counts as narrowed when a policy that always applies to it admits nobody but through a tenant check
(`Samen.Policy.OrgScope`, `OrgIsSelf`, `OwnerOnly`, `RecipientOnly`, and the operator, aggregate and fleet checks). Generic actions are not judged. The checks of
one policy are alternatives, so `authorize_if OrgScope` next to `authorize_if always()` narrows nothing.
With `--role-floors` the step also asks which role an action of your own tables needs: at least a viewer to read, a member to create, change, delete or
reveal. Without the flag it prints these findings and does not fail on them.
**Fix:** declare the resource with `use Samen.Resource` (`mix samen.gen.resource` writes one), register it, and give reads and writes a policy
each: `forbid_unless {Samen.Policy.RoleAtLeast, role: :viewer}` (`:member` for writes), then `authorize_if Samen.Policy.OrgScope`. An action that a lower role
may run on purpose says why: `samen do open_writes(rate: "<why>") end`, or `open_reads(...)`. A tenant check of your own counts once you name it:
`config :samen_core, :tenant_policy_checks, [MyApp.Policy.InMyClinic]`. One action that is open on purpose says why in its
policy, `description "open: <why>"`. A resource that must stay outside takes a written reason:
`config :samen_core, :ungoverned_resources, %{MyApp.Import.Row => "why"}`; the gate prints it, and fails once it excuses nothing.

---

## Step 13e — `mix samen.verify.adapters`

**Error** (`samen_core/lib/samen/lint/stubbed_adapters.ex`):

```text
lib/<app>/mailer.ex:12 — MyApp.Mailer.deliver/2 answers a literal ok, so the caller believes work was done that was not. ...
lib/<app>/mailer.ex:20 — `# adapter-ok:` stands above no callback that answers a literal ok, or gives no reason. ...
```

**Meaning:** a callback of a framework behaviour (`Samen.Delivery.Provider`, `Samen.Files.Storage`, …) whose whole body is `:ok` or
`{:ok, <literal>}` reports work it did not do. The check finds a stub; it cannot tell whether a body that does something is honest.
**Fix:** do the work, or answer `{:error, :not_implemented}`, or `{:error, :not_configured}` when settings are missing. When ok is
the truth, write why directly above the clause: `# adapter-ok: <why>`.

---

## Step 13f — `mix samen.verify.routes`

**Error** (`samen_core/lib/samen/lint/route_governance.ex`):

```text
GET /export (MyAppWeb.ExportController :index, MyAppWeb.Router) is open to anybody: no gate checks who is asking — ...
config :public_routes names "GET /old", which is no route of this app — remove the entry
```

**Meaning:** the `samen_*_routes` macros carry their own gate; a route written by hand does not. A page passes with a
framework gate in `on_mount`, or when its `mount/3` takes the organisation from `Samen.Web.CurrentOrg.resolve/3`; any route passes
through a pipeline with `plug Samen.Web.AuthGate`.
**Fix:** mount it with a macro or put a gate in front of it. A gate of your own counts once you name it:
`config :samen_core, :route_gates, [MyAppWeb.RequirePartner]`. A public route (a health check, a webhook that checks a signature)
takes a written reason: `config :samen_core, :public_routes, %{"GET /healthz" => "why"}`. In an app that offers two or more languages, `… does not set the language of
who reads it` names a page that needs `plug(Samen.Web.Language)` in its pipeline, or, for a LiveView that is open to anybody,
`on_mount: [{Samen.Web.Language, :page}], session: {Samen.Web.Language, :page_session, [%{}]}` in its `live_session`. An app without a Phoenix router, headless
or with a plain Plug router, leaves this step out.

---

## Step 13g — `mix samen.verify.suite_gates`

**Error** (`samen_core/lib/samen/lint/suite_gates.ex`):

```text
/companies (Samen.Web.CRM.CompaniesLive, MyAppWeb.Router) is of :crm, and nothing in front of it asks whether that is on: ...
MyAppWeb.Api.Router serves :billing, and no module of the app has `plug Samen.Api.SuiteGate, router: MyAppWeb.Api.Router`: ...
```

**Meaning:** a suite of the framework can be switched off (`config :samen_core, Samen.Suites, off: [...]`), and then what belongs to it stops. The step finds what would go on, whether anything is off now or not.
It does not see that a page, a job or a tool of your own works with a suite.
**Fix:** mount the page with its `samen_*_routes` macro, or put `{Samen.Web.SuiteGate, :crm}` first in the `on_mount` of its `live_session`. Put the plug in the API endpoint, after the one that reads the key. An action of yours
names its suite in `suite/0`, with an id that `mix samen.suites` lists.

---

## `mix samen.verify.text`

**Error** (`samen_core/lib/samen/lint/text/baseline.ex`):

```text
lib/my_app_web/orders_live.ex: 1 text(s) outside Gettext, 0 allowed. Write {gettext("…")}, or give the line a reason (# text: <why>):
      lib/my_app_web/orders_live.ex:41 text "No orders yet."
```

**Meaning:** a page or a mail has a text that cannot be said in another language. `priv/text_baseline.tsv` holds how many of those each file may still have, and a file that is not listed has none.
**Fix:** write `{gettext("No orders yet.")}` in the template, `gettext("…")` in code, after `use Gettext, backend: MyApp.Gettext`. A sentence with a value is one text: `gettext("Renews on %{date}.", date: date)`.
`mix samen.text.wrap --backend MyApp.Gettext <file>` does the plain ones. A text that is the same in every language gets the reason on its line or the one above: `# text: the name of a standard`, in a template
`<%!-- text: the name of a standard --%>`.

**"… runs when the module compiles":** `gettext/1` stands in a module attribute or a default, where no language is known. Write `gettext_noop("Trial")` there and `Gettext.gettext(MyApp.Gettext, plan.label)` on the page.
**"… Lower it":** the file has fewer texts than the baseline says. Run `mix samen.verify.text --write-baseline`. The same command gives an app that begins with the check its first baseline; it never raises the total.

---

## `mix samen.verify.dates`

**Error** (`samen_core/lib/samen/lint/text/baseline.ex`):

```text
lib/my_app_web/orders_live.ex: 1 date(s) written by hand, 0 allowed. Write Samen.Format.date(…) or datetime(…), Samen.TimeZones.today() for the reader's day, or give the line a reason (# date: <why>):
      lib/my_app_web/orders_live.ex:52 format "Calendar.strftime"
```

**Meaning:** a page or a mail writes a date or a time itself, so every reader gets it in one form and in UTC. `priv/dates_baseline.tsv` holds how many of those each file may still have, and a file that is not listed has none.
**Fix:** `Samen.Format.datetime(order.paid_at)` for a moment, `Samen.Format.date(order.due_on)` for a day, `Samen.TimeZones.today()` for the reader's day (`docs/guides/languages.md`). What a program reads stays
ISO 8601 in UTC, and says so on its line or the one above: `# date: the export is in UTC`, in a template `<%!-- date: the export is in UTC --%>`.

**"… Lower it":** as for `mix samen.verify.text`: run `mix samen.verify.dates --write-baseline`.

---

## Step 1c — `mix samen.verify.catalog_meaning`

**Error** (`samen_core/lib/mix/tasks/samen.verify.catalog_meaning.ex`, rules `samen_core/lib/samen/catalog_meaning.ex`):

```text
FAIL: samen.verify.catalog_meaning found N violation(s):
  • crm_company.industry: undescribed — describe it — new tables and fields are described from day one; the baseline never grows
  • crm_company.name: baseline entry is now described (or gone) — run mix samen.verify.catalog_meaning --shrink
  • crm_company.size: description only restates the name — say what it IS or does, in words the name does not hold ("Size")
  • crm_attachment: synonym "file" names another table (fnd_file, "File")
  • baseline ceiling is 5 but it lists 4 entries — they must be equal
```

**Meaning:** every catalogued table and field needs a description of real quality. An app that adopted the check with undescribed tables lists
them in `<app>/catalog_meaning.baseline`; an app without that file has no exceptions. **New undescribed:** a table or field has no description: describe
it (resource `description`, attribute `description`, a relationship's `description` for its FK; see scope-authoring §5a).
Never add a line to the baseline. **Now described:** an entry you described is still listed: run
`mix samen.verify.catalog_meaning --shrink` and commit the smaller file; with the last entry it removes the file. **Quality** (fewer than 3 words, over 300 characters,
TODO/TBD/FIXME, `vt_`, a restatement of the name, an untrimmed text; a synonym that is empty, over 40 characters, repeated in the
resource, another field's name or label, or another table's label, name or synonym; units over 40 characters or authored on a type
that fixes its own) is never baselinable: rewrite the text. A framework synonym never clashes with a table of your own: it gives way. **No resources / unreadable resource:** the verifier fails closed,
so fix the domains config or the resource it names; `--init` and `--shrink` refuse to run in that state. A renamed table makes its old
entries stale and its new ones new: describe the new table rather than moving the entries. The samen_core ratchet test
(`catalog_meaning_ratchet_test.exs`) additionally fails a baseline that gained an entry or raised its ceiling against the merge base, a baseline file that is
missing at a merge base which already has the verifier (a removed file does not come back),
a `catalog_meaning.baseline` under an app the test does not list, and a host `ci.sh` that no longer runs the exact line
`mix samen.verify.catalog_meaning` after the dict drift step.
Run it by hand from a host: `mix samen.verify.catalog_meaning [--init | --shrink]`; it needs no database.

---

## Step 13b — `mix samen.verify.indexes`

**Error** (`samen_core/lib/mix/tasks/samen.verify.indexes.ex`):

```text
<Module> (<table>): no index serves the org-scoped keyset page — need btree (<org_id>, <sort>, <id>); has ...
cannot inspect <Module>: ...
no Ash domains are configured — nothing was inspected, so nothing is proven
```

**Meaning:** an org-scoped resource has no plain btree in the LIVE database led by `(org_id, <keyset sort>, id)`, so its
`Samen.Web.Reads` keyset page is a sequential scan that slows as the table grows (ARCH-4, ADR-016 §9). A resource the check
cannot inspect (absent table, unreadable policies, a `keyset_sort` that is not a stored attribute) and a run that inspected
nothing are violations too: a silent pass would prove nothing. A partial, invalid, expression-led or mixed-direction index does
not count; nor does one whose NULLS ordering, collation or operator class differs from what the page's ORDER BY needs. The check
reads the migrated database, so run it after `mix ecto.migrate` (and against production after the index migration: a failed
`CONCURRENTLY` build leaves an INVALID index, which counts as missing).
**Changed `keyset_sort`:** the index name carries the sort column, so the message then reads "The shape changed … <old> was built
for another shape". Run `mix samen.gen.indexes` (a NEW migration builds the new index; never edit an applied one), and once green
drop the old index in a follow-up migration (`DROP INDEX CONCURRENTLY`).
**Fix:** `mix samen.gen.indexes` writes the `CREATE INDEX CONCURRENTLY` migration; for a resource added with
`mix samen.gen.resource` the index is already in its migration. Set `keyset_sort:` on the resource to the field its list view
sorts by (`default_sort`).

---

## Step 13b2 — `mix samen.verify.row_security`

**Error** (`samen_core/lib/mix/tasks/samen.verify.row_security.ex`):

```text
samen.verify.row_security: These tables have no policy: <table>, <table>. Run `Samen.RowSecurity.Migration.up(repo())` in a migration, or name them in `except:`.
samen.verify.row_security: <Repo> does not name whose rows a statement works on: add `use Samen.RowSecurity.Repo` to it.
samen.verify.row_security: `except:` names tables that are not there: <table>.
```

**Meaning:** row-level security is on (ADR-066), and a table with an organization column was made after the migration that put the policies on, or the
repo lacks its part. The app would refuse to start on this database. With the switch off the check passes and says so.
**Fix:** in the migration that makes the table call `flush()` and `Samen.RowSecurity.Migration.up(repo())`; for a table that is there already, write a
new migration with that one call.

---

## Step 13c — `mix samen.verify.reveal_orgs`

**Note** (`samen_core/lib/mix/tasks/samen.verify.reveal_orgs.ex`):

```text
samen.verify.reveal_orgs: NOTE <n> pending reveal request(s) carry no org and have no engine approval; no queue can recover them (ids: ...)
```

**Meaning:** a pending `RevealRequest` has no org (`rvq_org_id` NULL: a row from before the column that had no engine
approval to take its org from, or one filed without an org) and no plane-global approval either. The tenant approver
queue recovers a missing approval only for the requests of the org it reads, so no queue can find these. The migration
never guesses an org. A request that was decided is never listed: its `rvq_status` is no longer `pending` (the decision
writes it), so what is named here was never decided. This is a NOTE (exit 0); a read that cannot run is a violation
(exit 1).
**Fix:** decide each request by id: set `rvq_org_id` to the org it belongs to (the next queue read of that org re-opens its
approval, and only while the request is still `pending`), or deny it with `Samen.Reveal.Grants.deny/2`.

---

## Step 14 — `mix samen.verify.no_pii_columns`

**Error** (`samen_core/lib/mix/tasks/samen.verify.no_pii_columns.ex`):

```text
aggregate-plane resource <Module> (table <table>) has physical column <col> matching the vault shape `pii_*`. ...
```

**Meaning:** the token-blind aggregate plane physically contains a vault-shaped column —
the aggregate tier must not be able to *hold* PII, by schema.
**Fix:** remove the column from the aggregate resource/migration; aggregates carry bounded
cohort keys and numeric value columns only.

---

## Step 14b — `mix samen.verify.no_pan_columns`

**Error** (`samen_core/lib/mix/tasks/samen.verify.no_pan_columns.ex`):

```text
resource <Module> declares attribute <attr>, which is PAN/CVC-shaped. No samen resource may EVER store a raw card number or a card security code (ADR-038 §3.5 B5 no-PAN invariant) ...
resource <Module> (table <table>) has PHYSICAL column <col> that is PAN/CVC-shaped. ...
```

**Meaning:** a resource (any plane) or a live table carries a column shaped like a raw card
number (PAN) or a card security code (CVC/CVV) — card-on-file must live exclusively in the
hosted billing provider's own vault (ADR-038 §3.5 B5); samen never stores a PAN.
**Fix:** remove/rename the attribute. Non-PAN display metadata (`brand`, `last4`,
`exp_month`, `exp_year`) is explicitly allowed and never flagged.

---

## Step 15 — `mix samen.verify.aggregate_privacy`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.aggregate_privacy.ex`):

```text
aggregate-plane resource <Module> declares no fail-closed cohort ... k-anonymity / l-diversity floors (T4.5) cannot be enforced without one — every ...
aggregate-plane resource <Module>'s cohort spec has no cohort_count_column (k-anon needs a cohort size).
aggregate-plane resource <Module>'s cohort spec has empty value_columns (nothing to suppress when a floor fires).
```

**Meaning:** an aggregate-plane resource is missing its cohort spec (or the spec is
incomplete) — without a cohort count and value columns, the k-anonymity/l-diversity
suppression floors cannot fire, so small cohorts could be re-identified.
**Fix:** declare the full cohort spec on the aggregate resource: the cohort key, the
`cohort_count_column`, and the `value_columns` to suppress when a floor fires (see the
generated app's aggregate resource for the reference shape).

---

## Step 16 — `mix samen.verify.api_contract`

**Errors** (`samen_core/lib/samen/api_contract.ex`,
`samen_core/lib/mix/tasks/samen.verify.api_contract.ex`):

```text
route_dropped: <type> <METHOD> <path> was in the v1 contract but is no longer present — NOTE: semantic breaks ... are not caught by this structural diff ...
field_removed: <type>.<field> was in the v1 contract but is no longer exposed — ...
type_narrowed: <type>.<field> changed type from "<a>" to "<b>" — ...
Snapshot file not found: <path>
```

**Meaning:** the live `/api/v1` contract structurally broke against the committed
`api_contract.v1.json` — a route disappeared, an exposed field was dropped from
`show_fields`, or a field's type narrowed. Additions do not fail; un-versioned removals do.
**Fix:** if the break is intentional, version it consciously:

```bash
mix samen.verify.api_contract --version v1 --update
```

and commit the snapshot (reviewers see the break in the diff). Otherwise restore the
route/field (cookbook Recipe 6). A missing snapshot means the app was never baselined — run
the same `--update` once and commit.

---

## Step 16a — `mix samen.verify.openapi`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.openapi.ex`):

```text
openapi.v1.json is not the document of the API this app serves:
  /paths/~1records: in the API, not in the file
openapi.v1.json does not exist
MyWeb.Api.Router serves no JSON:API route, so there is nothing to describe
```

**Meaning:** the committed OpenAPI document and the API differ. Unlike `api_contract`, which fails only on a change that
breaks a client, this step fails on any difference: a new field, a changed description, a new route. Each line is the
place in the document, `/` in a name written as `~1`.
**Fix:** when the API is right, write the file again and commit it:

```bash
mix samen.verify.openapi --router HarborWeb.Api.Router --version v1 --update
```

A key reads the document of its own routes at `GET /api/help/openapi.json`. In the committed file every protected field
is described as masked; an operator field is in it only with `api: true`.

---

## Step 18 — the anti-tautology probe

Not a `samen.verify.*` task: `mix run priv/anti_tautology_probe.exs` sabotages a real
mechanism (the generated app's vault path on `pii_<abbrev>_secret`) and FAILS if the gate
does *not* flip — proving the verifiers above are non-vacuous. If it fails with the gate
still green under sabotage, a verifier regressed: fix the verifier, not the probe.

---

## Off-gate verifiers

This `samen.verify.*` task is not a step of the generated <!--count:gate_steps_app-->18<!--/count-->-step gate but is part of
the verifier suite (AC-G10-4 covers every task in `samen_core/lib/mix/tasks/`):

> The uncatalogued-column ("hallucinated field") bug class is owned by
> **`mix samen.verify.catalog_parity`** (a live gate step — bidirectional physical ⇄
> `fld_field` parity). The former source-text `column_refs` linter was retired (ADR-045 A3):
> its `^[a-z]{3}_` regex matched the whole Elixir identifier namespace (~1.5k false
> positives) and ran in no gate, adding no coverage catalog_parity + compile-time Ash
> attribute verification don't already give.

### `mix samen.verify.never_read_current`

**Error** (`samen_core/lib/samen/cdc/never_read_current.ex`):

```text
read (<fun>/…) against the CDC analytics repo in a module NOT marked `@cdc_analytics_read true` — never read a 'current' value from the analytics tier (doc line 635). If this is a report, mark the module; otherwise read live truth from the primary repo.
```

**Meaning:** code reads a "current" value from the CDC analytics tier — eventually-consistent
analytics data must never be treated as live truth. With the CDC tier off (the default) the
task prints `Nothing to lint — never-read-current is vacuously satisfied (tier default off)`
and passes; Driftwood runs it as gate step 16b.
**Fix:** read live truth from the primary repo; if the module genuinely is an analytics
report, mark it `@cdc_analytics_read true` (an explicit, reviewable claim).

### `mix samen.verify.movement_continuity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.movement_continuity.ex`):

```text
subscription <id>: unseeded (revenue-active at <n> cents, no ledger row)
subscription <id>: bad_origin (first row starts from <n> cents)
subscription <id>: chain_break at row <k> (before <n> != previous after <m>)
subscription <id>: stale_tail (ledger ends at <n> cents, current MRR <m>)
FAIL: samen.verify.movement_continuity discovered no resource carrying the SubscriptionMovement change ... (fail-closed).
```

**Meaning:** the `mov` ledger of a subscription has a hole. `SubscriptionMovement` is best-effort: when its price read, the
classifier or the append fails, no row is written and the failure is only reported. The rows carry `mrr_before_cents` and
`mrr_after_cents`, so a skipped movement shows as a broken chain, a last `mrr_after_cents` that is not the live MRR, or an
active subscription with no row. A price edited outside a subscription write is reported as `stale_tail` as well.
**Fix:** report-only (no `--fix`; the output is ids and cents). Find the failed write in the log
(`write=subscription_movement_append`), repair its cause, and re-derive the history by decision: `MovementBackfill.from_snapshot/1`
seeds an `unseeded` subscription; a broken chain on a subscription that already has rows is reviewed, not rewritten.

### `mix samen.verify.kms_store`

**Errors** (`samen_core/lib/samen/kms/store_check.ex`):

```text
<table>: the table exists, and samen_schema_version has no row for samen_kms_store
<table>: <a difference from the committed snapshot>
<table>: the rewrite rule <rule> is not the framework's
<table>: the publication <publication> sends it out of the database
<table>: the catalog lists it
<table>: the resource <Resource> reads it
```

**Meaning:** a table of the managed key store (ADR-057) is not as the framework laid it, or something other than the store
can read it. The checks and triggers in the snapshot are what keeps an erasure on record; a change stream or a resource would
make a copy of a wrapped key that no erasure reaches. An app that does not use this store passes, and the output says that the
store is not installed.
**Fix:** put back what differs (the definitions are in `samen_core/lib/samen/kms/store_schema/v01.ex`), take the table out of the
publication, and remove the catalog row or the resource. A publication `FOR ALL TABLES` has to name its tables instead. Never edit
a row of these tables by hand.

### `mix samen.verify.vault_token_binding`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.vault_token_binding.ex`):

```text
foreign_subject: <Resource>.<field> record <id>
field_mismatch: <Resource>.<field> record <id>
dangling_token: <Resource>.<field> record <id>
non_token_value: <Resource>.<field> record <id>
shared_token: <Resource>.<field> record <id>
FAIL: samen.verify.vault_token_binding discovered ZERO resources ... A vacuous check must not pass (fail-closed).
```

**Meaning:** a vault column holds a value that does not belong to the record, vault and field
that holds it: another subject's token, another field's token, a token with no `pii_vault`
row, plaintext at rest, or one token in several cells. `Samen.Vault.Change` refuses these on
write and `PiiResolution` renders them masked on read, so a hit is data written before the
binding or by a path that bypassed Ash. The output never contains a token or a value.
**Fix:** report-only by design (no `--fix`): review each record. Never re-mint a foreign
subject's plaintext into the record (that launders it past the owner's erasure); clear the cell
through a reviewed change, and re-enter plaintext values through the governed update.

A `non_token_value` cell (legacy plaintext that starts with `vt_`) also blocks every update of that record on a
**versioned** resource, with the changeset error `vault column(s) :field hold a legacy non-token value ...`. It is
fail-closed on purpose and never auto-fixed. **Remediate:** list the rows with this task, then update each record once,
setting EVERY field the error names to its plaintext (`Ash.update` of the governed action); the new write mints real
tokens, and the version row records the token, not the value. Unversioned resources are not blocked, but the cell stays
flagged until re-entered the same way.

### `mix samen.verify.ai_prompt_masking`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.ai_prompt_masking.ex`):

```text
<Module>: embeddable field <field> is vault-routed (🔒) — a vault-routed value must never enter vector space (grants never unlock embedding; ADR-043 §7.2). ...
<Module>: Prompt template <name> body contains a `vt_` vault-token sentinel — a committed template must never embed a raw vault FK token (ADR-043 §7.5).
```

**Meaning:** the D2 INV-7 (no-PII-egress) STRUCTURAL gate (ADR-043 §3.4, T65) — the
persisted-egress backstops: (b) a resource declared a vault-routed field embeddable (a vector
outlives any grant and is invertible, so vault values must never enter vector space — grants
never unlock embedding), or (c) a managed Prompt template body embeds a raw `vt_` vault token.
The RUNTIME half — the permanent canary red-team firing a PII canary through every egress class
EG1–EG6 (prompt, tool args, embedding, MCP, grounding, and the EG6 log/telemetry/error shadow),
RP-AI-9/10 — runs under `samen_core`'s `mix test` gate
(`samen_core/test/ai/ai_prompt_masking_test.exs`), sabotage-refutable via
`scripts/sabotages/44-d2-ai-egress-history-remask-bypass.patch` (the §3.2a per-turn history
re-mask) and `scripts/sabotages/45-t65-ai-egress-scrub-shape-blind-tuple-hole.patch` (the
§3.2 step-3 scrub ALLOWLIST — re-opening the tuple/keyword/map shape hole egresses a raw
`vt_*` token wrapped in EG2 tool args). Wired as
a demo/vertical `ci.sh` step (the root gate runs demo's `ci.sh`).
**Fix:** drop the vault-routed field from the embeddable set (or de-vault it); remove the raw
`vt_` token from the Prompt template body — a template must reference values by binding, resolved
+masked at egress by `Samen.AI.Chokepoint`, never embed a raw token.

### `mix samen.verify.agent_install`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.agent_install.ex`, `samen_core/lib/samen/ai/install.ex`):

```text
Samen.AI.Domain is not in the app's own `ash_domains`: add it to that list in config/config.exs.
<Resource> uses <Repo>, which is not a repo of this app: add `config :samen_core, <key>, <App>.Repo` to config/config.exs, then run `mix deps.compile samen_core --force`.
<Resource> was compiled for <Repo> and `<key>` now names <App>.Repo: recompile with `mix deps.compile samen_core --force`.
table <table> (<Resource>) does not exist in <App>.Repo: run `mix ecto.migrate`. ...
column <table>.<column> (<Resource>) does not exist in <App>.Repo: add a migration for it, ...
```

**Meaning:** the app has an agent (a module that `use`s `Samen.AI.Agent`) and lacks something every agent runs on. A run is then
refused with `{:error, :not_installed}` when the repo is not running or the kill table does not exist. An app without an
agent passes, and the output says that it has none.
**Fix:** each line names its own. `mix samen.gen.agent` writes all of it with an app's first agent; an app whose agent was
written by hand follows step D27 of `docs/upgrade/from-v0.1.0.md`.

### `mix samen.verify.agent_coverage`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.agent_coverage.ex`):

```text
<file>: a `tool_schema/0`-exporting module (an agent-callable tool) calls `Samen.AI.Agent.start/run` — this reopens the raw-spawn recursion escape the F-4 static lock forbids (ADR-047 §10a row 19). ...
NON-VACUITY: discovery found ZERO `use Samen.AI.Agent` modules under any app lib/ ...
the agent-run resource Samen.AI.Agent.Run has NO derived `:shred` retention spec ...
<file>: a vertical `lib/` file references the `Samen.AI.Agent` kernel but is NEITHER an agent definition NOR a router ...
```

**Meaning:** the ADR-047 §9#6 coverage gate (batch A7) — the agent loop A1–A6 built is
self-defending. It scans the WHOLE umbrella tree from `samen_core` and asserts: (1) THE F-4
RAW-SPAWN AST LOCK — no `tool_schema/0` module may name `Samen.AI.Agent.start/run` (a tool that
cannot re-enter the loop cannot reopen the raw-spawn recursion escape, ADR-047 §10a row 19);
(2) every opted-in tool declares both callbacks and carries a test; (3) the agent-run resource
carries its `:shred` retention arm (§7.4); (4) a NON-VACUITY floor (≥1 agent + ≥1 opted-in
tool); (5) every agent ships an `AgentCase` proof; (6) the TREE-WIDE leverage guard (a vertical's
only kernel-referencing `lib/` files are its agent definitions + router). Wired into the ROOT
`ci.sh`, sabotage-refutable via `scripts/sabotages/268-a7-agent-coverage-f4-reentry-lock.patch`
(a tool that names `Agent.start` flips the gate red).
**Fix:** remove the `Samen.AI.Agent.start/run` call from the tool module (a tool proposes/reads,
never re-enters the loop); add the missing `AgentCase` proof / tool test / retention arm; move
re-implemented agent behaviour out of the vertical into the framework.

### `mix samen.verify.tool_actor_identity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tool_actor_identity.ex`):

```text
<Module> (<kind>): tool_schema/0 declares an actor/org/tenant identity parameter <name> — tool identity MUST come from ctx[:actor] only (ADR-043 §6.2); an LLM-supplied identity parameter can spoof or widen scope.
MCP tool <name>: inputSchema declares an actor/org/tenant identity property <name> — tool identity MUST come from the key's actor (ctx[:actor]) only (ADR-043 §6.2/§9); an LLM-supplied identity property can spoof or widen scope.
the generated MCP tools cannot be listed (a registered domain's resources cannot be read), so they cannot be shown to be free of an actor/org/tenant identity property (ADR-043 §6.2/§9).
```

**Meaning:** T185 (backlog OSS-SCAN, findings/009 pattern #2: ZAQ's trusted-execution-context
identity rule, AGPL-3.0 patterns-only) — the STRUCTURAL half of the `ctx[:actor]`-only tool
identity rule (ADR-043 §6.2: "the chokepoint never elevates, substitutes, or synthesizes an
actor"). A tool author could otherwise declare an `actor_id`/`org_id`/`tenant_id` model
parameter — untrusted model output — and a careless `run/2` could read it instead of the
loop-owned `ctx.actor`, spoofing or widening scope. This tier refuses the declaration itself,
FOUNDRY-WIDE across BOTH shared tool-schema surfaces: the `Samen.Automation.Action` agent-tool
registry (`tool_kinds()` — core kinds + host `extra:`, so a generated app cannot slip an actor
param past this gate either) and the MCP tools generated from the JSON:API routes of the host's domains
(`Samen.AI.Mcp.Tools`: a routed read action's public arguments are the tool's inputSchema properties) — not scoped inside any one feature's own work (e.g. T177's OAuth-grant surface).
A name is flagged if it normalizes (camelCase→`_`, downcase, split on non-letters) to a token
set containing `actor`/`org`/`organization`/`tenant`; a target-record field like
`assign_record_owner`'s `user_id` is deliberately NOT flagged (the rule is about the *acting*
identity leaking in as a parameter, not every UUID-shaped arg). Wired into the ROOT `ci.sh`,
sabotage-refutable via `scripts/sabotages/286-t185-tool-actor-identity.patch` (disabling the
`identity_leak?/1` predicate flips both the unit-level defect tests and the exit-code RED PATH).
**Fix:** drop the actor/org/tenant-shaped parameter from the tool's `tool_schema/0` (or the MCP
argument: rename or remove the public argument of the routed read action, or do not route it); read the
calling actor from `ctx.actor` (Action tools) or the action's own actor (MCP), never from a
model-supplied argument. A list that cannot be made names a domain in `Samen.HostDomains.registry/0` that does not load.

### `mix samen.verify.tool_surface`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tool_surface.ex`):

```text
<kind>: tool_kinds/0 lists it as an opted-in tool but Samen.AI.ToolSurface.surfaces_for/1 returns [] (on no surface, unreachable anywhere) — a malformed or dropped tool_surfaces/0 declaration.
the generated MCP vocabulary (<list>) and Samen.AI.ToolSurface.names(:mcp) (<list>) disagree — the :mcp registry must be read straight from its own source, never hand-rolled.
the generated MCP vocabulary cannot be listed (a registered domain's resources cannot be read), so it cannot be shown to agree with Samen.AI.ToolSurface.names(:mcp).
Samen.AI.ToolSurface.surfaces/0 is <list>, expected exactly [:mcp, :operator, :tenant, :ci_eval] — the closed surface set changed.
<kind>: registered on the :ci_eval surface with effect: :write — a write tool on the CI eval lane could open a REAL E3 approval from a CI run (UXD-11; the :ci_eval surface's moduledoc guarantee).
```

**Meaning:** T183b (backlog UXD-REMEDIATION, `_orch/ux-debt.yaml` UXD-11 + UXD-12) — T183
shipped `Samen.AI.ToolSurface` (ADR-043 §7/§9 + ADR-047 §5.1a, PROPOSED — the one
surface-scoped tool registry: `:mcp`/`:operator`/`:tenant`/`:ci_eval`) with no verifier tier
asserting its invariants, so they could rot silently once the shipping unit test's hardcoded
fixtures stopped being the only thing exercising the property. This tier is the mechanical
fix: (1) every opted-in tool in `Samen.Automation.Action.tool_kinds/0` lands on at least one
surface (a malformed `tool_surfaces/0` fails CLOSED to `[]`, silently uncallable everywhere —
this check turns that silence into a named violation); (2) the vocabulary generated from the host's JSON:API and
`Samen.AI.ToolSurface.names(:mcp)` agree — `ToolSurface` never hand-rolls a second MCP list;
(3) `Samen.AI.ToolSurface.surfaces/0` stays exactly the closed four; (4) every tool registered
on `:ci_eval` is `effect: :read` — the structural half of UXD-11's "a write tool can never
open a real E3 approval from a CI eval run" guarantee (wiring the D8 eval tier itself onto
`:ci_eval` is a behaviour change to another gate and stays out of this tier's scope). Wired
into the ROOT `ci.sh` beside `mix samen.verify.tool_actor_identity`, sabotage-refutable via
`scripts/sabotages/300-t183b-ci-eval-dropped-from-closed-surface-set.patch` (dropping
`:ci_eval` from `Samen.AI.ToolSurface`'s closed `@surfaces` set flips both this tier and the
shipped `samen_core/test/ai/tool_surface_test.exs` suite).
**Fix:** add/repair the tool's `tool_surfaces/0` declaration; keep `Samen.AI.ToolSurface`'s
`:mcp` registry reading straight from `Samen.AI.Mcp.tool_names/0`; restore the closed
`surfaces/0` set to the four named surfaces; move an `effect: :write` action off the
`:ci_eval` surface (or make the action genuinely read-only).

### `mix samen.verify.fleet_wire`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.fleet_wire.ex`):

```text
field type <type> is not a member of Samen.WideEvent.Schema.bounded_types/0 ... — the fleet wire must never widen the inherited discipline
Samen.Fleet.Report.Schema.bounded_types/0 [...] is NOT a subset of Samen.WideEvent.Schema.bounded_types/0 [...]
<host> declares <sentinel> in :fleet_wire_catalogs but the list is empty or malformed ...
P8 smoke-check FAILED for <sentinel>: a label (...) that is NOT a member of the declared closed catalog [...] was ACCEPTED by Schema.validate/2 ...
route <VERB> <PATH> is mounted on <Router> but is NOT in Samen.Fleet.RouteTable.declared/0 (ADR-044 §4.4a) — an undeclared fleet route was added.
Samen.Fleet.RouteTable.declared/0 promises <VERB> <PATH> but <Router> does not mount it.
```

**Meaning:** ADR-044 §5.2 point 4 / §5.2b's "closed member list" premise (WS-J J2,
T84b) — three independent checks: (1) RP-J-4, the `FleetReport` wire's four-class
type discipline (`Samen.Fleet.Report.Schema.class_discipline_violations/0` — no
field of a text-carrying class can exist, so a PII value has nowhere to land) and
that the schema never WIDENS the inherited `Samen.WideEvent.Schema.bounded_types/0`
discipline; (2) P8 (`phase6-punchlist.md`) — a host that declares
`:fleet_wire_catalogs` (`Samen.Fleet.Report.Catalogs`) for one of the four closed-
catalog sentinels (`checks[].name` / `mrr_by_tier[].tier` / `oban[].queue` /
`activity_counts[].event_kind`) gets a LIVE smoke-check proving
`Samen.Fleet.Report.Schema.validate/2` actually REJECTS an out-of-catalog label,
not merely shape-checks it — an empty/malformed declared catalog fails outright; a
host that has not adopted cohort/catalog data at all is untouched (opt-in); (3)
RP-J-4b, the route-surface cross-check against `Samen.Fleet.RouteTable.declared/0`
(ADR-044 §4.4a + §5.3's tier-2 resolve routes) — only runs with `--router
MyAppWeb.Router`, skipped (not a violation) otherwise. Not wired into any
generated-app gate step (fleet cohorts are opt-in, ADR-044 §5.3); a host that
adopts the fleet wire runs it directly (`mix samen.verify.fleet_wire`), and
`samen_web/ci.sh` runs it against the framework's own test fixtures.
**Fix:** for (1), remove/replace the offending field type with one of
`:opaque_id`/`:token`/`:enum`/`:number`; for (2), populate the declared catalog
with the real per-vertical member list (or remove the empty declaration); for (3),
mount the missing route via `samen_fleet_routes`/`samen_operator_routes(...,
fleet_cockpit: true)`, or remove the undeclared one.
