# Samen

**An Elixir · Ash · Phoenix SaaS foundry.** Samen is a substrate for one builder — or a
small studio — to launch *many* SaaS products fast without re-solving the hard parts each
time: PII vaulting and masking, a two-plane architecture (a tenant product plane plus an
operator control plane with masked impersonation), a machine-readable catalog for grounding
LLMs and tooling, and generators that emit a *running* product.

It is a kernel (`samen_core`), a web framework layer (`samen_web`), a set of generators, and
several vertical apps that exist to prove the substrate rather than to be shipped.

> **Authorship.** Samen is an AI-authored codebase: it was written by Claude
> (Anthropic's AI) under human direction, and commits carry a `Co-Authored-By: Claude` line. It is
> reviewed and adversarially gated by a human operator, but the code is Claude's.

## The honest hero claim

> **PII is masked by default. Reveal is grant-gated, second-party-approved, logged in a
> hash-chained log the tenant can read, and time-boxed. Cross-tenant views are
> aggregate-only and token-blind.**

Unpacked:

- **Masked by default, on both planes.** Every 🔒 field writes a `vt_*` token through one
  vault chokepoint; no declared PII field is stored in plaintext. Every surface renders
  `••••` unless a scoped reveal grant is present — *including* operator support and
  impersonation sessions.
- **Reveal is second-party.** An operator can request a reveal, but a *distinct* party must
  approve it — enforced both in policy and by a DB `CHECK (granted_by <> requestor_id)`.
  Self-approval is refused. Grants carry `expires_at` and cannot be renewed in place; an
  Oban auto-revoke job is enqueued in the same transaction as the approval.
- **Every step of a reveal is logged where the tenant can see it.** The request, the approval or
  denial, a revocation and the expiry each land in a hash-chained, append-only, tenant-readable log the operator cannot edit (a DB trigger
  refuses `UPDATE`/`DELETE` on the chain).
- **Cross-tenant views never touch PII.** Aggregates (MRR, queues, cohorts) run on a
  separate token-blind actor over resources that have no `pii_*` columns at all. The reveal
  path structurally refuses that actor before any grant or vault check — the two paths are
  mutually exclusive by construction.

This is deliberately *not* the stronger-sounding "run support without ever seeing PII" — that
claim was retired as false-by-construction. Support **can** see PII, but only through a
grant that a second party approved and the tenant can audit.

**Free text.** The guarantee covers fields *declared* as PII (🔒). Support message bodies
(`Support.Message.body`) and chat message bodies (`Chat.ChatMessage.body`) are declared that way:
each is `pii_attribute :body, :string, vault: :pii_body`, stored as one ciphertext blob, masked
on the operator plane, revealed only through a grant, and destroyed by crypto-shred. The body is
one unit: a reveal returns the whole message, not a phone number inside it. Free text in fields
that do not declare PII (notes, reason fields, audit detail, and any text field a host adds
without a `pii do` block) is stored as written: it is not masked on the operator plane and not
destroyed by crypto-shred. Put personal data in declared fields.

## The claim set (each backed by a test, verifier, or probe in CI)

| Claim | Where it is proven |
|---|---|
| **PII vaulted + masked by default** on every plane | `samen_core/test/{vault,masked_render,reveal_grants,impersonation_masking}_test.exs`; the `no_plaintext_pii` / `pii_reads` verifier tiers in every app's `ci.sh` |
| **Crypto-shred erasure** — deleting a subject's key material makes their vaulted PII unrecoverable across every tier (erasure = key destruction, not row scrubbing) | `samen_core/test/{erasure,shred_key_material,post_shred_oracle}_test.exs`; driftwood's crypto-shred game-day + the destruction oracle in its `ci.sh` |
| **Two planes** — every app runs a tenant plane and an operator plane, both masked by default, mounted from the framework | `samen_web`'s two-plane render/masking suite; the `/operator/*` routes HTTP-probed on every generated app |
| **The proof is generative** — `mix samen.gen.app` emits a running product that passes its full <!--count:gate_steps_app_api-->19<!--/count-->-step verifier gate, seeds vault-aware, boots, and serves every mounted route, with zero hand-edits | `samen_core/priv/gen_app_flagship_probe.exs` + `samen_core/priv/gen_post_probe.exs`, permanent steps of the root `ci.sh` (need local Postgres) |
| **Self-serve identity spine** — registration (Org+User+Membership atomic, credential PII vaulted), email verification, password reset, sessions (remember-me / listing / revocation / deterministic org-cap eviction), team invites, OIDC that **honors TOTP step-up**, TOTP 2FA + vaulted recovery codes, an onboarding wizard, and login-family auth events → notifications/audit — **emitted by the generator with zero hand-edits** | `samen_web/test/samen/web/auth/*_test.exs` (`confirm`/`session`/`invitation`/`oidc`/`oidc_totp_stepup`/`totp`/`onboarding`/`auth_events`/`login_events`); `samen_core/test/auth/*`; the flagship probe's HTTP-probed `/signup /login /onboarding /settings/security/2fa` |
| **Rich declared types** — Money, Percent, Score, Duration, Priority, URL, Email, Phone, Address (+ `pii_address`/`pii_dob` vault classes); the vault write path re-runs each type's `cast_input` so vaulted values are validated + normalized on input | `samen_core/test/type/*_test.exs`; `samen_core/test/vault/vault_cast_validation_test.exs` |
| **Stripe billing as a fail-honest, vendor-free adapter** — hosted checkout, subscription lifecycle sync (fetch-on-event, idempotent, out-of-order-safe), invoice + tax mirroring, hosted-only payment methods (no PAN column can even compile), dunning, metered usage, a signature-fail-closed webhook ingress with DLQ, and a billing settings page with an honest `:not_configured` empty state. The `samen_core` kernel names **zero** Stripe strings; the adapter lives in a sibling `samen_stripe/` package | `samen_core/test/billing_*_test.exs`; `samen_stripe/test/*` (standalone); `scripts/sabotages/{25-b9,29-b3}-*.patch`; **kernel stays vendor-free** — neither `samen_core` nor `samen_web` depends on an adapter package (`samen_core/test/billing_vendor_free_test.exs`) |
| **ESP email delivery behind one behaviour, three vendors** — a shared, non-vacuous conformance harness satisfied by **Postmark, SES, and Resend** (Basic-Auth / SNS-RSA / Svix-HMAC); a single send chokepoint; PII-safe rendering that resolves through the vault plane with a fail-closed, non-skippable no-leak gate; deliverability (bounce/complaint → suppression) and masked notification digests | `samen_core/lib/samen/delivery/provider_conformance_case.ex`; `samen_core/test/delivery_*` + `test/delivery/*`; `samen_{postmark,ses,resend}/test/conformance_test.exs`; `scripts/sabotages/30-c3-*.patch` |
| **Auth-surface rate-limiting + bounded `login_failed`** — sign-in / 2FA / registration / reset limited via one shared seam; keys are HMAC-bidx / credential / IP, **never plaintext email**; the brute-force audit signal is a bounded edge row, not O(N) | `samen_web/test/samen/web/auth/rate_limit_test.exs` |
| **Automation engine** — workflows that start on a record, an event or a schedule and run step by step: conditions keyed **only on non-PII attributes**, actions (email, webhook, reminder, records), waits for a time, an event or a person's decision, a history of every run, and a token-blind operator health view + kill-switch. Written in a tenant-plane editor | `samen_core/test/automation/*`; `samen_web/test/samen/web/{automation_builder_live,automation_editor_live,operator_automation_health}_test.exs` (ADR-039) |
| **Lifecycle substrate** — a generalized approve/reject engine (requester≠approver DB CHECK; reveal grants are a client), blueprint-wide **soft-delete/archival** on `ash_archival` with composition-cascade + microsecond `archived_at`, and **audit-on-write** where impersonation-context writes are the mandatory first client (an impersonated write with no audit row is impossible) plus a `versioned` opt-in on `ash_paper_trail` with token-only vaulted diffs | `samen_core/test/approvals/*`, `samen_core/test/{soft_delete,versioned_change_log,impersonation_write_audit}_test.exs`; sabotages 32–34 (ADR-040) |
| **Canonical work objects** — a canonical Work Task/Project/Subtask (the CRM `Activity` table was **destructively migrated** into it and removed), Calendar (recurrence + masked ICS), Docs, polymorphic Tags, Location, Vendor, and Sales Lead — all archival + vault-aware from birth | `samen_core/lib/samen/scopes/work/*`; `samen_core/test/{work,calendar,docs,tags,locations,sales_ops}_scope_test.exs` (ADR-041) |
| **Session replay that never stores plaintext** — tenant LiveView sessions recorded by reference (vault fields as `$ref`, typed input as shape), replayed on the viewer's plane (`••••` / clear with a grant / `[erased]` after shred), watching = impersonating; covered by the `:replay` + post-shred oracle tiers | `samen_core/test/replay/*`; `samen_web/test/samen/web/replay_player_test.exs`; sabotages 421–489 (ADR-052) |
| **LiveView client with progressive enhancement** — a real LiveSocket bundle in the shared root layout (inherited by every host + gen.app) connects `phx-click` writes; the auth arc still completes **JS-off** (Class-A floor), and the socket carries no `vt_`/plaintext to a no-grant operator | the render, form and masking tests of `samen_web/test/`, and one client script run under `node`; no real-browser test runs in CI (ADR-042) |

Full mapping: [docs/claim-evidence.md](docs/claim-evidence.md) (Phase-1 identity spine + rich
types are section J; Phase-2 billing + ESP + rate-limiting are section K; Phase-3 automation +
lifecycle substrate + work objects + the LiveView client are **section L**). **Honest scope:**
the identity spine, its auth-surface rate-limiting, and the Stripe/ESP adapters are complete and
verified — **but everything runs without a key.** Billing and email are proven against
fakes and answers written by hand; **no host in this repository wires a live provider**. A generated app ships Postmark wired to the `POSTMARK_SERVER_TOKEN` setting:
production does not start until mail is set up or declared off. `mix samen.gen.app --billing stripe` writes an app that sells its own plans; until both
keys are set its page lists the plans and says that payments are not set up. The mail adapters have live lanes
(`SAMEN_POSTMARK_SMOKE`, `SAMEN_ESP_LIVE`) that CI does not run. Stripe has none: you try it in Stripe's test mode in your own app
([real-accounts.md](docs/runbooks/real-accounts.md), section 6). The AI layer and the
agent loop are built (ADR-043, ADR-047); no shipped screen or trigger starts a run yet.

## Architecture

Two packages are the substrate, six are adapters, three apps are proof; one command spins up new ones.

- **`samen_core` — the kernel (web-dependency-free).** The PII vault and crypto-shred
  erasure, field masking and per-plane PII resolution, policies/RBAC and org-scoping, the
  machine-readable catalog (schema dictionary for LLM/tooling grounding), the hash-chained
  audit log, the `samen.verify.*` verifier tiers, and the generators
  (`mix samen.gen.app` / `gen.scope` / `gen.resource`).
- **`samen_web` — the UI kit and product surfaces.** Router mount macros for the tenant and
  operator planes, masked rendering, the **self-serve identity spine** (signup / login /
  email verification / password reset / sessions / team invites / OIDC with TOTP step-up /
  TOTP 2FA enrollment / onboarding wizard), and the mountable product surfaces: CRM, Billing,
  Support desk, Marketing, workflows, Files, CSV import/export, Search (⌘K command palette), Settings
  (with pages to export and erase a person's data), notifications inbox, and cross-plane chat. Verticals inherit these by mounting them; they
  do not re-implement them.
- **Verticals as proof, not product.**
  - `driftwood` — a freight vertical; the deepest reference, with the crypto-shred game-day.
  - `pawchart` — a veterinary vertical demonstrating the mount leverage: people, billing, support
    CRM, marketing and the shared parts are the framework's domains, listed in its config, with no
    module of its own for any of them. What it adds is a hand-built clinic experience of about
    3,900 lines in `pawchart/lib`, its router included.
  - `demo` — the API-only dogfood host; the canonical Identity policy-matrix and red-path
    reference.
- **The adapter packages** — `samen_stripe` for payments, `samen_postmark`, `samen_ses` and `samen_resend` for email,
  `samen_anthropic` for a model, and `samen_kms_aws` for a master key in AWS KMS. An app takes the ones it uses.
- **`mix samen.gen.app`** — emits a new vertical (web UI, JSON:API, seeds, observability,
  tests, and a full verifier gate) that passes its own gate on the first run. Framework
  capability lands in `samen_core` / `samen_web`; a vertical adopts it with a router/macro
  call at roughly zero authored LOC.

The [landing page](index.html) (open it in a browser) shows the product; the design story lives in the <!--count:adrs-->60+<!--/count--> ADRs under [docs/adr/](docs/adr/) (indexed in
[docs/adr/README.md](docs/adr/README.md), with each decision's status; the count is generated). New to the
vocabulary (plane, scope, mount, vault class, catalog, sabotage, …)? Read the
[glossary](docs/concepts/glossary.md); the full docs map is [docs/README.md](docs/README.md).

## The verification story

This is the point of the repo, not a footnote: **every guarantee ships with a green proof, a
red-path proof, and a sabotage that proves the test can actually fail.** A test that cannot
fail is treated as a bug.

- **Committed sabotage harness.** `scripts/sabotage.sh` replays **every committed sabotage
  patch** (`scripts/sabotages/*.patch` — <!--count:sabotages-->4,300+<!--/count--> today, and growing every phase; the number is generated by `scripts/counts`). For each: SHA-256 the touched files → apply the
  patch → the *named* tests **must** fail (not "something broke") → revert → verify a
  byte-exact restore. Run it with:

  ```
  SAMEN_SABOTAGE=1 ./ci.sh
  ```

  It is opt-in because it deliberately breaks the tree thousands of times and re-runs
  DB-backed suites; the default CI path stays green-only. Later gates add a new `.patch`
  rather than re-deriving sabotages by hand.

  Every run — success or abort — ends with `SABOTAGE HARNESS: PROCESSED <n> of <m>
  SELECTED`. The harness is fail-fast, so `n < m` means the run stopped early and
  certified only the `n` patches above the failure; it then NAMES the patches it never
  exercised. Nothing else in the output distinguishes an early abort from full coverage,
  and twice it was read as coverage it never had.
- **The double sweep, as a gate step rather than a convention** (`scripts/double-sweep.sh`,
  run UNCONDITIONALLY by `./ci.sh`, right after the toolchain check). Two questions, both asked on every run:
  *(a) anchor* — each sabotage patch the branch ADDS is swept against a pristine
  `git archive` of `origin/main` and must **fail** there, or it is not testing anything
  the branch added; *(b) disarm* — the whole corpus is swept against the tree about to
  ship, so an edit that stops an already-shipped sabotage from biting is caught by name.
  Both halves re-derive their own numbers (the new-patch set by set difference, each
  failing set by its own sweep — never inherited from a table). It is `git apply --check`
  only: about two minutes over <!--count:sabotages-->4,300+<!--/count--> patches, no compile and no DB, which is why it is affordable as an
  always-on gate. Nine commits disarmed a shipped sabotage before this existed; each was
  caught by a person deciding to look. `scripts/double_sweep_test.sh` (also in `ci.sh`)
  proves the sweep still goes red once per failure class, including a mutation that
  deletes its own coverage counter.
- **Destruction oracle for crypto-shred.** `mix samen.verify.no_plaintext_pii` runs as a
  separate OS process across every tier (domain rows, vault, audit events, rollups, Oban
  args, the KMS store) and attests that a shredded subject is unrecoverable — the erasure
  game-day regenerates and re-verifies this on every driftwood `ci.sh` run.
- **Generative proof in the root gate.** `./ci.sh` doesn't just test the substrate — it
  *generates* a fresh app, runs the app's entire gate, seeds it, boots it, HTTP-probes its
  routes, and drives sabotages against the generated gate to prove it is non-vacuous.
- **AC-mapped gate reports.** Every workstream's adversarial gate is written up in `docs/`
  (`gate-ws-*.md`, `gate-*.md`): each acceptance criterion mapped to a named covering test,
  suite counts reproduced, sabotages re-flipped. They are dated records of the first months, up to the F1–F7 burn-down gate
  [docs/gate-burndown.md](docs/gate-burndown.md); since then the checks of each pull request are the record.
- **Mutation gate — the converse question.** A sabotage corpus proves the guarantees the repo
  *claims* are still guarded, but every sabotage is a claim someone thought to make, so it can
  never report what it is missing. `scripts/mutate.sh` (ADR-049) closes that: it enumerates
  mutation sites **mechanically from the AST** over four operator families (`==`/`!=`, `>`/`>=`,
  `and`/`or`, `true`/`false` — the shapes these mechanisms actually fail in) and requires each
  mutant to be killed by that file's **owning** tests only, so a kill is attributed by
  construction rather than counted:

  ```
  SAMEN_MUTATION=1 ./ci.sh          # the tier-1 chokepoint/guard watch-list
  scripts/mutate.sh --changed       # just the mutants your diff touches
  ```

  A surviving mutant fails the run unless it carries a **content-pinned** ledger entry — one that
  hashes the source line it excuses, so editing that line expires the exemption, and an exemption
  whose mutant is now killed fails the gate as obsolete. `--emit-patches` writes each survivor as
  a sabotage-format patch, so a mechanically-found hole gets **promoted** into a permanent
  hand-named guarantee. The gate's own self-test pins the three ways a mutation gate
  lies (scoring everything as killed, scoring a compile breakage as a kill, scoring mutants
  against an already-red baseline) and runs unconditionally. Its first run over the eight guard
  modules killed 42 of 61 mutants and closed six real holes with tests — among them a
  `Pii.Classification.pii?/1` that could be fully **inverted** with nothing noticing.

What runs, and where to see it pass (test totals are not copied here: they change with every merge, and the checks of
the [latest pull requests](https://github.com/ckluis/samen/pulls?q=is%3Apr+is%3Amerged) are the current result):

| Check | Runs |
|---|---|
| test suites of `samen_core`, `samen_web`, `demo`, `driftwood`, `pawchart` and the adapter packages | every pull request |
| sabotage harness | the patches a change touches on every pull request; all <!--count:sabotages-->4,300+<!--/count--> nightly |
| mutation gate (tier 1) | the watch-listed files a change touches on every pull request; the whole watch-list nightly (`scripts/mutate.sh --list` prints it) |
| mutation gate self-test | every change to the gate, including the negative controls that prove it can report a survivor |

## Getting started

Prerequisites: Elixir 1.20.4 / OTP 29.1.1 or newer (`.tool-versions`; `scripts/toolchain_check.sh` verifies),
`node` on `PATH` (one `samen_web` test runs the client script under it), and a local PostgreSQL **with the `pgvector` extension** that accepts your `$USER` with an empty password on
localhost (the generated configs hardcode that; there is no `DATABASE_URL` in dev/test). Run `mix deps.get` in
`samen_core` once before the generator. [docs/guides/getting-started.md](docs/guides/getting-started.md) has the exact
list, and `mix samen.doctor` prints the adapter-readiness table. All commands start from the repo root.

Generate a new vertical app and run its gate:

```bash
cd samen_core
mix samen.gen.app --module Harbor --prefix hb --abbrev hrb
cd ../harbor
MIX_ENV=test bash ci.sh
```

That is a running product — people with sign-in, one authored resource with a
vaulted PII field, a token-blind aggregate, notifications, feature flags, an operator
workspace, and a deny-by-default `/api/v1` JSON:API — passing its own <!--count:gate_steps_app_api-->19<!--/count-->-step verifier gate
on the first run, with zero hand-edits. Boot it:

```bash
mix setup
MIX_ENV=dev mix harbor.seed
mix phx.server
```

`mix setup` prints the demo account's email and a generated password; sign in with them at `/login`, with no mail and no code.
Then open `http://localhost:4050` (`/` is the signed-out page with Sign in and Create account, `/home` is where a signed-in
person lands, and `/healthz` is the liveness probe).

To run the whole foundry gate (spikes + kernel + both generative probes + framework + all
three verticals — takes minutes, must end `ROOT CI: ALL PASSED`):

```bash
bash ci.sh
```

The full zero-to-first-feature walkthrough — adding a second scope and resource with
`mix samen.gen.scope` / `mix samen.gen.resource`, then bending the API contract to watch the
gate flip — is [docs/guides/getting-started.md](docs/guides/getting-started.md). Every fenced
command in this README and that tutorial is verified against the CI probes' executed set by
`samen_core/test/doc_commands_test.exs`: an aspirational command fails the build.

## Repo map

| Path | What it is |
|---|---|
| `samen_core/` | The kernel: vault + crypto-shred, masking, policies/RBAC, catalog, audit, `samen.verify.*` verifier tiers, and the generators |
| `samen_web/` | The framework web layer: tenant + operator plane mount macros, the UI kit, masked rendering, and the mountable product surfaces (CRM/Billing/Support/Marketing/Files/CSV/Search/Settings/chat) |
| `demo/` | The API-only dogfood host — canonical Identity policy-matrix / red-path references |
| `driftwood/` | Reference vertical: freight — the deepest gate, including the crypto-shred game-day |
| `samen_stripe/`, `samen_postmark/`, `samen_ses/`, `samen_resend/`, `samen_anthropic/`, `samen_kms_aws/` | The adapter packages, one for each provider; the kernel names none of them |
| `pawchart/` | Reference vertical: veterinary — the framework's domains plus a hand-authored clinic UI on top |
| `spikes/` | The mechanism spikes (s00–s07) that de-risked the kernel; still run by root `ci.sh` |
| `docs/` | ADRs (`docs/adr/`), guides (`docs/guides/`), the gate reports (`docs/gate-*.md`), the roadmap (`docs/saas-gap-roadmap.md`), and an archived long-form design variant (`docs/archive/samen-foundry.html`) |
| `scripts/` | `sabotage.sh` + every committed sabotage patch (<!--count:sabotages-->4,300+<!--/count--> today, growing every phase), and the ADR-049 mutation gate (`mutate.sh`, `mutation_lint.sh`, `mutation_selection_test.sh`, `mutation/`) |
| `ci.sh` | The root gate: everything above, in sequence, fail-fast |

## Docs

- [Docs index](docs/README.md) — the front door to everything under `docs/`, grouped
- [Getting started — zero to first feature](docs/guides/getting-started.md)
- [Upgrading an app built on samen](docs/upgrade/README.md) — how upgrading works today, the guides from `v0.1.0`, `v0.9.0` and `v1.0.0`, and a prompt for your AI agent
- [Cookbook](docs/guides/cookbook.md) — task recipes
- [Gate-failure index](docs/guides/gate-failures.md) — what each gate step means when it goes red
- [Generators](docs/guides/generators.md) · [Scope authoring](docs/guides/scope-authoring.md)
- [LLM grounding](docs/guides/llm-grounding.md) — the machine-readable schema dictionary
- [Claim-evidence parity](docs/claim-evidence.md) — every claim mapped to its proof
- [Compliance & GDPR/SOC 2 story](docs/compliance-story.md) — the honest control-posture split (day-one-from-Samen vs operator responsibility); **not** a certification
- [Outward-claim sweep](docs/claim-sweep.md) — the claim→evidence audit of the landing page, README, and compliance docs
- [ADRs](docs/adr/) — every load-bearing decision
- [The landing page](index.html) — open in a browser

## Status & caveats

Read this before assuming anything about production-readiness.

- **This is an internal foundry, built by one builder working with AI agents.** It is not a
  hosted product and not a package on Hex: an app takes a release by its git tag. What an app builds on
  [keeps working within 1.x](docs/compatibility.md), from 1.0.0 on; an earlier release promises nothing. It comes without support. The releases are in the [changelog](CHANGELOG.md).
- **Some infrastructure is locally simulated.** Neon PITR drills, AWS KMS, S3 Object Lock, ClickHouse ClickPipes, live Stripe keys, Fly deploys
  and an agent run with a real model are **operator TODOs**: they were never run here. The commands for most of them are in
  [real-accounts.md](docs/runbooks/real-accounts.md).
  The local runs (the two key stores on a local Postgres, a local PITR harness) exercise the same load-bearing
  invariants, and the numbers they produce (RTO/RPO targets, detection latency) are labeled
  as sims/proxies where they appear.
- **Fail-honest by design.** An unconfigured or unimplemented adapter never returns success
  for work it did not do — it returns `{:error, :not_configured | :not_implemented}`.
  Generated deploy artifacts (ADR-024) are fail-closed: a missing secret raises and names
  itself; there is no turnkey "just run `fly deploy`".
- **The product surfaces vary in depth.** The security/governance kernel is as deep as the
  gates claim; some product surfaces are honestly-labeled first cuts. The
  [gap roadmap](docs/saas-gap-roadmap.md) ranks what is shipped versus what remains.

## License

See [LICENSE](LICENSE).
