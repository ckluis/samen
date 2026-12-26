#!/usr/bin/env bash
# Demo CI gate — exactly the §runs 3 gate:
#   mix compile --force --warnings-as-errors &&
#   schema.dict.json drift check (B3 / Gate-1 F5) &&
#   samen.verify.catalog_meaning (ADR-043 §8a: described catalog, strict) &&
#   samen.verify.catalog_parity &&
#   samen.verify.prefixes &&
#   samen.verify.pii_reads &&
#   samen.verify.pii_classify &&
#   samen.verify.no_plaintext_pii
#
# Plus the additive Phase-2 verifier steps:
#   samen.verify.migrations   (T2.4 expand down/0)
#   samen.verify.sink_schema  (T2.7 J2 wide-event/span allow-list)
#   samen.verify.metric_labels (T2.8 bounded-cardinality label-lint; Gate-2 F2.3)
#   samen.verify.vault_declared_parity (F3.1 de-vault backstop; pii_* column ⇄ route)
#   samen.verify.tnt_catalog  (T3.8 Tier-1 + T3.9 Tier-2 catalog parity)
#   samen.verify.tnt_boundary (T3.9 one-way boundary: no system→tnt_record ref)
#   samen.verify.same_org_fk  (F3.5 same-org-FK guard on every org-scoped belongs_to)
#
# T1.9 acceptance: every verifier must pass on the demo.
# Exit: 0 = all green, non-zero = first failure.

set -euo pipefail

# Gate-1 F3: run the gate against the canonical env. The verifiers query a live
# DB (catalog_parity, prefixes, no_plaintext_pii); MIX_ENV=test targets demo_test,
# which the test harness migrates and which carries the intentional shadow columns.
# Respect a caller-provided MIX_ENV (root ci.sh already sets it) but default to test
# so a direct `bash demo/ci.sh` is green without extra env setup.
export MIX_ENV="${MIX_ENV:-test}"

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DEMO_DIR"

echo "==> demo CI gate: starting (MIX_ENV=$MIX_ENV)"

# 1. Compile
echo "--- step 1/18: mix compile --force --warnings-as-errors"
mix compile --force --warnings-as-errors
echo "    PASSED"

# 1a. Migrate (A4 gate P2: catalog_parity queries the live DB, so the gate must
#     not depend on `mix test` having run first to apply pending migrations —
#     a stale DB reports fresh tables as ghosts).
#     The reviewed non_pii! row pii_classify asks for (step 5) is registered here too.
echo "--- step 1a/18: mix ecto.migrate + register non_pii!"
mix ecto.migrate --quiet
mix run -e '{:ok, _} = Demo.Repo.start_link(); :ok = Demo.MarketingScope.NonPiiSetup.register_all()'
echo "    PASSED"

# 1b. schema.dict.json drift check (Gate-1 F5 / plan B3).
#     Regenerate into a temp file and diff against the committed copy.
#     Fails CI if the schema has changed without updating the committed artifact.
#     This gives C4 pii_classify a real new-column baseline so existing demo
#     columns are treated as pre-existing (not flagged as all-new).
echo "--- step 1b/18: schema.dict.json drift check"
COMMITTED_DICT="$DEMO_DIR/schema.dict.json"
FRESH_DICT="$(mktemp "${TMPDIR:-/tmp}/samen_schema_dict.XXXXXX")"
trap 'rm -f "$FRESH_DICT"' EXIT

mix samen.catalog.dump --output "$FRESH_DICT"

if ! diff -q "$COMMITTED_DICT" "$FRESH_DICT" > /dev/null 2>&1; then
  echo "    FAILED: schema.dict.json is stale — run 'mix samen.catalog.dump' and commit the result."
  echo "    If you added a column, run 'mix samen.verify.pii_classify --baseline schema.dict.json' first: it names one that belongs in the vault."
  echo "    Diff:"
  diff "$COMMITTED_DICT" "$FRESH_DICT" || true
  exit 1
