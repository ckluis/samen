# Getting started — zero to first feature

**The generated-app-first journey** (WS-D G10, AC-G10-2): generate a running product,
tour what you got, add a second scope + resource with the post-app generators, bend one
thing to watch the gate flip, and finish green.

> **This tutorial cannot lie to you.** Every fenced command below is verified by
> `samen_core/test/doc_commands_test.exs` (the doc-command extractor) against the two
> generative CI probes — `samen_core/priv/gen_app_flagship_probe.exs` and
> `priv/gen_post_probe.exs` — which execute these exact commands against a freshly
> generated app on every root `ci.sh` run. A command added here that CI does not
> execute fails the build.

**Prerequisites** (every command starts from the repo root; the app is generated *inside* this checkout — fork the
repo, your product lives in the fork):

- **Elixir 1.20.4 / Erlang-OTP 29.1.1 or newer** — the floor pinned in `.tool-versions` (`asdf install` /
  `mise install` read it). Every `mix.exs` declares `elixir: ">= 1.20.4"`, and `scripts/toolchain_check.sh` fails on an
  older toolchain.
- **PostgreSQL on `localhost`, reachable as your OS user with an empty password.** The generated configs hardcode
  `username: System.get_env("USER") || "postgres"`, `password: ""`, `hostname: "localhost"` and create
  `<app>_dev` / `<app>_test` (`config/dev.exs`, `config/test.exs`); there is no `DATABASE_URL` in dev/test (only the
  deploy runtime reads it). To use other credentials, edit those two files in the generated app. The role must exist
  (`psql -d postgres -c '\du'`) and be allowed to create databases.
- **The `pgvector` extension** (`brew install pgvector`, or the `pgvector/pgvector:0.8.0-pg16` image CI uses). The
  framework's own suites (`samen_core`, the repo gate) fail at setup with "pgvector not installed" without it; a
  generated app's migrations do not create the extension.
- **`node` on `PATH`** (any current release; `brew install node`). One framework test,
  `samen_web/test/samen/web/confirm_interlock_test.exs`, runs the served client script's `data-confirm` handler under node
  and fails with "node is required" without it. Generated apps do not need node to run.

```bash operator-todo
asdf install
brew install pgvector
cd samen_core && mix deps.get
```

`mix deps.get` in `samen_core` is a one-time step before the generator (it fetches the ~60 hex deps the generator
compiles the new app against). `mix samen.doctor` prints one readiness table of the adapter seams (KMS, anchor,
password hasher, delivery provider) from configuration alone, with no network calls; it does **not** check your
toolchain or Postgres, so use `scripts/toolchain_check.sh` for the first and `psql -d postgres -c 'select 1'` for the second.

---

## 1 · Generate the app

```bash
cd samen_core
mix samen.gen.app --module Harbor --prefix hb --abbrev hrb
```

Three inputs, one running product:

- `--module Harbor` — the app's base module (otp_app `:harbor`, emitted as a sibling
  directory `harbor/` next to `samen_core/`).
- `--prefix hb` — the 2-letter app prefix. It derives the app's *permanent* storage
  abbrevs: the nine Billing-scope resources (`hbc/hbs/hbl/hbp/hbi/hby/hbu/hbe/hbv`),
  the aggregate plane (`hba`) and the operator namespace (`hp*/hq*`). The framework's own
  domains bring theirs.
- `--abbrev hrb` — the 3-letter abbrev for your first authored resource
  (`Harbor.Vertical.Record`, table `hrb_record`).

The generator **fails closed**: a malformed prefix/abbrev, or a collision with any
abbrev already owned in `samen_core/priv/abbrev_registry.json`, refuses to generate.
On success it appends your abbrevs to that registry (append-only, permanent — commit
the registry change alongside your app), then compiles the new app with
`--warnings-as-errors` and dumps its two committed baselines: `schema.dict.json` (the
drift check) and `api_contract.v1.json` (the API structural-break snapshot), with `openapi.v1.json` (the API as an OpenAPI document).

## 2 · Run the gate

```bash
cd ../harbor
MIX_ENV=test bash ci.sh
```

