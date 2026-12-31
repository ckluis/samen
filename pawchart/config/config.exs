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

# PawChart — the Phase-6 second-vertical thin slice (T6.2), the reuse-measurement
# probe. MOUNTS the samen_core Billing scope AS-IS (plain subscriptions, NO reshape),
# AUTHORS the vertical Clinical resources (Patient / Pet), and DEFINES a Tier-2
# VaccineLot custom object clinics author themselves.
config :pawchart,
  ecto_repos: [PawChart.Repo],
  ash_domains: [
    Samen.Scopes.Crm,
    Samen.Scopes.Billing,
    Samen.Scopes.Support,
    Samen.Scopes.Work,
    Samen.Scopes.Calendar,
    Samen.Scopes.Docs,
    Samen.Scopes.Tags,
    Samen.Scopes.Locations,
    Samen.Scopes.SalesOps,
    Samen.Scopes.Marketing,
    PawChart.Clinic,
    PawChart.Aggregate,
    Samen.Scopes.Primitives,
    Samen.Scopes.Identity,
    Samen.Scopes.Analytics,
    # ADR-052 P2 — the framework replay capture storage (Samen.Replay.Session / Frame).
    Samen.Replay.Domain
  ]

# The abbrevs of this app, in a file of its own (ADR-062); `mix samen.abbrev.reserve` writes it.
config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)

# The samen_core verifiers (catalog_parity/prefixes/pii_reads/pii_classify/…) discover
# domains from :samen_core :host_domains. Register PawChart's domains so the gate scans
# the mounted CRM/Billing/Support scopes + the vertical Clinical resources + the
# token-blind aggregate plane.
config :samen_core, :host_domains, [
  Samen.Scopes.Crm,
  Samen.Scopes.Billing,
  Samen.Scopes.Support,
  Samen.Scopes.Work,
  Samen.Scopes.Calendar,
  Samen.Scopes.Docs,
  Samen.Scopes.Tags,
  Samen.Scopes.Locations,
  Samen.Scopes.SalesOps,
  Samen.Scopes.Marketing,
  PawChart.Clinic,
  PawChart.Aggregate,
  Samen.Scopes.Primitives,
  Samen.Scopes.Identity,
  Samen.Scopes.Analytics,
  # ADR-052 P2 — verifiers scan the mounted replay capture resources too.
  Samen.Replay.Domain
]

# ADR-058: the tables of Primitives came from this app's own mounts, and keep their names. This map says which of the
# framework's resources has which abbrev; a router or a stored name that says `PawChart.Primitives` still means the suite.
config :samen_core, Samen.Scopes.Primitives,
  adopted_from: PawChart.Primitives,
  prefixes: [notification: "vnt", notification_preference: "vnp", file: "vfl", search_index: "vsh", webhook: "vwh", feature_flag: "vff"]

# The records any app keeps: the tables came from mounts of this app too.
config :samen_core, Samen.Scopes.Work, adopted_from: PawChart.Work, prefixes: [project: "pwp", task: "pwt"]
config :samen_core, Samen.Scopes.Calendar, adopted_from: PawChart.Calendar, prefixes: [event: "pce"]
config :samen_core, Samen.Scopes.Docs, adopted_from: PawChart.Docs, prefixes: [doc: "pdd", note: "pdn"]
config :samen_core, Samen.Scopes.Tags, adopted_from: PawChart.Tags, prefixes: [tag: "ptt", tagging: "tpt"]
config :samen_core, Samen.Scopes.Locations, adopted_from: PawChart.Locations, prefixes: [location: "pll"]
config :samen_core, Samen.Scopes.Analytics, adopted_from: PawChart.Analytics, prefixes: [product_event: "vae"]

# The scopes of sales: contacts and deals, vendors and leads, campaigns.
config :samen_core, Samen.Scopes.Crm,
  adopted_from: PawChart.Crm,
  json_api: true,
  prefixes: [company: "vca", person: "vcb", pipeline: "vcc", opportunity: "vcd", attachment: "vcf"]

config :samen_core, Samen.Scopes.SalesOps, adopted_from: PawChart.SalesOps, prefixes: [vendor: "psv", lead: "psl"]

config :samen_core, Samen.Scopes.Marketing,
  adopted_from: PawChart.Marketing,
  prefixes: [
    campaign: "vmc", segment: "vmg", subscriber: "vms", template: "vmt",
    send: "vmn", email_event: "vme", suppression: "vmp", consent_event: "vmv"
  ]