fi
echo "    PASSED (schema.dict.json matches regenerated output)"

# 1c. catalog_meaning (ADR-043 §8a): every catalogued table and field is described, with description quality and
#     synonym rules enforced. The check is strict: there is no list of exceptions (an app that adopted it with undescribed
#     tables has one, `catalog_meaning.baseline`, which only shrinks). It reads compile-time metadata only — NO database.
echo "--- step 1c/18: mix samen.verify.catalog_meaning (catalog meaning, strict)"
mix samen.verify.catalog_meaning
echo "    PASSED"

# 2. C1 catalog_parity
echo "--- step 2/18: mix samen.verify.catalog_parity"
mix samen.verify.catalog_parity
echo "    PASSED"

# 3. C2 prefixes
echo "--- step 3/18: mix samen.verify.prefixes"
mix samen.verify.prefixes
echo "    PASSED"

# 4. C3 pii_reads
echo "--- step 4/18: mix samen.verify.pii_reads"
mix samen.verify.pii_reads
echo "    PASSED"

# 5. C4 pii_classify — uses schema.dict.json as baseline so existing columns
#    are recognised as pre-existing (not re-flagged as new).
echo "--- step 5/18: mix samen.verify.pii_classify"
mix samen.verify.pii_classify --baseline "$COMMITTED_DICT"
echo "    PASSED"

# 6. C5 no_plaintext_pii
echo "--- step 6/18: mix samen.verify.no_plaintext_pii"
mix samen.verify.no_plaintext_pii
echo "    PASSED"

# 7. T2.4 expand-migration down/0 CI check: every :expand migration's down/0 is
#    exercised in a throwaway scratch DB (created + dropped by the task). Fails
#    closed if any expand's down is missing/broken/non-reversible.
echo "--- step 7/18: mix samen.verify.migrations (expand down/0 check)"
mix samen.verify.migrations --min-expand 1
echo "    PASSED"

# 8. J2 sink-schema allow-list check (T2.7): every wide-event/span field must be a
#    bounded ID / token / enum / number. Fails on any free-string/untyped field —
#    the laundered-leak backstop the layered privacy design (C3 + J2) promises.
echo "--- step 8/18: mix samen.verify.sink_schema (J2 wide-event/span schema) + replay_schema (ADR-052 P2 frame schema) + signals_no_pii"
mix samen.verify.sink_schema
mix samen.verify.replay_schema
mix samen.verify.signals_no_pii
echo "    PASSED"

# 9. T2.8 metric label-lint (Gate-2 F2.3): every Telemetry.Metrics definition must
#    use only bounded label dimensions. Fails on any raw org_id/actor_id/subject_id
#    tag (unbounded Prometheus cardinality). This is the "CI label-lint" the T2.8
#    acceptance names — now actually gated, not just unit-tested.
echo "--- step 9/18: mix samen.verify.metric_labels (T2.8 bounded-cardinality labels)"
mix samen.verify.metric_labels
echo "    PASSED"

# 9b. B-OBAN worker-queue ⊆ configured-queue parity. Discovers every queue enqueued
#     to by a compiled Oban.Worker (hand-written AND AshOban-generated trigger
#     workers/schedulers, via the __opts__/0 callback) and asserts each has a
#     producer in this host's RESOLVED runtime Oban config. A job on an unconfigured
#     queue does NOT fail — it sits `available` forever with no error, no retry and
#     an empty DLQ, while the enqueuing surface reports success. Fails CLOSED on
#     empty discovery so it can never pass vacuously.
echo "--- step 9b/18: mix samen.verify.oban_queues (B-OBAN worker/queue parity)"
mix samen.verify.oban_queues
echo "    PASSED"

