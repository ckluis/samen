import Config

# ADR-036 D1 / ADR-037 §5.2: AshMoney/ex_money wiring (CRM Opportunity / Billing
# Price Money attributes). No FX feature — the background exchange-rate poller
# stays off.
# Ash 3.32+ (CVE-2026-82752): string `min_length`/`max_length`, the `string_length`
# validation and `string_length/1` count UNICODE CODEPOINTS — how Postgres counts — so a
# length bound actually bounds the stored value. Grapheme counting (the old behaviour)
# lets one "character" carry an unbounded number of combining marks.
config :ash, default_string_length_count: :codepoints

config :ash, :known_types, [AshMoney.Types.Money]
config :ex_money, auto_start_exchange_rate_service: false

# Demo is a contact-manager dogfood app (T1.9).
# It uses samen_core as a path dep and exercises EVERY T1 feature.
config :demo,
  ecto_repos: [Demo.Repo],
  ash_domains: [Demo.Crm, Samen.Scopes.Identity, Samen.Scopes.Crm, Samen.Scopes.Billing, Samen.Scopes.Marketing, Samen.Scopes.Cms, Samen.Scopes.Support, Samen.Scopes.Work, Samen.Scopes.Calendar, Samen.Scopes.Docs, Samen.Scopes.Tags, Samen.Scopes.Locations, Samen.Scopes.SalesOps, Samen.Scopes.Approvals, Samen.Scopes.Primitives, Samen.Scopes.Analytics, Demo.Aggregate]

# The abbrevs of this app, in a file of its own (ADR-062); `mix samen.abbrev.reserve` writes it.
config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)

# samen_core verifiers (C1/C2/C3/C4/C5) discover domains from
# :samen_core :host_domains. Register the demo's domains here so the
# verifier tasks find the demo resources — including the mounted Identity
# scope (T3.1), the CRM scope (T3.2), the Billing scope (T3.3), the
# Marketing scope (T3.4), the CMS scope (T3.5), the Support scope
# (T3.6), the Primitives scope (T3.7 — resources catalogued in HOST's
# catalog, scanned by host's UNCHANGED verifiers, per ADR-004), and the
# SalesOps scope (F6+F7, T48 — Vendor + Lead, converting into Samen.Scopes.Crm).
config :samen_core, :host_domains, [Demo.Crm, Samen.Scopes.Identity, Samen.Scopes.Crm, Samen.Scopes.Billing, Samen.Scopes.Marketing, Samen.Scopes.Cms, Samen.Scopes.Support, Samen.Scopes.Work, Samen.Scopes.Calendar, Samen.Scopes.Docs, Samen.Scopes.Tags, Samen.Scopes.Locations, Samen.Scopes.SalesOps, Samen.Scopes.Approvals, Samen.Scopes.Primitives, Samen.Scopes.Analytics, Demo.Aggregate]

# ADR-058: the tables of Identity, Billing, Support, Primitives and Approvals came from this app's own mounts, and keep their names. This map says which of the
# framework's resources has which abbrev; a router or a stored name that says `Demo.PrimitivesScope` still means the suite.
# `json_api: true` publishes organisations, users and memberships; an API key's scopes keep the family `identity`.
config :samen_core, Samen.Scopes.Identity,
  adopted_from: Demo.Identity,
  json_api: true,
  prefixes: [
    org: "ido", user: "usr", membership: "mbs", role: "iro", api_key: "key", invitation: "inv",
    credential: "crd", auth_token: "atk", session: "ses", user_identity: "uid", login_failure: "dil"
  ]

config :samen_core, Samen.Scopes.Billing,
  adopted_from: Demo.BillingScope,
  prefixes: [
    customer: "bcu", subscription: "bsb", plan: "bpl", price: "bpr", invoice: "bin",
    payment: "bpy", usage: "bus", entitlement: "ben", subscription_event: "mov", usage_event: "bux"
  ]

config :samen_core, Samen.Scopes.Primitives,
  adopted_from: Demo.PrimitivesScope,
  prefixes: [notification: "pnt", notification_preference: "npr", file: "pfl", search_index: "psh", webhook: "pwh", feature_flag: "pff"]