# Identity too: its tables came from the mount in `PawChart.Operator`, a module this app no longer has. The router, the auth gate and the
# operator's authority go on naming `PawChart.Operator`: it means the framework's Identity, Billing and Support.
config :samen_core, Samen.Scopes.Identity,
  adopted_from: PawChart.Operator,
  prefixes: [
    org: "poo", user: "pou", membership: "pom", role: "por", api_key: "pok", invitation: "pon",
    credential: "poc", auth_token: "pot", session: "pos", user_identity: "poi", login_failure: "pol"
  ]

# Billing: the app had it twice, and has it once now. The tables of `PawChart.Billing` stay; the rows of the operator's own book, from
# `PawChart.Operator`, are in them as the rows of `operator_org_id`. Both names go on meaning the framework's Billing.
config :samen_core, Samen.Scopes.Billing,
  adopted_from: PawChart.Billing,
  prefixes: [
    customer: "pbc", subscription: "pbs", plan: "pbl", price: "ppc", invoice: "pbi",
    payment: "pby", usage: "pbu", entitlement: "pbe", subscription_event: "pbv", usage_event: "pbx"
  ],
  merged_from: PawChart.Operator,
  merged_prefixes: [
    customer: "pmc", subscription: "pms", plan: "pmp", price: "pmr", invoice: "pmi",
    payment: "pmy", usage: "pmu", entitlement: "pme", subscription_event: "pmv", usage_event: "pmx"
  ]

# Support: twice as well, and once now. The tables of `PawChart.Support` stay; the operator's desk, from `PawChart.Operator`, is in them.
config :samen_core, Samen.Scopes.Support,
  adopted_from: PawChart.Support,
  json_api: true,
  prefixes: [
    ticket: "vsa", conversation: "vsb", message: "vsc", agent: "vsd",
    sla: "vse", macro: "vsf", csat: "vsg", csat_survey_token: "psc"
  ],
  merged_from: PawChart.Operator,
  merged_prefixes: [
    ticket: "pqk", conversation: "pqc", message: "pqm", agent: "pqg",
    sla: "pql", macro: "pqn", csat: "pqs", csat_survey_token: "pqo"
  ]

# Where `samen_unsubscribe_routes` is mounted: the emails of a campaign link to it.
config :samen_core, Samen.Marketing.Unsubscribe, paths: %{Samen.Scopes.Marketing => "/unsubscribe"}

# The routes anybody may open, each with its reason (`mix samen.verify.routes`; every other route needs a gate).
config :samen_core, :public_routes, %{
  "GET /" => "a fixed page with links; each page it links to has its own gate, and the organisation it names is the sample one",
  "GET /healthz" => "the load balancer asks whether the process is up; it names nothing",
  "GET /readyz" => "the load balancer asks whether the app can serve; it names no tenant",
  "* /api/v1" => "the API checks the key itself (KeyAuthPlug in its endpoint); without a key it answers no rows"
}

# ADR-052 P2 — the replay capture tables (Samen.Replay.Session / Frame) persist in this host's
# repo (compile-time; the `samen_ai_*_repo` seam). Capture itself stays OFF until the host
# passes `replay:` to `Samen.Observability.child_specs/2` AND an org's `samen.replay` flag is on.
config :samen_core, :samen_replay_repo, PawChart.Repo

# T157 (ADR-010) — the well-known OPERATOR org id (the SaaS company's own org). The operator
# workspace (`/operator/accounts` · `/billing` · `/revenue` · `/desk`) scopes to this org over
# its OWN book of business on the TENANT plane (the clinics-as-customers + their admins, CLEAR).
# `Samen.Web.Operator.org_id/1` resolves it: label → this app-env → single seeded row.
operator_org_id = "0f000000-0000-4000-8000-0000000000c1"
config :pawchart, operator_org_id: operator_org_id

# F2 / ADR-031 — the prod auth arm, ARMED BY DEFAULT IN PROD (ADR-045 §2 V-F1, Option A). OFF
# for the local dogfood (dev/test keep the query-param convenience identity); prod derives the
# tenant actor ONLY from an authenticated session and provisions the operator roster below. This
# is EXPLICIT here AND enforced by the framework env-aware default + the `Samen.Web.TenantGate`
# boot guard (a prod host that is disarmed refuses to boot).
config :pawchart, auth_required?: config_env() == :prod