# 10. C6 vault-declared-parity (Phase-3 review fix F3.1): every physical column
#     matching the vault storage shape `pii_<abbrev>_<name>` must have a matching
#     declared pii_attribute route. Fails closed on a DE-VAULTED free-text 🔒 field
#     (pii_smg_body / pii_pnt_rendered_body / pii_pwh_signing_secret left in the DB
#     while the resource dropped the vault route) — the exact gap C4 pii_classify
#     misses because those logical names aren't in its heuristic token-list.
echo "--- step 10/18: mix samen.verify.vault_declared_parity (F3.1 de-vault backstop)"
mix samen.verify.vault_declared_parity
echo "    PASSED"

# 11. T3.8 Tier-1 custom-field catalog parity: tnt_field ⇄ tam_table (no orphan
#     custom field on a ghost table) + bag keys ⇄ tnt_field (no INVISIBLE custom
#     field — a jsonb bag key with no tnt_field row is an uncatalogued custom
#     field, the "customization that rotted past the catalog" failure the
#     validated-at-write change prevents; this is the durable CI backstop that
#     also catches a raw-SQL write that bypassed Ash).
echo "--- step 11/18: mix samen.verify.tnt_catalog (T3.8 Tier-1 + T3.9 Tier-2 catalog parity)"
mix samen.verify.tnt_catalog
echo "    PASSED"

# 12. T3.9 one-way boundary: no demo system resource declares a relationship INTO
#     tnt_record, and no FK targets a tenant-regime table (tnt_record/tnt_object).
#     The tenant regime references OUT to system rows as validated opaque IDs,
#     never the reverse. Compile-time enforced per-resource by
#     Samen.Verifiers.TntBoundary; this is the whole-app CI backstop.
echo "--- step 12/18: mix samen.verify.tnt_boundary (T3.9 one-way boundary)"
mix samen.verify.tnt_boundary
echo "    PASSED"

# 13. C6 api_contract verifier (T3.12): diffs the live public API surface against
#     the committed `api_contract.v1.json` snapshot. Fails closed on ANY un-versioned
#     STRUCTURAL break: removed/renamed field, narrowed type, dropped route, new
#     required arg. Additive changes pass (new field, new route, new optional arg).
#     Semantic breaks (same shape, changed meaning) are explicitly out of scope per
#     the vision doc — each diagnostic states this note.
#     Re-snapshot intentional versioned changes with:
#       mix samen.verify.api_contract --version v1 --update
echo "--- step 13/18: mix samen.verify.api_contract --version v1 (C6 structural break check)"
mix samen.verify.api_contract --version v1 --snapshot "$DEMO_DIR/api_contract.v1.json"
echo "    PASSED"

# 13a. The committed OpenAPI document (openapi.v1.json) is the one the API has now: any difference fails. Every protected
#     field is in it as masked. After an intended change: the same command with --update instead of --file.
echo "--- step 13a/18: mix samen.verify.openapi --version v1"
mix samen.verify.openapi --router DemoWeb.Api.Router --version v1 --file "$DEMO_DIR/openapi.v1.json"
echo "    PASSED"

# 14. F3.5 same-org-FK guard: every tenant-plane org-scoped resource that declares a
#     belongs_to FK to an org-scoped target must carry a `Samen.Policy.SameOrgFk`
#     change covering that FK. Turns the scope-authoring guide §10 prose rule into a
#     gated invariant (Gate-3 §F3.5). Fails closed on an unguarded org-scoped FK —
#     matters most now that the operator plane's cross-tenant reach is going live.
echo "--- step 14/18: mix samen.verify.same_org_fk (F3.5 same-org-FK guard)"
mix samen.verify.same_org_fk
echo "    PASSED"

# 14a. read_scope (T132/S15): no `authorize?: false` read in this app's lib/ bypasses org scoping. The
#      ceiling is this app's exact `# authz-scope:` count; a new sanctioned read is a conscious change to it.
echo "--- step 14a/18: mix samen.verify.read_scope (read-scope lint)"
mix samen.verify.read_scope --max-sanctioned 1
echo "    PASSED"