All <!--count:gate_steps_app-->18<!--/count--> steps pass on first run — that is the load-bearing claim of the generator
(*correct-by-construction*), and it is exactly what the flagship CI probe proves on
every root `ci.sh`: compile → DB bootstrap → `schema.dict.json` drift check → the
`samen.verify.*` tiers (catalog parity, prefixes, PII reads/classify, no-plaintext-PII,
migrations, sink schema, metric labels, vault parity, tenant-catalog/boundary,
same-org FK, no-PII-columns, aggregate privacy, api_contract) → the generated test
suite (vault round-trip, the API bounded/clamp/allowlist red paths, the seeds
vault-routing red path) → the per-app anti-tautology probe.

## 3 · Tour what you got

```text
harbor/
  mix.exs                        # deps: samen_core + samen_web/phoenix/bandit + ash_json_api
  config/{config,dev,test}.exs   # endpoint, pubsub, :ash_domains, db_statement: :disabled
  lib/harbor/
    application.ex               # Repo + Oban + PubSub + endpoint supervision
    repo.ex  billing.ex          # Billing scope mounted AS-IS (9 resources, zero code)
    vertical.ex                  # YOUR resource: pii do … end vault field + json_api allowlist
    aggregate.ex                 # token-blind cross-tenant projection
    operator.ex                  # the ADR-010 operator plane: your customers' subscriptions and tickets
                                 #   (people, sign-in, notifications, files and flags are the framework's)
    seeds.ex                     # vault-aware dev seeds via Samen.Factory
  lib/harbor_web/                # 5 thin files: endpoint, router (framework macro
                                 #   mounts ONLY — zero authored LiveViews), layouts,
                                 #   page_controller (/healthz), error_html
  lib/harbor_web/api/            # /api/v1 JSON:API: router, endpoint, key_auth_plug
  lib/mix/tasks/harbor.seed.ex   # `mix harbor.seed`
  priv/repo/migrations/          # substrate + catalog-in-tx resource migrations
  priv/{ci_bootstrap,anti_tautology_probe}.exs
  test/                          # record_vault, record_api, seeds_vault + support
  schema.dict.json  api_contract.v1.json  openapi.v1.json  ci.sh
```

Everything framework-shaped is **inherited, never copied**: the router mounts
`Samen.Web.Router` macros, the API clamps through `Samen.Web.Api.PageLimitClamp`, the
seeds write through `Samen.Factory` (the same vault path as `SampleData`). Your app owns
only the thin authored surface — the same shape as `pawchart`.

## 4 · Boot it

```bash
mix deps.get
mix setup
MIX_ENV=dev mix harbor.seed
mix phx.server
```

