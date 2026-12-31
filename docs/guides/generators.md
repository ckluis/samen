# Generators — `mix samen.new` / `mix samen.gen.app` (T6.4)

The foundry ships a **generator** that scaffolds a new Samen vertical app shaped exactly
like the proven references (`demo`, `driftwood`, `pawchart`). The generated app is
**correct-by-construction**: it passes the full `samen_core` verifier gate on its first
`bash ci.sh`, with zero hand-editing. That is the load-bearing claim of this task — the
generator's output *is* the gate's own reference for "shaped right."

> **Naming.** The task is spelled `mix samen.new` in the plan. It is implemented as
> `mix samen.gen.app` (the Ash-ecosystem `<domain>.gen.<thing>` convention). A thin
> `mix samen.new` alias could be added later; the engine is `Samen.Gen.App`.

## Why plain `Mix.Generator`, not Igniter

`igniter` is an **optional** dependency of `ash` / `ash_postgres` / `spark` and is **not
installed** in this repo (`mix.lock` lists it only as `optional: true` under those deps).
An Igniter installer would compose cleanly *if* Igniter were a hard dep, but pulling it in
solely for scaffolding is not worth the dependency surface. The generator is therefore a
plain Mix task (`Mix.Tasks.Samen.Gen.App`) driving a pure engine (`Samen.Gen.App`) over a
templated file set (`Samen.Gen.Templates`). No template runtime is added: substitution is a
trivial `<%= key %>` string replace (`Samen.Gen.App.render/2`), so the generator itself
compiles with `--warnings-as-errors` and carries no EEx dependency.

## Usage

```bash
cd samen_core
mix samen.gen.app --module Widgetco --prefix wg --abbrev wid
```