# 14a2. The MCP tools generated from THIS app's JSON:API: no tool takes an actor/org/tenant identity argument, and the
#       `:mcp` registry is the generated vocabulary. samen_core has no JSON:API, so only a host can answer this.
echo "--- step 14a2/18: mix samen.verify.tool_actor_identity / tool_surface (generated MCP tools)"
mix samen.verify.tool_actor_identity
mix samen.verify.tool_surface
echo "    PASSED"

# 14b. ADR-046 §6 erasure_completeness (Phase-3 CAPSTONE): DISCOVER every out-of-DEK-envelope
#      residue from the LIVE schema (never schema.dict — it grandfathers, which is how
#      email_bidx shipped un-erasable) and ASSERT a registered subject_id-keyed erasure arm
#      reaches each: derived-linkable (_bidx) columns → blind_index tombstone; storage_key
#      blobs → file-blob delete; pii_declared custom bags → masking + define-time erasure
#      guard. Fails CLOSED on empty discovery (email_bidx + storage_key exist ⇒ non-vacuous).
echo "--- step 14b/18: mix samen.verify.erasure_completeness (ADR-046 §6 out-of-envelope residue coverage)"
mix samen.verify.erasure_completeness
echo "    PASSED"

# 14c. The same lint over the two other calls that pass by the tenant policy: a write with `authorize?: false`, and a raw
#      repo call (Ecto knows nothing of Ash policies). Each needs a written reason, `# authz-scope: <why>` above it or
#      `# authz-scope-file: <why>` once in a file made of them; the ceilings are the exact counts.
echo "--- step 14c/18: mix samen.verify.read_scope (writes and raw repo calls)"
mix samen.verify.read_scope --max-sanctioned-writes 22 --max-sanctioned-raw 6
echo "    PASSED"

# 14d. Every Ash resource of this app is registered, declared with `use Samen.Resource`, narrowed to its tenant by policy,
#      bounded by API-key scopes when it is served, and open to no lower role than a viewer to read and a member to write. An exception is a reason in `config :samen_core, :ungoverned_resources`.
echo "--- step 14d/18: mix samen.verify.resources (no ungoverned resource)"
mix samen.verify.resources --role-floors
echo "    PASSED"

# 14e. A callback of a framework behaviour (a delivery provider, a file store, ...) whose whole body is a literal ok reports
#      work it did not do. An exception is a comment above the clause: `# adapter-ok: <why>`.
echo "--- step 14e/18: mix samen.verify.adapters (no adapter that only says ok)"
mix samen.verify.adapters
echo "    PASSED"

# 14g. What the app serves of a suite of the framework stops when the suite is switched off (`Samen.Suites`): each resource, page
#      and API path of it asks first, and each worker and action of the framework names its suite.
echo "--- step 14g/18: mix samen.verify.suite_gates (whatever belongs to a suite asks for it)"
mix samen.verify.suite_gates
echo "    PASSED"

echo "--- step 14h/18: mix samen.verify.text (no new text for people outside Gettext)"
mix samen.verify.text
echo "    PASSED"

# 15. C7 no_pii_columns: the token-blind aggregate plane (T4.2) must have NO pii_
#     columns at all. Whole-app backstop to the compile-time NoPiiColumns verifier +
#     transformer: (a) re-runs the C7 rules on every `use Samen.Aggregate.Resource`
#     resource (fails on a pii_attribute / vault / pii_-shaped column / relationship
#     reaching a PII-bearing resource), and (b) asserts via information_schema that
#     each aggregate projection table physically contains no pii_ column. This is the
#     "pii_ columns physically don't exist" claim asserted against the LIVE database.
echo "--- step 15/18: mix samen.verify.no_pii_columns (C7 token-blind aggregate plane)"
mix samen.verify.no_pii_columns
echo "    PASSED"

