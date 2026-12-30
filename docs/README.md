# Docs index

The front door to `docs/`. It has two halves. **Part 1 — using Samen** (guides, concepts, ADRs, runbooks, reference)
is what you read to build and operate a product. **Part 2 — project history** (gate reports, build logs, workstream
plans, research) is the record of how the foundry was built: useful for archaeology, never required reading, and not
maintained as reference. If a doc you are about to follow lives in Part 2 or in `archive/`, treat it as a historical
record, not as instructions.

# Part 1 — Using Samen

## Start here

- [Getting started](guides/getting-started.md) — zero to first feature: generate an app,
  tour it, add a scope + resource, bend the API contract and watch the gate flip.
- [Upgrading an app built on samen](upgrade/README.md) — how upgrading works today, the guides from `v0.1.0` and `v0.9.0`, and a prompt to give your AI
  coding agent.
- [What a version of Samen promises](compatibility.md) — what keeps working within 1.x, what does not, and the list that holds it.
- [Two-plane + masking concepts](concepts/two-plane-masking.md) — the tenant/operator plane
  model and the PII masking mechanism, explained before you read the ADRs that specify them.
- [Glossary](concepts/glossary.md) — one line per bespoke term (plane, scope, mount, vault class, catalog, verifier,
  sabotage, ledger, abbrev registry, …), each pointing at its ADR; read it when a word in the code is unfamiliar.
- [ADR index](adr/README.md) — every accepted architecture decision, one line each.
- [Cookbook](guides/cookbook.md) — task recipes (add a scope, bend billing, ramp a flag, mount
  the operator cockpit, add a vaulted field, expose an API field, scaffold CRUD, run a
  crypto-shred, write a sabotage patch, mount surfaces in a fresh vertical).

## Guides (`docs/guides/`)

| Doc | What it is |
|---|---|
| [getting-started.md](guides/getting-started.md) | The generated-app-first tutorial: `mix samen.gen.app` → tour → add a scope/resource → bend + watch the gate flip. |
| [cookbook.md](guides/cookbook.md) | Task-shaped recipes, each citing the exact generator command / framework macro and the shipped file it's verified against. |
| [generators.md](guides/generators.md) | How `mix samen.gen.app` / `gen.scope` / `gen.resource` work, the `--modules` mountable-surface menu, the abbrev registry coupling, and the generator's own red paths. |
| [languages.md](guides/languages.md) | A second language in an app: how to write a text, the files to translate, and what to do after an update. |
| [row-security.md](guides/row-security.md) | A second lock in the database: Postgres gives a query the rows of one organization. How to turn it on, the two database users, what it costs. |
| [scope-authoring.md](guides/scope-authoring.md) | The fan-out template for authoring a new universal scope (or a vertical scope) — the pattern Identity established and every other scope copies. |
| [llm-grounding.md](guides/llm-grounding.md) | How an LLM agent (or a human driving one) authors a resource on Samen, grounded in the machine-readable catalog. |
| [gate-failures.md](guides/gate-failures.md) | Error message → which verifier fired → what it means → the fix, for every `samen.verify.*` task plus the drift check. |
| [ai-quickstart.md](guides/ai-quickstart.md) | The AI plane (ADR-043): from the keyless deterministic lane to one real model result in two steps. |
| [vault-class-extension.md](guides/vault-class-extension.md) | Adding a new `pii_*` vault class (scalar or composite): the file-enumerated recipe, since there is no central registry. |
| [enrichment-seam.md](guides/enrichment-seam.md) | The external data-provider adapter contract for CRM enrichment (mirrors the delivery-provider pattern). |
| [mailbox-seam.md](guides/mailbox-seam.md) | Wiring a real two-way CRM email sync: what `samen_core` owns and what you bring (no IMAP/Gmail connector ships). |
| [sso-saml-seam.md](guides/sso-saml-seam.md) | SSO: OIDC is built; SAML is a documented extension seam with a fixed boundary. |
| [stripe-tax.md](guides/stripe-tax.md) | Enabling Stripe Tax and what Samen mirrors from the provider's invoice (Samen never computes tax). |
| [byo-esp.md](guides/byo-esp.md) | Wiring real outbound email delivery through the fail-honest `Samen.Delivery.Provider` boundary — or taking one of the adapter packages for Postmark, Resend and Amazon SES. |

## Concepts (`docs/concepts/`)