`mix setup` creates and migrates the development database and creates the demo account, printing `demo@example.com` and
a generated password: sign in at `/login` with them, with no mail and no code. `mix harbor.seed` prints the seeded dev tenant's org id — the seeded 🔒 secrets are at
rest as `vt_*` vault tokens, never plaintext (the gate's `seeds_vault_test` proves it).
Open `http://localhost:4050`:

- `/` — the signed-out page (the app's name, Sign in, Create account); `/home` — the signed-in landing; `/healthz` — liveness
- `/records?org=<the printed org id>` — the record screen with the seeded rows
- `/notifications?org=<org id>` — the notifications inbox
- `/operator/accounts` — the ADR-010 operator plane
- `/api/v1/records` — the JSON:API: key-less requests fail closed; a tenant API key
  serves data; the vault field `secret` and `org_id` are **not** in the `show_fields`
  allowlist, so they appear in no payload (deny-by-default)

Each of those routes is exercised by the flagship probe on every root CI run: the pages answer 200,
`/api/v1/records` is probed with the deny-by-default payload assertions, and `/home` is reached by
the probe's signed-in journey.

## 5 · Add your second scope + resource

Every resource after the first is scaffolded, not hand-copied. From `harbor/`:

```bash
mix samen.gen.scope --scope Marina
mix samen.gen.resource --scope Marina --resource Slip --abbrev hsl --description "A berth in the marina, with a status and one vault-routed value."
```

`gen.scope` emits the empty `Harbor.Marina` domain and registers it in both
`:ash_domains` lists. `gen.resource` emits a Tier-0 config resource
(`Harbor.Marina.Slip`, table `hsl_slip`: org-scoped reads, admin-gated writes, a
bounded-enum `status`, one `pii do` vault field), its `Samen.Migration`, the permanent
`hsl` registry reservation — and the **four mandated red-path test files** plus a
per-resource anti-tautology probe:

- `test/marina_slip_policy_matrix_test.exs` — cross-org denied, org-less fail-closed,
  PII masked by default, positive controls
- `test/marina_slip_rbac_red_path_test.exs` — a member cannot write, an admin can
- `test/marina_slip_vault_routing_test.exs` — the 🔒 field writes `vt_*`, plaintext nowhere
- `test/marina_slip_catalog_parity_red_path_test.exs` — deleting a catalog row flips the verifier
- `priv/marina_slip_anti_tautology_probe.exs` — proves the catalog red path is non-vacuous

To get your own fields instead of the scaffold's, state them:
`mix samen.gen.resource Slip berth:string:required price:money --scope Marina …`, and add one later with
`mix samen.gen.field Slip free_from:date`. The types and rules are in [generators](generators.md#stating-the-fields).

Then do what the post-app CI probe does: recompile, re-baseline the drift dict, re-run
the gate — and, if you want the new table in your dev DB, migrate dev too:

```bash
mix compile --warnings-as-errors
mix samen.catalog.dump --output schema.dict.json
MIX_ENV=test bash ci.sh
MIX_ENV=dev mix ecto.migrate
```

Green again — whole gate, four new red paths included, zero hand-edits. (That exact
sequence, plus a sabotage that removes the resource's admin gate and proves the RBAC
red path flips, is `priv/gen_post_probe.exs` — permanent in root CI.)

You can also focus-run just the new files:

```bash
mix test test/marina_slip_policy_matrix_test.exs test/marina_slip_rbac_red_path_test.exs
```

## 6 · Bend one thing — and watch the gate flip

The gate is not a formality; prove it to yourself. De-allowlist a field from your API in
`lib/harbor/vertical.ex`:

```diff
-        show_fields([:id, :name, :segment])
+        show_fields([:id, :name])
```

```bash
MIX_ENV=test bash ci.sh
```

The gate now **fails at the `api_contract` step**: the committed `api_contract.v1.json`
still promises `segment`, and the compiled app no longer serves it — an un-versioned
structural break. (This exact sabotage → flip → byte-exact revert is the flagship
probe's sabotage (a); the probe halts CI if the flip ever stops happening.)

Two honest ways out:

1. **Revert the edit** — restore `:segment`; the gate is green again.
2. **Version the break** — you meant it, so re-dump the contract and re-gate:

```bash
MIX_ENV=test mix samen.verify.api_contract --version v1 --update
MIX_ENV=test mix samen.verify.openapi --router HarborWeb.Api.Router --version v1 --update
MIX_ENV=test bash ci.sh
```

That is the whole development loop: bend the app, let the gate name what broke, either
revert or commit the new baseline.

## 7 · What stays human

Real deploys (Fly account, Neon project, production KMS keys, a real OTLP exporter) are
deliberately **not** claimed by this tutorial — they are operator work. The deploy
scaffolding decision is [ADR-024](../adr/ADR-024-generated-deploy-fail-honest.md):
fail-honest artifacts + explicit operator-TODO runbooks, never an aspirational
"just run `fly deploy`".

One thing the generated `fly.toml` and `docs/runbooks/deploy.md` state outright: **run one instance per database**
([ADR-054](../adr/ADR-054-single-instance-per-database.md)). `fly deploy --ha=false`, never `fly scale count 2`. The app
refuses to boot clustered and reports a second instance in `/readyz`.

## Where next

- [Generators reference](generators.md) — every `mix samen.gen.app` flag (incl.
  `--headless`, the data-only escape hatch), the red paths, the registry mechanics
- [Scope authoring](scope-authoring.md) — when you outgrow Tier-0 scaffolds and author
  a full universal scope
- [LLM grounding](llm-grounding.md) — pointing agents at `schema.dict.json` + the verifiers
- [Observability guide](../observability-guide.md) — what the generated
  `db_statement: :disabled` posture protects, and the exporter operator-TODO