# 15b. B5 no_pan_columns (ADR-038 §3.5; T23): NO resource/table ANYWHERE (not just the
#      aggregate plane — every plane) may carry a PAN/CVC-shaped column. Whole-app
#      backstop to the compile-time NoPanColumns verifier+transformer (base-wired into
#      EVERY Samen resource): (a) re-runs the shape rule on every resource in every
#      configured domain, (b) asserts via information_schema that every resource's
#      physical table carries no PAN/CVC-shaped column — the "no PAN column ANYWHERE"
#      claim asserted against the LIVE database.
echo "--- step 15b/18: mix samen.verify.no_pan_columns (B5 no-PAN invariant)"
mix samen.verify.no_pan_columns
echo "    PASSED"

# 16. T4.5 aggregate-privacy floors gate: every aggregate-plane resource must declare a
#     fail-closed cohort spec (aggregate_cohort_spec/0) so the k-anonymity + l-diversity
#     floors are ENFORCEABLE on it. A new cross-tenant projection that forgot its cohort
#     spec fails closed only at read time (:no_cohort_spec) — this turns "every aggregate
#     cell is floor-protected" into a gated invariant. It gates the ENFORCED floor only;
#     the cross-query budget / DP layer is posture under construction (plan T6.6) and is
#     deliberately NOT gated here (the query-budget ledger is a WARN-not-enforce scaffold).
echo "--- step 16/18: mix samen.verify.aggregate_privacy (T4.5 k-anon/l-div floor cohort specs)"
mix samen.verify.aggregate_privacy
echo "    PASSED"

# 16b. ADR-043 §3.4 (T65) ai_prompt_masking — the STRUCTURAL half of the INV-7 (no-PII-egress)
#      gate: (b) no vault-routed field is embeddable (grants never unlock embedding, §7.2),
#      (c) no managed Prompt template body embeds a `vt_` vault token (§7.5). The RUNTIME half
#      (the permanent canary red-team across EG1–EG6, RP-AI-9/10) runs under samen_core's
#      `mix test` gate. Both are sabotage-refutable (scripts/sabotages/44-*).
echo "--- step 17/18: mix samen.verify.ai_prompt_masking (T65 INV-7 no-PII-egress structural gate)"
mix samen.verify.ai_prompt_masking
echo "    PASSED"

# 17. T4.6 ADVERSARIAL SUITE (test/adversarial/, tagged :adversarial). The consolidated
#     Phase-4 attack matrix, run as durable CI: (1) impersonation bypass matrix — every
#     egress (LiveView / JSON / webhook / CSV-iodata / logs / error messages) under an
#     impersonation session shows ••••/absent; (2) reveal-grant abuse — self-approval
#     (DB CHECK + policy), expired grant, renew-in-place, grant-row/audit-chain tamper,
#     requestor-approver collusion (documented residue, ASSERTED audit-visible);
#     (3) aggregate differencing + k-anon/l-div bypass (filters, includes, repeated
#     queries); (4) audit tamper (edit/delete/rewrite vs chain + WORM anchor);
#     (5) break-glass abuse (budget breach → auto-suspend, KMS-down bypass fails closed,
#     local-entry tamper); (6) crypto-shred completeness against the CONTROL-PLANE tiers
#     (aud_chain event survives post-shred, subject ciphertext undecryptable; the
#     post-shred destruction oracle passes on a control-plane-seeded subject — this is
#     the "extend the oracle run in CI" assertion). Every case carries a POSITIVE CONTROL
#     so the denials are non-vacuous. Excluded from the default `mix test`; run here as
#     its own gate step via `--only adversarial`.
echo "--- step 18/18: mix test --only adversarial (T4.6 Phase-4 adversarial attack matrix)"
mix test --only adversarial --warnings-as-errors
echo "    PASSED"

echo ""
echo "==> demo CI gate: ALL PASSED"