# T146 / T157 — the operator-ROLE authority seam (`Samen.Web.Operator.Authz` on_mount +
# `Samen.Web.AuthGate` conn pipeline). Called with the authenticated principal id appended;
# returns an operator role (`Samen.OperatorPlane.Actor.roles/0`) or `nil` (NOT an operator →
# refused). `PawChart.Auth.operator_role/2` resolves a REAL configured `:operator_roster`
# (below) FIRST; a dev-only `:operator_admin` grant applies ONLY while `:auth_required?` is
# false AND the principal is absent from the roster. The seam is the REAL resolver, NOT the
# framework `Samen.Web.Operator.Authz.dev_operator_role/2` dev fallback (T157 done-criterion).
config :pawchart, :operator_authority, {PawChart.Auth, :operator_role, [:pawchart]}

# T157 — a REAL operator roster (not the dev fallback): the seeded platform operator principal
# holds `:operator_support`. Proves the roster path grants a listed principal and refuses an
# unlisted one EVEN when the dev fallback is disarmed (`auth_required?: true`). A production
# deploy provisions this (or swaps `operator_role/2` for real operator `Membership` rows).
config :pawchart, :operator_roster, %{
  "op-pawchart-platform" => :operator_support
}

# T157 — masked impersonation over PawChart clinic tenants. An operator opens a bounded, reason-required
# session over ONE clinic org and sees its REAL patient/pet roster with PII masked (••••). The sessions live in the app's repo.

# WS-A A4/A5 — the kernel notification ENGINE (`Samen.Notifications.Engine`) wired to
# PawChart's mounted Primitives resources (the ADR-014 SendWorker config convention:
# the kernel is mount-agnostic; the host names its concrete modules + repo). The
# realtime broadcast rides the samen_web PubSub broadcaster over `PawChart.PubSub` —
# id-only envelopes (Invariant N1); each inbox subscriber re-reads per its OWN scope.
config :samen_core, Samen.Notifications.Engine,
  notification_module: Samen.Scopes.Primitives.Notification,
  preference_module: Samen.Scopes.Primitives.NotificationPreference,
  repo: PawChart.Repo,
  broadcaster: Samen.Web.Notifications.PubSubBroadcaster

config :samen_web, Samen.Web.Notifications.PubSubBroadcaster, pubsub: PawChart.PubSub

# Uploads (`/files`): the types and the size the app takes, and where it keeps them, as `mix samen.gen.app --modules files` writes it. In
# production config/runtime.exs reads the directory from SAMEN_FILES_DIR. A file is locked until a
# virus scanner calls it clean; SAMEN_FILE_SCANNER chooses one.
config :samen_core, Samen.Files,
  file_module: Samen.Scopes.Primitives.File,
  repo: PawChart.Repo,
  storage: Samen.Files.Storage.Local,
  max_bytes: 26_214_400,
  allowed_content_types: ~w(image/png image/jpeg application/pdf text/plain text/csv)

# WS-B B9 (AC-X1) — the product-analytics capture emitter (ADR-021):
#   * `Samen.Analytics.track/1` writes into PawChart's `vae` ledger;
#   * every flag-variant assignment (ADR-020 §3.4 seam) flows to `track/1`.
config :samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent
config :samen_core, Samen.FeatureFlags, emit: {Samen.Analytics, :track}