config :samen_core, Samen.Scopes.Support,
  adopted_from: Demo.SupportScope,
  json_api: true,
  prefixes: [ticket: "stk", conversation: "scv", message: "smg", agent: "sag", sla: "ssl", macro: "smc", csat: "scs", csat_survey_token: "dsc"]

# The names are the defaults of this suite, but for the histories of a page, a post and a block.
config :samen_core, Samen.Scopes.Cms,
  adopted_from: Demo.CmsScope,
  prefixes: [
    page: "cpg", post: "cpt", block: "cbl", media: "cmd", navigation: "cnv", seo_meta: "csm",
    page_version: "cpv", post_version: "cvp", block_version: "cbv"
  ]

# The records any app keeps: the tables came from mounts of this app too.
config :samen_core, Samen.Scopes.Work, adopted_from: Demo.WorkScope, prefixes: [project: "wpj", task: "wtk"]
config :samen_core, Samen.Scopes.Calendar, adopted_from: Demo.CalendarScope, prefixes: [event: "dce"]
config :samen_core, Samen.Scopes.Docs, adopted_from: Demo.DocsScope, prefixes: [doc: "ddd", note: "ddn"]
config :samen_core, Samen.Scopes.Tags, adopted_from: Demo.Tags, prefixes: [tag: "dtt", tagging: "tdt"]
config :samen_core, Samen.Scopes.Locations, adopted_from: Demo.LocationsScope, prefixes: [location: "dll"]
config :samen_core, Samen.Scopes.Analytics, adopted_from: Demo.Analytics, prefixes: [product_event: "pae"]

# The scopes of sales: contacts and deals, vendors and leads, campaigns.
config :samen_core, Samen.Scopes.Crm,
  adopted_from: Demo.CrmScope,
  prefixes: [company: "cmp", person: "per", pipeline: "pip", opportunity: "opp", attachment: "att"]

config :samen_core, Samen.Scopes.SalesOps, adopted_from: Demo.SalesOps, prefixes: [vendor: "dsv", lead: "dsl"]

config :samen_core, Samen.Scopes.Marketing,
  adopted_from: Demo.MarketingScope,
  prefixes: [
    campaign: "mca", segment: "msg", subscriber: "msu", template: "mtp",
    send: "msn", email_event: "mee", suppression: "msp", consent_event: "mce"
  ]

config :samen_core, Samen.Scopes.Approvals, adopted_from: Demo.Approvals, prefixes: [approval: "daa"]

# WS-B / Phase B7 (ADR-021): wire the product-analytics capture seam.
#   * `Samen.Analytics.track/1` writes into the DEMO's `pae` ledger;
#   * every feature-flag variant assignment (design §3.4) flows to `track/1` via the
#     configured emitter — zero call-site changes (B5/B6 seam → B7 sink).
config :samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent
config :samen_core, Samen.FeatureFlags, emit: {Samen.Analytics, :track}

# T122: the `add_tag` automation action's generic F4 Tag/Tagging config seam: it says which
# subject resources `add_tag` targets via the generic mechanism, mapped to the
# host's `Tags.Tagging` module. Without this entry, `add_tag` against a Ticket
# would fall through to the retired array-attribute seam and honestly no-op
# with `{:error, :no_tag_surface}` (Ticket dropped its `tags` column, T46).
config :samen_core, :tags_scope_resources, %{Samen.Scopes.Support.Ticket => Samen.Scopes.Tags.Tagging}

# WS-A A4/A5 / ADR-035 §5 A10 — the kernel notification ENGINE wired to the demo's
# mounted Primitives resources (the ADR-014 SendWorker config convention: the kernel
# is mount-agnostic; the host names its concrete modules + repo). WITHOUT this,
# every source event (auth-lifecycle A10 fan-out included) best-effort NO-OPs with
# `{:error, :no_notification_module}` — so the demo, a proof host, must wire it to
# match driftwood. No `:broadcaster` is set: the demo has no samen_web PubSub server,
# so dispatch defaults to `Samen.Notifications.LogBroadcaster` (samen_core) — the
# Notification RECORD still lands (the dispatch that matters), the realtime broadcast
# is a web concern the API-only demo does not run.
config :samen_core, Samen.Notifications.Engine,
  notification_module: Samen.Scopes.Primitives.Notification,
  preference_module: Samen.Scopes.Primitives.NotificationPreference,
  repo: Demo.Repo