| flag | required | meaning |
|---|---|---|
| `--module` | yes | app base module, e.g. `Widgetco` (otp_app = `:widgetco`) |
| `--prefix` | yes | **2-letter** app prefix; derives the aggregate's abbrev (`<p>a`). The framework's own domains bring theirs |
| `--abbrev` | yes | **3-letter** abbrev for the authored vertical resource |
| `--target` | no | parent dir the app is created under (default: parent of the `samen_core` source root, so the app is a sibling and `path:` resolves) |
| `--web` / `--no-web` | no | emit the web layer — **ON by default** (ADR-022): the `*_web/` tree, the framework's domains and the Operator mount, samen_web/phoenix deps, endpoint config. `--no-web` alone is the same as `--headless`. |
| `--api` / `--no-api` | no | emit the public `/api/v1` JSON:API layer — **ON by default, follows `--web`** (WS-D D3): `*_web/api/{router,endpoint,key_auth_plug}.ex`, a deny-by-default allowlist + bounded `:api_read`, the API red-path tests, the `api_contract.v1.json` snapshot + ci.sh step. REQUIRES the web layer. |
| `--deploy` | no | emit the fail-honest deploy layer — **OFF by default** (WS-D D10 / ADR-024): `fly.toml`, `Dockerfile`, `rel/env.sh.eex`, `release.ex`, a fail-closed `runtime.exs`, and a runbook with an explicit operator-TODO. Compiles/parses; does NOT claim a live deploy. REQUIRES the web layer. |
| `--key-store` | no | where the vault keeps each person's key: `file` (default), a protected folder outside the database, or `database`, the managed key store ([ADR-057](../adr/ADR-057-managed-key-store.md)): in the app's database, encrypted under the master key in `SAMEN_KMS_MASTER_KEYS`. `database` adds one migration, a gate step and a runbook section on the master key. Works with every other switch. |
| `--row-security` | no | a second lock in the database, off by default ([ADR-066](../adr/ADR-066-row-level-security.md), [the guide](row-security.md)): Postgres gives a query the rows of one organization. It adds the switch, one migration, a test and a gate step, and to the runbook of `--deploy` the two database users. Works with every other switch. |
| `--modules` | no | comma-separated framework END-USER surfaces to ALSO mount + surface as a menu (WS-E): `files`, `search`, `csv`, `settings`, `billing` (mountable at ≈0 LOC), `chat` (documented-with-prerequisite). See [Mountable surfaces](#mountable-surfaces--the---modules-menu). OFF by default — omitting it leaves the output byte-for-byte unchanged. Requires the web layer. |
| `--billing` | no | the payment provider organisations pay the app through: `stripe`. Emits the plans (`lib/<app>/plans.ex`), `mix <app>.plans.sync`, the page `/plan`, `POST /webhooks/:provider` and `test/plans_test.exs`. See [Plans and payments](#plans-and-payments--the---billing-option). OFF by default. Requires the web layer. |
| `--headless` | no | the escape hatch: all product layers off (`--no-web --no-api`), reproducing the original 26-file data-only output exactly. Conflicts with an explicit `--web`/`--api`/`--deploy`/`--modules`/`--billing`. |
| `--tag` | no | the release of Samen the app depends on, such as `v1.0.0`, instead of a path ([ADR-062](../adr/ADR-062-names-and-versions.md) section 5). It is the release whose generator you run; the first is `v0.9.0`. The app can live anywhere, and with `--deploy` its image is built from the app alone. |
| `--repo` | no | with `--tag`: the address of the git repository, for a fork or a mirror. Default: `https://github.com/ckluis/samen.git`. |
| `--port` | no | dev HTTP port wired into the endpoint config (default `4050`) |
| `--no-reserve-abbrevs` | no | write the app's registry without a row — produces an app that fails compile fail-closed (the red-path fixture) |
| `--no-compile` | no | emit files only; skip every post-step: the compile, the schema-dict dump, `mix samen.verify.catalog_meaning` and the API contract snapshot. The `ci.sh` of the app runs the same check. |

## Adding a resource later: `mix samen.gen.resource`

```bash
mix samen.gen.scope --scope Crm
mix samen.gen.resource --scope Crm --resource Widget --abbrev wdg \
  --description "A configurable widget a team offers, with a status and one vault-routed value."
```

`--description` is **required**: it is the resource's catalog description, and the generated app's own `ci.sh` runs
`mix samen.verify.catalog_meaning`. A missing or empty one, or one that would fail the verifier (fewer than 3 words, over
300 characters, TODO/TBD/FIXME, `vt_`, a restatement of the name, a non-printable character), is refused before an abbrev
is reserved or a file is written, naming the rule. Write only what the generated code makes true. A description starting
with `-` is passed as `--description="-…"`. This call gives the scaffold: the fields `name`, `label`, `status` and one vault
field, each with a description. State your own fields to get those instead.

### Stating the fields

```bash
mix samen.gen.resource Client name:string:required --scope Crm --abbrev clt --description "A company that is sent invoices." --live
mix samen.gen.resource Invoice number:string:required amount:money due_on:date status:enum:draft,sent,paid:default=draft client:ref:Client contact_email:email:vault --scope Crm --abbrev inv --description "A bill that is sent to a client." --live
```

A field is `name:type[:values|:Target][:required][:vault][:clear][:default=X]`. The resource then has exactly the stated fields: in
the module, the migration, the catalog and the tests, and with `--live` on the list, the page and the form.

| Type | Holds | In a form |
|---|---|---|
| `string`, `text` | a line of text; text of any length | text field; text area |
| `url`, `email`, `phone` | a web address; an e-mail address; a telephone number in the form `+15550100100` | the matching input |
| `integer`, `decimal` | a number | number |
| `percent`, `score` | a number from 0 to 100 | number |
| `duration` | a length of time in seconds | text: `5400` or `PT1H30M` |
| `money` | an amount with its currency | text: `USD 12.34` |
| `boolean`, `enum:a,b,c`, `priority` | yes or no; one of the list; low, normal, high or urgent | a choice |
| `date`, `datetime` | a day; a moment in UTC | date; date and time |
| `ref:Client` | an entry of another resource of the app, in the same organization | a choice of at most 200 entries |

Personal data:

- `:vault` keeps the value in the vault, and the column holds a token. It works for `string`, `text`, `url`, `email`, `phone`, `date` and `integer`.
- An `email` or a `phone` must say `:vault`. So must a `string`, `text` or `date` whose name looks like personal data to
  `mix samen.verify.pii_classify`, for example `birth_date`. A field of another type with such a name is refused until it says `:vault` or `:clear`.
- The command names the `string` and `text` fields it stores as clear text. No rule can know what people will write there.

`:required` refuses an entry without the field. `:default=X` works for `string`, `integer`, `decimal`, `boolean`, `enum` and `priority`.
The catalog description of a field is made from its type and rules; `--describe "due_on=Day the client must have paid"` replaces it.

## Adding a field later: `mix samen.gen.field`

```bash
mix samen.gen.field Invoice paid_on:date
mix ecto.migrate
mix samen.catalog.dump --output schema.dict.json
```

It edits the resource and its list, page and form, and writes a migration and a test. Write `Crm.Invoice` when two scopes have an
`Invoice`. `--description` says what the field holds, and `--no-live` leaves the screens alone.

- All edits are computed before the first is written. When a file no longer has a line the generator looks for, the command names the
  file and the line and changes nothing. Then add the field by hand: the resource, a migration, the three screens.
- The migration only adds. A `:required` field without a default needs a table without entries. The command asks the app's
  database, and the migration asks again on every database it runs on. Give the field a default, or leave out `:required`.
- A new field is not in the JSON:API until the app lists it there (cookbook, Recipe 6).

## Adding an agent: `mix samen.gen.agent`

```bash
mix samen.gen.agent --scope Support --name Triage --tools search_records,fetch_record
```

It writes the agent module and a test that needs no database. The app's first agent also sets up what every agent runs on:

- `Samen.AI.Domain` in the app's `ash_domains` and in `:host_domains`;
- the eight `:samen_ai_*_repo` keys, the `ai_agent_write` approval kind and, in an app that uses Identity, `Samen.Identity.ActiveMember, membership:` when it is not set;
- one migration that delegates to `Samen.AI.Migration`, unless a migration of the app already creates these tables.

A second agent changes none of these. If `config/config.exs` was edited so far that an item has no place to go, the command names the
line to add and writes nothing. It ends with the steps that remain: recompile `samen_core` (it reads the repo keys when it compiles),
migrate, re-dump `schema.dict.json`, choose a model provider, and add `samen_ai_routes(...)` to the router to show the AI pages.
`mix samen.verify.agent_install`, a step of the generated `ci.sh`, checks the result.

## Adding workflows: `mix samen.gen.scope --workflows`

```bash
mix samen.gen.scope --workflows
mix ecto.migrate
mix samen.catalog.dump --output schema.dict.json
mix test test/workflows_test.exs
```

`mix samen.gen.app` leaves workflows (ADR-061) out, and an app without them has no page, no table and no scan of theirs. This command
adds them to a new app or an old one, in about twenty lines and its tests. The resources are the framework's, so the app gets no module of its own:

- `Samen.Scopes.Automation` in `ash_domains` and `:host_domains`, and the resources whose changes start workflows. Where a resource of the app has the name of one of the five tables, the allocator picks another for the table;
- one migration that calls `Samen.Schema.up/2`;
- one line in the router, behind the app's sign-in gate: `/automation` with the editor, the runs and the decisions;
- `test/workflows_test.exs`: a workflow starts, waits for the decision of an admin, and ends. With it comes `test/tenant_authn_coverage_test.exs`, as with every scope, when the app has none.

The changes of `<App>.Vertical.Record` start workflows from the first day. For another resource of yours, add it to `event_resources` in
`config/config.exs`; each one adds a query to its writes. Queues and scans need no entry: `Samen.Jobs.install_defaults/1` finds them.

The command writes nothing when the app has Automation already, has no web layer or no Identity, or when its config or router was
edited so far that a line has no place to go. It says which.

## What it produces

A sibling Mix project depending on `samen_core` via a **computed relative path** (`../samen_core`
for a direct sibling; deeper `../../samen_core` if nested), or on a release of Samen by its git tag with `--tag`. By default (`--web --api`, both ON
unless overridden — X7 correction: this is the **default** shape, not the headless one) it
contains:

```
<app>/
  mix.exs                    # {:samen_core, path: <computed>} + samen_web/phoenix/jason/… deps
  config/{config,dev,test,runtime}.exs
  lib/<app>/application.ex    # Repo + Oban + web plane children, start_repo? gate
  lib/<app>/repo.ex          # AshPostgres.Repo (uuid-ossp, citext)
  lib/<app>/vertical.ex      # the authored resource with a `pii do` scalar vault field (the "20%")
  lib/<app>/aggregate.ex     # a token-blind aggregate projection (no pii_ columns)
  lib/<app>_web/             # thin emitted endpoint/router/layouts/page_controller/error_html
  lib/<app>_web/api/         # (--api) AshJsonApi router + endpoint + key_auth_plug
  priv/abbrev_registry.json  # the app's own storage abbrevs (ADR-062)
  priv/repo/migrations/…     # the substrate tables + a catalog-in-tx resource migration
  priv/ci_bootstrap.exs      # recreate + migrate the test DB for the standalone verifiers
  priv/anti_tautology_probe.exs  # the per-app vault-path flip probe
  test/…                     # test_helper + data_case + the vault round-trip + API red-path tests
  test/support/api_case.ex   # (--api) the bounded/clamp/allowlist test harness
  api_contract.v1.json       # (--api) committed API snapshot
  openapi.v1.json            # (--api) the API as an OpenAPI document
  schema.dict.json           # committed drift baseline, dumped from the compiled app
  ci.sh                      # the FULL verifier gate, wired to the app
```

The framework's own domains need no file. `config/config.exs` lists `Samen.Scopes.Identity` (organisations, people, sign-in, API
keys), `Samen.Scopes.Primitives` (notifications, files, search, webhooks, feature flags), `Samen.Scopes.Approvals`, `Samen.Scopes.Billing`
(plans, subscriptions, invoices) and `Samen.Scopes.Support` (tickets), and `<ts>_samen_kernel.exs` creates their tables ([ADR-058](../adr/ADR-058-framework-suites-and-names.md)). A new release of the framework upgrades
them, with a new delegate migration when a table changes. In your code and in the router use
their modules, such as `Samen.Scopes.Identity.User`. An app that wants fields of its own on one of them declares them (step D32 of the
[upgrade guide](../upgrade/from-v0.1.0.md)).

`--headless` drops every `*_web`/`--api` line above, lists only `Samen.Scopes.Approvals` and `Samen.Scopes.Billing` of these domains, and leaves
the data-only output (AC-G4-10): `mix.exs`, `config/{config,dev,test}.exs`,
`lib/<app>/{application,repo,vertical,aggregate}.ex`, `priv/repo/migrations/…`,
`priv/{ci_bootstrap,anti_tautology_probe}.exs`, `test/…`, `schema.dict.json`, `ci.sh` — see
`Samen.Gen.App`'s moduledoc (`samen_core/lib/samen/gen/app.ex`) and `mix help samen.gen.app` for
the byte-exact file list and flag semantics of each layer.

> The path is for an app inside this repository, or beside a checkout of it. An app of its own takes a release by its git tag:
> [ADR-062](../adr/ADR-062-names-and-versions.md) section 5, which supersedes
> [ADR-033](../adr/ADR-033-in-monorepo-distribution-constraint.md). Samen is not on Hex.

### Billing and Support, one authored resource, one aggregate

- **Billing and Support:** the framework's, with no code in the app. The rows of the operator organisation are what the app's own
  company sells and the tickets it answers; the operator workspace shows them. Each organisation has rows of its own in the same
  tables, for its own customers. The router has the billing pages, and they answer 404: `config/config.exs` starts with
  `config :samen_core, Samen.Suites, off: [:billing]`. Take the word out to have them, or generate with `--modules billing`. The operator workspace and `/plan` do not need it (`mix samen.suites`).
- **Authored resource:** `<Module>.Vertical.Record` (`use Samen.Resource`) carries a scalar
  `pii_<abbrev>_secret` vault field (masked `••••` by default, `:reveal_<abbrev>` chokepoint,
  crypto-shreddable) + plain `name`/`segment` columns + OrgScope policies.
- **Aggregate plane:** `<Module>.Aggregate.RecordCountBySegment` (`use Samen.Aggregate.Resource`)
  — a cross-tenant projection with a fail-closed `aggregate_cohort_spec/0`, no `pii_` columns,
  default-deny to the token-blind actor. Present so the `no_pii_columns` (C7) and
  `aggregate_privacy` (T4.5) gate steps scan a real aggregate.

## Mountable surfaces — the `--modules` menu

By default a generated app mounts the home page, the record screen, Notifications, Metrics, the ADR-010 Operator
workspace, and the session-write endpoint (see the router moduledoc). The framework ALSO
ships router macros for a set of end-user surfaces (files / search / CSV / settings / the Billing suite / chat)
that previously "existed but shipped unmounted and undocumented as a menu." `--modules`
selects which of these to ALSO mount over the generated app's existing mounts, at ≈0
authored LOC, AND surfaces them as a real navigation **menu** — a `Samen.UI` app-shell
menu (`<App>Web.HomeLive`, served at `/menu`; `/` stays the signed-out page and `/home` the signed-in landing), rendering `module_nav` with the selected
surfaces in an `:extra` "Product" nav group. Omit `--modules` and none of this appears: no extra surface is mounted and there is no `/menu`.

### Surface → router macro → mount it needs → mounted by `--modules`?

| surface | router macro | mount / scope it needs | in the generated app | `--modules` mounts it? |
|---|---|---|---|---|
| `files` | `samen_files_routes/3` | **Primitives** (`File`) + a `:browser` session pipe (byte-serve route) | ✅ `Samen.Scopes.Primitives` | **Yes** — over `Samen.Scopes.Primitives`; it also writes `config :samen_core, Samen.Files` and, for production, reads `SAMEN_FILES_DIR` |
| `search` | `samen_search_routes/3` | **Primitives** (`File` + `SearchIndex`) | ✅ `Samen.Scopes.Primitives` | **Yes** — over `Samen.Scopes.Primitives` |
| `csv` | `samen_csv_routes/3` | a **domain** whose registered resources are servable (deny-by-default `resolve_resource`) | ✅ `<App>.Vertical` (the authored `Record`) | **Yes** — over `<App>.Vertical` |
| `settings` | `samen_settings_routes/3` | **Identity** (`User` / `ApiKey` / `Membership`) | ✅ `Samen.Scopes.Identity` | **Yes** — over `Samen.Scopes.Identity` |
| `billing` | `samen_module_routes(:billing, …)` | **Billing**: an organisation bills its OWN customers | ✅ `Samen.Scopes.Billing` | **Yes** — over `Samen.Scopes.Billing`; always in the router, and switched on by `--modules billing`; its links are in the kit's navigation, not in the "Product" group |
| `chat` | `samen_chat_routes/3` | **`Samen.Scopes.Chat`** in both domain lists, with its tables, **and** a running `Samen.Web.Chat.Presence` server in the supervision tree (+ PubSub) | ❌ not authored (the config does not list it, no Presence child) | **No** — documented-with-prerequisite (see below) |
| — notifications | `samen_notifications_routes/3` | Primitives (`Notification`) | ✅ | mounted by DEFAULT (not via `--modules`) |
| — operator | `samen_operator_routes/2` | Identity, Billing and Support | ✅ | mounted by DEFAULT (not via `--modules`) |

The five mountable surfaces each mount over what the generated app **already has** — as `samen_notifications_routes` does. They are
plain `:browser`-pipe LiveViews (plus files' byte-serve and csv's export controller routes),
so they render dead HTML and inherit per-plane masking by construction — no per-app code.

### Why `chat` is not auto-mounted (the honest gap)

`samen_chat_routes/3` mounts over the framework's **`Samen.Scopes.Chat`**, which the app has to list,
and its realtime path REQUIRES a running `{Samen.Web.Chat.Presence, pubsub_server: …}` in the
supervision tree. The generated app has neither (it does not list the Chat
suite, and its `application.ex` starts PubSub but no Presence server).
Auto-mounting chat would therefore be a half-mount that fails to boot — so `--modules chat`
does **not** emit a `samen_chat_routes` call. Instead it writes a **prerequisite comment**
into the router naming exactly what to author first (the suite in the two lists with its migration, step D93 of the upgrade guide, + the
Presence child) and the one line to add afterward:

```elixir
samen_chat_routes(:chat, Samen.Scopes.Chat, repo: <App>.Repo,
  labels: %{pubsub: <App>.PubSub, identity_namespace: Samen.Scopes.Identity})
```

`:identity_namespace` names the domain that holds the Identity spine (`Session`, `User`, `Membership`); without it
the chat, inbox and preferences mounts look the login session up under the wrong namespace and report
"unavailable" on every request, so the label is required, not decorative.

(Driftwood is the reference: it mounts chat because it lists `Samen.Scopes.Chat` and adds
`Samen.Web.Chat.Presence` to its supervision tree — see `driftwood/lib/driftwood_web/router.ex`.)

### Usage

```bash
# mount files + search + settings, and surface them as a menu at /menu
mix samen.gen.app --module Widgetco --prefix wg --abbrev wid --modules files,search,settings
```

An unknown surface name, or `--modules` with `--no-web`/`--headless`, fails closed in
`Samen.Gen.App.validate!/1`.

## Plans and payments — the `--billing` option

```bash
mix samen.gen.app --module Widgetco --prefix wg --abbrev wid --billing stripe
```

Two different things are called billing. With `--billing` organisations pay for YOUR app: the plans and subscriptions are rows of
the operator organisation (`Samen.Billing.Platform`), and an organisation sees and starts its plan at `/plan`. The Billing suite
(`--modules billing`, `/billing`) is for an organisation that bills its own customers, and a new app starts with it switched off.

The app works from the first start. `mix setup` writes the plans of `lib/<app>/plans.ex` (example names and amounts: change them)
and `/plan` lists them. Until both keys are set (`STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`) it says that payments are not set up,
offers no button, and refuses an event; one key without the other refuses the start. A plan is on sale once its price variable
holds the provider's price id and `mix <app>.plans.sync` ran. The generated `README.md` lists the steps in Stripe.

A completed checkout and every later event of the subscription arrive signed at `POST /webhooks/stripe` and are written by
`Samen.Billing.PlatformMirror`. Ask for a feature with `<App>.Plans.entitled?(org_id, :api_access)`: it is `false` for an
organisation that has no subscription, does not pay, or whose paid period ended. An invoice that could not be collected is kept as a
`Samen.Scopes.Billing.DunningCase`, with the day Stripe tries again.

An unpaid invoice leaves the features for 14 days from the first failure, and never less than what is paid. Another number of days is
`config :samen_core, :billing_grace_days, 7`, and 0 is at once. The features end sooner when Stripe says that the subscription is unpaid or
cancelled, and they come back when no invoice of it is owed. An invoice that is marked uncollectible in Stripe closes the case without giving
them back; the next one that is paid does.

Metered usage (`Samen.Billing.Meter.record/3`) goes to Stripe as meter events. This is **experimental**: it follows Stripe's documentation and was not
tried against a real account. Try it in a sandbox of Stripe first, and compare the first invoice with your own totals.

1. In Stripe make a meter per metric (Billing, Meters). The event name is the metric, such as `api_calls`. The aggregation is **Last**, not Sum: what is sent
   is the total of the billing period so far, so an event that arrives twice changes nothing. Leave the event ingestion on Raw and the keys `stripe_customer_id`
   and `value` as they are. A meter cannot be changed later, only its name.
2. Make the metered price with that meter, and give the price the metadata `samen_metric` with the name of the metric. A checkout of samen has the one price of the
   plan, so add the metered price to the subscription in Stripe. A customer has it in one subscription at a time.
3. Make the totals for the billing period of the subscription, in a job of yours that runs before the next one:
   `Samen.Billing.UsageTally.rebuild(operator_org_id, subscription.id, subscription.current_period_start, subscription.current_period_end, usage: …, usage_event: …)`.
   After a new period began, make the one of the period before once more.
4. Put `Samen.Billing.UsageReportWorker` in the crontab of `config :<app>, Oban`, every quarter of an hour. Stripe makes an invoice final an hour after the period
   ended, and what arrives later is on no invoice. The invoice settings of Stripe have a delay of up to three days.
5. Stripe looks at an event after it answered. Have it tell you of `v1.billing.meter.error_report_triggered` and `v1.billing.meter.no_meter_found`.

A total that cannot be reported stays, and the log says how many and why: no price of the subscription names the metric, the period is not the billing period, or
another subscription of the customer counts the same metric.

## The abbrev registry

Storage abbrevs are **permanent, ticker-like, never recycled**. An app has them in a file of its own, `priv/abbrev_registry.json`,
which `config :samen_core, :abbrev_registry` names (ADR-062). `mix samen.gen.app` makes the file with the app's two rows (its
aggregate and its resource) and writes the config line; `mix samen.abbrev.reserve`, `mix samen.gen.resource` and
`mix samen.gen.scope` write there from then on, also with `--app-dir`. Commit it with the app. Two apps may have the same abbrev,
and the framework's own names come from the framework's list, so they are never in the app's file. An app from before that has no
such file gets one with [upgrade step D85](../upgrade/from-v0.1.0.md).