# WS-B B9 (AC-X1) — the DOMAIN-SOURCED operator-cockpit rollups (ADR-018/021), the
# demo B2/B8 specs with PawChart's ledgers as sources. Host-invariant table names
# (`mrr_revenue_rollup` / `paf_product_event_rollup` — the rol precedent);
# `Samen.Rollup.specs/0`, the RollupRefreshWorker cron, the erasure orchestration,
# and the `no_plaintext_pii` Rollup oracle tier all read this single registry.
config :samen_core, :rollups, [
  # Revenue-movement rollup over the operator's rows of the `pbv` subscription-movement
  # ledger: the clinics' subscriptions to the SaaS. The rows of a clinic are its own
  # book and stay out of the cockpit rollup. Subject-free aggregate by
  # construction (period/kind grain); the erasure hook is the ledger-side
  # `subject_delete_sql` keyed on the movement's customer (AC-G7-7 stance).
  %{
    name: :revenue_rollup,
    source: :domain,
    table: "mrr_revenue_rollup",
    subject_delete_sql: "DELETE FROM pbv_subscription_event WHERE pbv_customer_id::text = $1",
    domain_table: "pbv_subscription_event",
    domain_subject_column: "pbv_customer_id",
    bounded_columns:
      ~w(mrr_id mrr_org_id mrr_period_month mrr_kind mrr_delta_cents mrr_count mrr_suppressed mrr_refreshed_at),
    rebuild_sql:
      {"DELETE FROM mrr_revenue_rollup",
       """
       INSERT INTO mrr_revenue_rollup
         (mrr_org_id, mrr_period_month, mrr_kind, mrr_delta_cents, mrr_count, mrr_suppressed, mrr_refreshed_at)
       SELECT
         pbv_org_id                              AS mrr_org_id,
         date_trunc('month', pbv_occurred_at)::date AS mrr_period_month,
         pbv_kind                                AS mrr_kind,
         COALESCE(SUM(pbv_mrr_delta_cents),0)::int AS mrr_delta_cents,
         COUNT(*)::int                           AS mrr_count,
         FALSE                                   AS mrr_suppressed,
         now()                                   AS mrr_refreshed_at
       FROM pbv_subscription_event
       WHERE pbv_org_id = '#{operator_org_id}'
       GROUP BY pbv_org_id, date_trunc('month', pbv_occurred_at)::date, pbv_kind
       """}
  },
  # Funnel/retention seed rollup over PawChart's `vae` product-event ledger.
  # Erasure stance per design §4.4: `vae` has NO subject column — `vae_actor_ref`
  # is a per-subject HMAC pseudonym, so the load-bearing erasure is key
  # destruction; the `subject_delete_sql` + residue scan key the pseudonym column
  # against the RAW subject id and match zero rows BY CONSTRUCTION (they exist to
  # catch a sabotaged track/1 leaking a raw id).
  %{
    name: :product_event_rollup,
    source: :domain,
    table: "paf_product_event_rollup",
    subject_delete_sql: "DELETE FROM vae_product_event WHERE vae_actor_ref::text = $1",
    domain_table: "vae_product_event",
    domain_subject_column: "vae_actor_ref",
    bounded_columns:
      ~w(paf_id paf_org_id paf_kind paf_stage paf_cohort_week paf_week_offset paf_actor_count paf_suppressed paf_refreshed_at),
    rebuild_sql:
      {"DELETE FROM paf_product_event_rollup",
       """
       INSERT INTO paf_product_event_rollup
         (paf_org_id, paf_kind, paf_stage, paf_cohort_week, paf_week_offset,
          paf_actor_count, paf_suppressed, paf_refreshed_at)
       SELECT
         vae_org_id                                AS paf_org_id,
         'funnel'                                  AS paf_kind,
         CASE vae_event_name
           WHEN 'session.signed_in'   THEN 'signup'
           WHEN 'first_run.completed' THEN 'first_run'
           ELSE 'first_record'
         END                                       AS paf_stage,
         NULL::date                                AS paf_cohort_week,
         NULL::int                                 AS paf_week_offset,
         COUNT(DISTINCT vae_actor_ref)::int        AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM vae_product_event
       WHERE vae_event_name IN ('session.signed_in', 'first_run.completed', 'record.created')
       GROUP BY vae_org_id, vae_event_name
       UNION ALL
       SELECT
         a.vae_org_id                              AS paf_org_id,
         'retention'                               AS paf_kind,
         NULL::text                                AS paf_stage,
         f.cohort_week                             AS paf_cohort_week,
         ((date_trunc('week', a.vae_occurred_at)::date - f.cohort_week) / 7)::int
                                                   AS paf_week_offset,
         COUNT(DISTINCT a.vae_actor_ref)::int      AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM vae_product_event a
       JOIN (
         SELECT vae_org_id, vae_actor_ref,
                date_trunc('week', MIN(vae_occurred_at))::date AS cohort_week
         FROM vae_product_event
         WHERE vae_actor_ref IS NOT NULL
         GROUP BY vae_org_id, vae_actor_ref
       ) f
         ON f.vae_org_id = a.vae_org_id AND f.vae_actor_ref = a.vae_actor_ref
       WHERE a.vae_actor_ref IS NOT NULL
         AND ((date_trunc('week', a.vae_occurred_at)::date - f.cohort_week) / 7) BETWEEN 0 AND 4
       GROUP BY a.vae_org_id, f.cohort_week,
                ((date_trunc('week', a.vae_occurred_at)::date - f.cohort_week) / 7)
       """}
  }
]