config :ash, disable_async?: true

config :demo, Demo.Repo,
  migration_primary_key: [name: :id, type: :binary_id]

# catalog_parity allow-list (Gate-1 F3): the cnt_contact table has two raw-DDL
# columns added by migration — cnt_notes (the non_pii! reviewed plaintext column)
# and cnt_subject_id — that are NOT Ash resource attributes, so catalog_sync never
# emitted fld_field rows for them. They are intentional shadow columns, allow-listed
# so C1 catalog_parity does not flag them. This lives in the SHARED config (not
# config/test.exs) so `bash demo/ci.sh` is green in any MIX_ENV, not only :test.
# Keyed under :demo — the verifier reads Application.get_env(Mix.Project.config()[:app], …).
config :demo, :catalog_parity_allow_list, [
  {"cnt_contact", "cnt_notes"},
  {"cnt_contact", "cnt_subject_id"},
  # T2.4 expand-phase demo: cnt_tier is an operational shadow column added by the
  # ExpandAddContactTier expand migration (nullable, backward-compatible). Not an
  # Ash attribute, so allow-listed like cnt_notes.
  {"cnt_contact", "cnt_tier"}
]

# Reveal-grant model: wire Samen.Reveal.Grants (T1.6).
config :samen_core, :reveal_grant, Samen.Reveal.Grants
config :samen_core, :reveal_grant_repo, Demo.Repo
config :samen_core, :non_pii_repo, Demo.Repo
config :samen_core, :verify_repo, Demo.Repo

# T35 §4.7: reveal grants are a CLIENT of the T34 E3 approve/reject engine. The
# framework's Approval resource (Samen.Scopes.Approvals)
# + the "pii_reveal" kind registered to Samen.Reveal.ApprovalHandler — Grants.approve/2
# now routes its happy path through Samen.Approvals on this host.
config :samen_core, Samen.Approvals,
  approval_resource: Samen.Scopes.Approvals.Approval,
  repo: Demo.Repo

config :samen_core, Samen.Approvals.Registry,
  kinds: %{
    "pii_reveal" => {:operator, Samen.Reveal.ApprovalHandler}
  }

# T4.1 masked impersonation: the repo backing impersonation sessions + the operator
# plane resource map (accounts ARE tenant orgs — Identity Org joined to Billing
# Subscription/Plan and Support Ticket rollups). Single-org paths only (cross-tenant
# aggregates are T4.2).
config :samen_core, :impersonation_repo, Demo.Repo

# ADR-058 §6: fields of the operator's own. Two are served by the API (`api: true`), one is not. Their columns are in
# priv/repo/migrations/20261223110000_operator_fields.exs.
config :samen_core, :operator_fields, %{
  "Demo.Crm.Contact" => [
    club: [type: :choice, values: [:gold, :silver], label: "Club card", not_personal: "a commercial term", written_by: :tenant, required: true, api: true],
    passport: [type: :text, label: "Passport number", vault: :pii_passport, written_by: :tenant, api: true],
    discount: [type: :percent, label: "Discount", not_personal: "a commercial term"]
  ]
}

config :samen_core, :operator_plane,
  org: Samen.Scopes.Identity.Org,
  subscription: Samen.Scopes.Billing.Subscription,
  plan: Samen.Scopes.Billing.Plan,
  ticket: Samen.Scopes.Support.Ticket

# T3.8 Tier-1 custom fields: the repo backing the `tnt_field` catalog and the
# validated-at-write change fallback. The change resolves the resource's own
# AshPostgres repo first; this is the fallback for repo-less call sites.
config :samen_core, :vault_repo, Demo.Repo

# T4.5 aggregate-privacy floors + query-budget scaffold.
#
# k-anonymity minimum cohort + l-diversity minimum distinct. The samen_core defaults
# are k=5 / l=2 (a sensible real-world floor). The demo's dogfood datasets are small
# (2 tenants per tier, a handful of tickets), so a k=5 floor would suppress every
# demo cohort and obscure what the tests demonstrate. The demo therefore uses a
# small-but-non-trivial floor (k=2 / l=2): a count-of-one cohort still suppresses
# (the load-bearing k-anon guarantee — one tenant's exact MRR / one ticket's status
# is never released), and a homogeneous status cohort (all one priority) still
# suppresses under l-diversity. Production hosts keep the k=5 default.
config :samen_core, :k_anonymity_min_cohort, 2
config :samen_core, :l_diversity_min_distinct, 2