- The compile-time verifier `Samen.Verifiers.AbbrevRegistry` reads the app's file, and a resource without a row does not compile.
- `Samen.Gen.App.reserve_abbrevs!/1` is **idempotent**: a row that is there is a no-op, and an abbrev of a different resource is refused.
- `validate!/1` fails closed on: a non-2-letter prefix, a non-3-letter abbrev, an invalid module alias, an **internal** collision
  (e.g. resource abbrev == derived aggregate abbrev), or an abbrev of the framework.

## Correct-by-construction: the post-steps

With `--compile` (the default), after writing files the generator, in the new app dir:

1. `mix deps.get`
2. `mix compile --warnings-as-errors`
3. `mix samen.catalog.dump --output schema.dict.json` — so the gate's step-1b drift check is
   green (`catalog.dump` reads only compile-time introspection; no DB needed).

## The gate the generated app runs

`<app>/ci.sh` runs the full <!--count:gate_steps_app-->18<!--/count-->-step gate (<!--count:gate_steps_app_api-->19<!--/count--> with the `--api` surface). The steps are numbered in its
own output (`--- step N/M: …`); this is the headless/web shape, in order:

```
1   mix compile --force --warnings-as-errors
1a  DB bootstrap (recreate + migrate the test DB)
1b  schema.dict.json drift check
2   samen.verify.catalog_parity         10  samen.verify.vault_declared_parity
3   samen.verify.prefixes               11  samen.verify.tnt_catalog
4   samen.verify.pii_reads              12  samen.verify.tnt_boundary
5   samen.verify.pii_classify           13  samen.verify.same_org_fk
                                        13a samen.verify.read_scope
6   samen.verify.no_plaintext_pii       13b samen.verify.erasure_completeness
7   samen.verify.migrations             14  samen.verify.no_pii_columns
8   samen.verify.sink_schema (+ replay_schema, signals_no_pii)
9   samen.verify.metric_labels          14b samen.verify.no_pan_columns
9b  samen.verify.oban_queues            15  samen.verify.aggregate_privacy
16  samen.verify.ai_prompt_masking      16b samen.verify.agent_install
17  mix test (default suite)
18  anti-tautology probe (vault path)
```