| Doc | What it is |
|---|---|
| [two-plane-masking.md](concepts/two-plane-masking.md) | Extracts and consolidates the two-plane (tenant/operator) model and the PII masking mechanism from ADR-009/ADR-010 into one reader-facing explainer, meant to be read before those ADRs. |

| [glossary.md](concepts/glossary.md) | The bespoke vocabulary in one place, with each term's ADR and the terms that are used in more than one sense. |

## ADRs (`docs/adr/`)

<!--count:adrs-->60+<!--/count--> architecture decisions (each with its status), indexed in [adr/README.md](adr/README.md) — grouped by
concern (vault/crypto-shred, scope packaging, the operator plane, then per-workstream:
WS-A/B/D/E, launch). Read the ADR itself before touching anything it governs.

## Runbooks (`docs/runbooks/`)

Operational procedures for a deployed Samen app.

| Doc | What it is |
|---|---|
| [break-glass.md](runbooks/break-glass.md) | The emergency reveal path for when the routine reveal would fail closed because the control-plane DB is unreachable. |
| [breach-notification.md](runbooks/breach-notification.md) | Contain → scope (via the hash-chained audit trail) → remediate a suspected unauthorized-access incident. |
| [secrets-rotation.md](runbooks/secrets-rotation.md) | Rotation procedures for the fail-closed secret set a deployed app reads at boot (`DATABASE_URL`, `SECRET_KEY_BASE`, KMS config, webhook HMAC secret). |
| [rollback.md](runbooks/rollback.md) | Reverting a bad release (code/config) via Fly — not a data-loss recovery path (that's `pitr-gameday.md`). |
| [pitr-gameday.md](runbooks/pitr-gameday.md) | The quarterly PITR / reverse-migration game-day drill script, plus the local-simulation evidence actually run in this environment. |
| [beam-introspection.md](runbooks/beam-introspection.md) | The wedged-process runbook: guarded remote console, `Process.info` + stacktrace, Oban/Ecto pool checkout handlers, the on-call decision tree. |
| [backup-cadence.md](runbooks/backup-cadence.md) | Proving a backup is restorable, not merely taken: the operator cadence + game-day drill around `Samen.Backup.Verification`. |
| [real-accounts.md](runbooks/real-accounts.md) | The checks that need a real account (Neon, AWS S3 and KMS, Fly.io, Anthropic): the commands, and what counts as done. Not run here. |
| [multinode-oban-proof.md](runbooks/multinode-oban-proof.md) | Showing the Oban substrate is safe on multiple nodes (no double execution, uniqueness, failover) on two local BEAM nodes. |
| [session-replay.md](runbooks/session-replay.md) | Turning session replay on for one tenant org, watching a replay, what the viewer sees, and retention (ADR-052). |
| [alerts.md](runbooks/alerts.md) | The alert catalog for a deployed app, with event-based fallbacks for the metrics-off default posture. |

## Reference

| Doc | What it is |
|---|---|
| [ci.md](ci.md) | CI for agents and humans: the `scripts/ci` driver (`quick`/`pr`/`full`), the step manifest, caching, budgets, troubleshooting. |
| [compliance-story.md](compliance-story.md) | The GDPR / SOC 2 control posture: what the substrate gives you and what stays yours (not a certification). |
| [launch-checklist.md](launch-checklist.md) | The bounded list of operator tasks between "boots on localhost" and "a paying tenant logs in tomorrow". |
| [observability-guide.md](observability-guide.md) | Metrics / tracing / logging wiring and the documented operator TODO (a real OTLP exporter). |
| [claim-evidence.md](claim-evidence.md) | Every load-bearing claim mapped to the test, verifier or probe that proves it. |
| [claim-sweep.md](claim-sweep.md) | The same discipline applied to the outward face: landing page, README, SECURITY.md. |

# Part 2 — Project history (not reference)

## Gap discovery (`docs/gap-discovery/`)

The four lenses the roadmap (`saas-gap-roadmap.md`) was built from — each is "what's still
missing," not a build report.

| Doc | What it is |
|---|---|
| [builder-dx.md](gap-discovery/builder-dx.md) | The experience of a developer building a *new* SaaS product on Samen — gaps between `mix samen.gen.app` and a shipped feature. |
| [operator.md](gap-discovery/operator.md) | The experience of SaaS-company staff *running* a product on Samen — support, incidents, flags, revenue, analytics. |
| [end-user.md](gap-discovery/end-user.md) | The experience of a tenant's end-users actually using a product built on Samen, benchmarked against world-class B2B UX. |
| [harden-existing.md](gap-discovery/harden-existing.md) | Depth-vs-claim gaps, carried residues, and soft spots in the already-built foundry — not net-new modules. |

## Gate reports (`docs/gate-*.md`, `docs/gate-ws-*.md`)

Every phase/workstream's adversarial review, written up: acceptance criteria mapped to named
covering tests, suite counts, sabotages re-flipped. Chronological (phase gates first, then
per-feature and per-workstream gates):

`gate-0-report.md` … `gate-6-report.md` (the six phase gates) · `gate-ui-report.md` ·
`gate-samen-web.md` (ADR-009) · `gate-operator-plane.md` (ADR-010) · `gate-inherited-modules.md`
· `gate-crm-enrich.md` (ADR-011) · `gate-crossplane-chat.md` (ADR-012) ·
`gate-demo-coherence.md` (ADR-013) · `gate-ws-a.md` · `gate-ws-b.md` · `gate-ws-d.md` ·
`gate-ws-e.md` — the last four are the newest and cover the most ground.

## Workstream design + build-plan pairs (`docs/ws-a/`, `ws-b/`, `ws-d/`, `ws-e/`)

Each workstream folder has a `design.md` (the spec, ADR-grounded) and a `build-plan.md` (the
serialized, session-sized execution plan). WS-A = "Product Reality" (ADR-014/015/016), WS-B =
"Operator Cockpit v1" (ADR-017–021), WS-D = "Builder Joy" (ADR-022–024), WS-E = "Table Stakes
UX" (ADR-026–030).

## Build / verification reports (root of `docs/`)

Point-in-time reports from when a feature landed — read for "how was this actually built and
proven," not as ongoing reference:

- **samen_web extraction (ADR-009):** `samen-web-design.md`, `samen-web-build.md`, `rewire-driftwood.md`, `mount-reuse-report.md`.
- **Operator plane (ADR-010):** `operator-plane-build.md`, `mount-operator-driftwood.md`.
- **CRM enrichment (ADR-011):** `crm-detail-timeline.md`, `crm-marketing-outreach.md`, `crm-enrich-fixes.md`.
- **Cross-plane chat (ADR-012):** `012a-object-unfurl.md`, `012b-crossplane-chat.md`, `012c-mount-crossplane-chat-driftwood.md`.
- **Demo coherence (ADR-013):** `013-demo-coherence-build.md`, `seed-5-tenants.md`.
- **CDC / analytics:** `cdc-analytics-tier.md` (the optional ClickHouse mirror), `free-text-pii-residue.md` (the honest residue in freeform-text PII defense).

## Process / planning record

- [plan.md](plan.md) — the original v1 implementation plan (Phase 0–6), superseded in detail by everything shipped since but still the map of the phase structure.
- [saas-gap-roadmap.md](saas-gap-roadmap.md) — the ranked roadmap of what a SaaS needs that Samen under-serves; source for the WS-A/B/D/E workstreams.
- [risk-register-final.md](risk-register-final.md) — the Gate 6 refresh of the original risk register (R1–R15) against everything built.
- [pre-pr-dogfood-remediation.md](pre-pr-dogfood-remediation.md) — the SaaS-readiness pre-PR whole-product dogfood (8 personas, all tiers/roles): 17 findings, the 7 remediation batches + 3 post-PR cleanup items that closed them, each independently verified; the tracked pointer to the gitignored `_orch/` evidence.
- [extraction-retro.md](extraction-retro.md) — the Rule-of-Three retro on what Driftwood forced into the framework (feeds ADR-005/006/007).

## Archive (`docs/archive/`)

`next-session-brief.md` — a 2026-07-16 orchestration prompt for a fresh agent session. **Historical and superseded**: it tells agents to background `ci.sh`, which `CLAUDE.md` and `ci.md` forbid. `samen-foundry.html` / `samen-foundry.txt` — the original canonical combined vision doc
(2026-06-23) that `plan.md` and the early ADRs cite as source of truth. Superseded as a build
reference by the ADRs + shipped code, kept for provenance.

## Root-level references

- [../README.md](../README.md) — the repo's front door: the honest hero claim, the claim
  table, architecture, the verification story, getting started.
- [../index.html](../index.html) — the full design story as a standalone page.