config :ash, disable_async?: true

config :pawchart, PawChart.Repo,
  migration_primary_key: [name: :id, type: :binary_id]

# The one repo key (`Samen.Repo`): every part of the framework reads it, the Tier-2 custom objects (VaccineLot), the reveal
# grants, impersonation and the query-budget ledger included. PawChart is the host that uses it; demo and driftwood keep the
# key of each part. The key store's binding reads `:vault_repo` itself.
config :samen_core, :repo, PawChart.Repo
config :samen_core, :vault_repo, PawChart.Repo
config :samen_core, :reveal_grant, Samen.Reveal.Grants

# T4.5 aggregate-privacy floors for PawChart's token-blind cross-tenant plane. The
# samen_core defaults are k=5 / l=2; the dogfood datasets are small, so — exactly as
# demo/driftwood do — PawChart uses a small-but-non-trivial floor (k=2 / l=2): a
# count-of-one clinic still suppresses (the load-bearing k-anon guarantee that one
# clinic's exact patient volume / MRR is never released). Production hosts keep k=5.
config :samen_core, :k_anonymity_min_cohort, 2
config :samen_core, :l_diversity_min_distinct, 2

config :phoenix, :json_library, Jason

# PawChartWeb.Endpoint — serves the tenant + operator LiveView planes (CRM/Billing/
# Support modules mounted from samen_web + the clinical-vertical pages). Port 4032. The endpoint's
# secret_key_base is not set here: config/dev.exs and config/test.exs carry fixed local values, and a
# production build reads SECRET_KEY_BASE in config/runtime.exs.
config :pawchart, PawChartWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || "4032")],
  live_view: [signing_salt: "pawchart_lv_salt_dogfood"],
  render_errors: [formats: [html: PawChartWeb.ErrorHTML], layout: false],
  pubsub_server: PawChart.PubSub,
  server: false

# Oban: the canonical queue taxonomy, DERIVED not hand-listed (B-OBAN). config.exs
# is evaluated before dependency modules load, so `Samen.Jobs.default_queue_config/0`
# cannot be called here — `PawChart.Application` installs it (plus the canonical cron)
# at boot via `Samen.Jobs.install_defaults/1`. The previous hand-listed six omitted
# :webhooks_in / :automation / :automation_timers, so anything enqueued there sat
# `available` forever with no error. `mix samen.verify.oban_queues` gates the parity.
config :samen_core, Oban,
  repo: PawChart.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60}
  ]

# UXD-04 follow-up (W5): `vcb_engagement_note` is an operational shadow column added
# by priv/repo/migrations/20260905110000_expand_add_person_engagement_note.exs, not an
# Ash attribute, so it is allow-listed here rather than catalogued — same pattern as
# driftwood/config/config.exs's `stl_settlement_note` entry.
config :pawchart, :catalog_parity_allow_list, [
  {"vcb_person", "vcb_engagement_note"}
]

# The framework lists the column of the app's own and leaves it alone.
config :samen_core, :schema_extras, %{"vcb_person" => ["vcb_engagement_note"]}

# ADR-052 §2.1 — Logger governance. Phoenix logs request params and every LiveView
# `handle_event`'s params through this ONE filter. A KEEP-list is default-DENY: every param
# value not named here prints as `[FILTERED]` (Phoenix's default, ["password"], is a deny-list
# — default-ALLOW, so every email/name a user types would be logged). Keep only bounded ids,
# paging and sort keys. The `no_plaintext_pii` tier `:logger` fails on anything else.
config :phoenix, :filter_parameters,
  {:keep, ~w(id org org_id page per_page limit cursor after before sort sort_by order dir)}

# ADR-052 §2.1 — trace export stays OFF by default (no exporter configured, no "exporter not
# found" warning); a deployed release maps OTEL_EXPORTER_OTLP_ENDPOINT to the OTLP exporter.
config :opentelemetry, traces_exporter: :none

import_config "#{config_env()}.exs"