# The query-budget ledger. Accounting is always on (per-cohort, WARN-not-enforce).
config :samen_core, :query_budget_ledger_repo, Demo.Repo
config :samen_core, :query_budget_warn_threshold, 50
config :samen_core, :query_budget_window_seconds, 3600

# T6.6 — the ENFORCING cross-query budget is OPT-IN and stays OFF here by default, so the
# demo's dashboard reads are never budget-denied in ordinary operation. The adversarial
# differencing suite turns it ON per-test (with a small per-cohort budget) to prove that,
# when enabled, a repeated/collusion read of an above-floor cohort is SUPPRESSED
# (`reason: :query_budget`) — the cross-query defence the ledger could only RECORD in
# T4.5. A production operator opts in with:
#   config :samen_core, :query_budget_enforce, true
#   config :samen_core, :query_budget_per_cohort, N   # reads/cohort/window before deny
#   config :samen_core, :query_budget_global, M        # reads across all cohorts/window (optional)
config :samen_core, :query_budget_enforce, false

# T6.6 — the OPT-IN differential-privacy noise layer (Laplace mechanism, `Samen.Aggregate.Dp`)
# is likewise OFF by default. Enabling it adds calibrated noise to released aggregate
# counts. HONEST CAVEAT (see the Dp moduledoc + the T6.6 report): a single ε-DP release is
# NOT a system-level DP guarantee — a formal ε-budget composed across queries is the
# still-open research edge (t-closeness too). We ship the mechanism, not the composition
# proof. Enable with:
#   config :samen_core, :dp_enabled, true
#   config :samen_core, :dp_epsilon, 1.0
config :samen_core, :dp_enabled, false

# Oban: T2.1 canonical queue taxonomy (consolidates T1.6 same-tx reveal enqueue).
# NO hand-listed `queues:` and NO host Cron block (B-OBAN / O6). Two things were
# wrong here and both were silent:
#
#   1. the hand-listed six omitted :webhooks_in / :automation / :automation_timers,
#      so a job enqueued there would sit `available` forever with no error; and
#   2. this host declared a Cron plugin carrying ONLY RollupRefreshWorker. Because
#      `install_default_cron/1` lets an explicit host schedule win (no double
#      scheduling), that block would have SUPPRESSED the canonical crontab —
#      including `Samen.AuditEvent.PartitionManager`, whose absence fails audit
#      writes outright once the wall clock crosses the last seeded partition.
#      RollupRefreshWorker is already in `Samen.Jobs.default_crontab/0` at the same
#      cadence, so the block bought nothing and cost the other five entries.
#
# `Demo.Application` now starts Oban through `Samen.Jobs.install_defaults/1`, which
# installs the canonical taxonomy AND the canonical crontab. Test overrides with
# `testing: :manual, plugins: false`.
config :samen_core, Oban,
  repo: Demo.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60}
  ]