Step 13a is the `authorize?: false` read-scope lint over the app's own `lib/`; `--api` apps carry one sanction, the API-key auth-step lookup.

## Red paths (must-fail) + anti-tautology probe

The generator's guarantees each ship a red path, per the repo's hard rules:

1. **Generated gate PASSES (green path, correct-by-construction).**
   Scaffold an app, run its `ci.sh`, assert exit 0. Verified in the T6.4 workflow by
   generating `Widgetco` and running `widgetco/ci.sh` (every step green).

2. **Missing abbrev → the gate/compile catches it (red path).**
   `mix samen.gen.app --module Noabbrevco --prefix nb --abbrev nbx --no-reserve-abbrevs
   --no-compile` emits an app whose abbrevs are **not** in the registry. Compiling it fails
   closed at the `use Samen.Resource` expansion:

   > `** (CompileError) … abbrev "nbx" for Noabbrevco.Vertical.Record is not in the abbrev
   > registry … Abbrevs are permanent and must be reserved …`

3. **Anti-tautology probe on the generated-gate-passes assertion.**
   `samen_core/priv/gen_app_gate_probe.exs` proves the "generated app passes its own gate"
   claim is **non-vacuous** — but it is a standalone dev-time re-verification tool
   (`mix run priv/gen_app_gate_probe.exs`), never wired into any gate (luminary A16). The
   proof root `ci.sh` actually runs on every build is the equivalent-but-separate
   `priv/gen_app_flagship_probe.exs` (its own baseline → sabotage → revert flip, permanently
   in the `run_gen_probe` tier below); this probe exists for a fast, isolated re-check of the
   exact same non-vacuity claim outside the full root gate. In a project-local scratch dir
   (`_gen_probe_scratch/`, a sibling of `samen_core`, removed on exit, never added to root
   `ci.sh`) it:
   - generates an app and runs `ci.sh` → **exit 0** (baseline PASS);
   - **sabotages** the generated app by adding a `pii_`-shaped column to the token-blind
     aggregate table (the exact leak the C7 `no_pii_columns` step forbids), re-dumps the dict,
     and re-runs `ci.sh` → **non-zero** (the FLIP);
   - **reverts** to the pristine app and re-runs `ci.sh` → **exit 0** (recovery).

   If the sabotaged app still passed, the gate would be a tautology and the probe halts
   non-zero. Confirmed flip:

   ```
   baseline gate exit: 0    (MUST be 0 — correct-by-construction)
   sabotaged gate exit: 1   (MUST be non-zero — the flip)
   reverted gate exit: 0    (MUST be 0 — green again)
   RESULT: PROBE CONFIRMED
   ```

   The probe removes the scratch dir on every exit path
   (including a mid-run crash — the flow is wrapped in `try/rescue`).

## Unit coverage

`samen_core/test/gen_app_test.exs` covers the pure engine hermetically (a temp
target; the framework's registry is compared before and after): spec derivation, the
computed `samen_core` relative path (sibling vs nested), every `validate_against!/2`
fail-closed rule, and idempotent reservation in the app's own file.

## Operator notes / TODOs

- **Root `ci.sh` is NOT modified.** Generated apps (and the probe's scratch app) are
  deliberately kept out of the root gate; the root gate covers the fixed set
  (`samen_core`, `demo`, `driftwood`, `pawchart`). Add a generated vertical to root `ci.sh`
  only once it becomes a maintained, committed vertical.
- **`mix samen.new` alias.** If the plan's exact spelling is desired as an entry point, add a
  `Mix.Tasks.Samen.New` that delegates to `Mix.Tasks.Samen.Gen.App`.