# T2.3 rollup registry (plain maps — config is evaluated before modules load, so
# Samen.Rollup.specs/0 builds %Spec{} at runtime). `rol_daily_event_count`:
# per-day / per-org / per-subject event counts over aud_event. The framework
# (RollupRefreshWorker cron), rebuild-or-exclude-on-erasure, and the
# no_plaintext_pii Rollup oracle tier all read this single registry.
config :samen_core, :rollups, [
  %{
    name: :daily_event_count,
    table: "rol_daily_event_count",
    subject_column: "rol_subject_id",
    suppressed_column: "rol_suppressed",
    bounded_columns:
      ~w(rol_id rol_day rol_org_id rol_subject_id rol_event_count rol_suppressed rol_refreshed_at),
    rebuild_sql:
      {"DELETE FROM rol_daily_event_count",
       """
       INSERT INTO rol_daily_event_count
         (rol_day, rol_org_id, rol_subject_id, rol_event_count, rol_suppressed, rol_refreshed_at)
       SELECT
         aud_occurred_at::date AS rol_day,
         aud_correlation_id    AS rol_org_id,
         -- a subject is a UUID OR a token (issue #47): carried as TEXT, never cast to uuid
         aud_subject_id        AS rol_subject_id,
         COUNT(*)::int         AS rol_event_count,
         FALSE                 AS rol_suppressed,
         now()                 AS rol_refreshed_at
       FROM aud_event
       WHERE aud_subject_id IS NOT NULL
       GROUP BY aud_occurred_at::date, aud_correlation_id, aud_subject_id
       """}
  },
  # WS-B / Phase B2 (ADR-018): the DOMAIN-SOURCED revenue-movement rollup
  # (`mrr_revenue_rollup`). Grain (org_id, period_month, mov_kind) → sum(delta), count,
  # recomputed from the `mov` subscription-movement ledger (a DOMAIN table, ADR-017),
  # NOT from aud_event. `source: :domain` selects the ADR-018 REBUILD arm: on a
  # subject shred the subject's `mov` rows are deleted (subject_delete_sql, keyed on
  # mov_customer_id — the subject) then this rollup is recomputed subject-free. It is
  # a subject-free aggregate BY CONSTRUCTION (period/kind grain, no per-subject
  # column), so subject_column/suppressed_column are omitted — the erasure hook lives
  # on the ledger side, not a rollup-table column (AC-G7-7 red-path proves it).
  %{
    name: :revenue_rollup,
    source: :domain,
    table: "mrr_revenue_rollup",
    subject_delete_sql: "DELETE FROM mov_subscription_event WHERE mov_customer_id::text = $1",
    # The post-shred oracle scans HERE for surviving subject rows, INDEPENDENTLY of
    # subject_delete_sql (B2-P1): SELECT count(*) FROM mov_subscription_event
    # WHERE mov_customer_id::text = $1. A sabotaged/no-op delete hook that leaves the
    # subject's ledger rows is then caught as an oracle CONTENT violation, not merely
    # missed by trusting the report's self-attested arm label.
    domain_table: "mov_subscription_event",
    domain_subject_column: "mov_customer_id",
    bounded_columns:
      ~w(mrr_id mrr_org_id mrr_period_month mrr_kind mrr_delta_cents mrr_count mrr_suppressed mrr_refreshed_at),
    rebuild_sql:
      {"DELETE FROM mrr_revenue_rollup",
       """
       INSERT INTO mrr_revenue_rollup
         (mrr_org_id, mrr_period_month, mrr_kind, mrr_delta_cents, mrr_count, mrr_suppressed, mrr_refreshed_at)
       SELECT
         mov_org_id                              AS mrr_org_id,
         date_trunc('month', mov_occurred_at)::date AS mrr_period_month,
         mov_kind                                AS mrr_kind,
         COALESCE(SUM(mov_mrr_delta_cents),0)::int AS mrr_delta_cents,
         COUNT(*)::int                           AS mrr_count,
         FALSE                                   AS mrr_suppressed,
         now()                                   AS mrr_refreshed_at
       FROM mov_subscription_event
       GROUP BY mov_org_id, date_trunc('month', mov_occurred_at)::date, mov_kind
       """}
  },
  # WS-B / Phase B8 (ADR-021): the DOMAIN-SOURCED funnel/retention rollup
  # (`paf_product_event_rollup`) over the `pae` product-event ledger — the G12 SEED
  # read's data source, on the `revenue_rollup` (B2/ADR-018) machinery exactly.
  # TWO arms in one table: funnel rows (org, stage) for signup→first-run→first-record
  # (a row exists iff the org reached the stage; actor_count = distinct pseudonyms,
  # 0 for org-level events) and retention rows (org, cohort_week, week_offset 0..4)
  # of distinct actors active N weeks after their first event. Bounded to the
  # design's ONE funnel + 4-week curve — no paths, no DAU/MAU, no ClickHouse.
  #
  # ERASURE STANCE (design §4.4 — `pae` has NO subject column): `pae_actor_ref` is a
  # per-subject HMAC pseudonym, so the LOAD-BEARING erasure is B7's key destruction
  # (post-shred the pseudonym is unreconstructable; AC-G12-5) — the rollup's counts
  # stay honest k-anonymous aggregate. The `subject_delete_sql` + oracle residue
  # scan below key `pae_actor_ref` against the RAW subject id and match ZERO rows
  # BY CONSTRUCTION (token-blind: the raw id never reaches `pae`). That zero IS the
  # invariant they enforce: were a sabotaged `track/1` ever to leak a raw subject id
  # into `pae_actor_ref`, the domain REBUILD arm deletes it on shred and the
  # DbContent oracle's INDEPENDENT residue scan (B2-P1) flags any survivor.
  %{
    name: :product_event_rollup,
    source: :domain,
    table: "paf_product_event_rollup",
    subject_delete_sql: "DELETE FROM pae_product_event WHERE pae_actor_ref::text = $1",
    domain_table: "pae_product_event",
    domain_subject_column: "pae_actor_ref",
    bounded_columns:
      ~w(paf_id paf_org_id paf_kind paf_stage paf_cohort_week paf_week_offset paf_actor_count paf_suppressed paf_refreshed_at),
    rebuild_sql:
      {"DELETE FROM paf_product_event_rollup",
       """
       INSERT INTO paf_product_event_rollup
         (paf_org_id, paf_kind, paf_stage, paf_cohort_week, paf_week_offset,
          paf_actor_count, paf_suppressed, paf_refreshed_at)
       SELECT
         pae_org_id                                AS paf_org_id,
         'funnel'                                  AS paf_kind,
         CASE pae_event_name
           WHEN 'session.signed_in'   THEN 'signup'
           WHEN 'first_run.completed' THEN 'first_run'
           ELSE 'first_record'
         END                                       AS paf_stage,
         NULL::date                                AS paf_cohort_week,
         NULL::int                                 AS paf_week_offset,
         COUNT(DISTINCT pae_actor_ref)::int        AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM pae_product_event
       WHERE pae_event_name IN ('session.signed_in', 'first_run.completed', 'record.created')
       GROUP BY pae_org_id, pae_event_name
       UNION ALL
       SELECT
         a.pae_org_id                              AS paf_org_id,
         'retention'                               AS paf_kind,
         NULL::text                                AS paf_stage,
         f.cohort_week                             AS paf_cohort_week,
         ((date_trunc('week', a.pae_occurred_at)::date - f.cohort_week) / 7)::int
                                                   AS paf_week_offset,
         COUNT(DISTINCT a.pae_actor_ref)::int      AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM pae_product_event a
       JOIN (
         SELECT pae_org_id, pae_actor_ref,
                date_trunc('week', MIN(pae_occurred_at))::date AS cohort_week
         FROM pae_product_event
         WHERE pae_actor_ref IS NOT NULL
         GROUP BY pae_org_id, pae_actor_ref
       ) f
         ON f.pae_org_id = a.pae_org_id AND f.pae_actor_ref = a.pae_actor_ref
       WHERE a.pae_actor_ref IS NOT NULL
         AND ((date_trunc('week', a.pae_occurred_at)::date - f.cohort_week) / 7) BETWEEN 0 AND 4
       GROUP BY a.pae_org_id, f.cohort_week,
                ((date_trunc('week', a.pae_occurred_at)::date - f.cohort_week) / 7)
       """}
  }
]

# T2.6 OTel: db_statement must be :disabled (asserted by the LogTelemetry tier).
# Demo.Application.start/2 wires Samen.Observability.child_specs(:demo) (WS-D D1.1),
# which owns the db_statement: :disabled default and raises if this key contradicts it.
config :demo, :opentelemetry_ecto, db_statement: :disabled

# OTel SDK: no exporter in dev/test (operators wire a real OTLP exporter in prod).
# The :none value suppresses the "opentelemetry_exporter not found" warning.
config :opentelemetry,
  span_processor: :simple,
  traces_exporter: :none

# ADR-052 §2.1 — Logger governance. Phoenix logs request params and every LiveView
# `handle_event`'s params through this ONE filter. A KEEP-list is default-DENY: every param
# value not named here prints as `[FILTERED]` (Phoenix's default, ["password"], is a deny-list
# — default-ALLOW, so every email/name a user types would be logged). Keep only bounded ids,
# paging and sort keys. The `no_plaintext_pii` tier `:logger` fails on anything else.
config :phoenix, :filter_parameters,
  {:keep, ~w(id org org_id page per_page limit cursor after before sort sort_by order dir)}

import_config "#{config_env()}.exs"
