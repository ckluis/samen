import Config

# ADR-036 D1 / ADR-037 §5.2: AshMoney/ex_money wiring (CRM Opportunity / Billing
# Price Money attributes, tenant + operator billing mounts). No FX feature — the
# background exchange-rate poller stays off.
# Ash 3.32+ (CVE-2026-82752): string `min_length`/`max_length`, the `string_length`
# validation and `string_length/1` count UNICODE CODEPOINTS — how Postgres counts — so a
# length bound actually bounds the stored value. Grapheme counting (the old behaviour)
# lets one "character" carry an unbounded number of combining marks.
config :ash, default_string_length_count: :codepoints

config :ash, :known_types, [AshMoney.Types.Money]
config :ex_money, auto_start_exchange_rate_service: false

# Driftwood — the Phase-5 freight-brokerage reference vertical (T5.2).
# Mounts the samen_core CRM scope, composes the vertical Freight resources
# (Driver / Settlement / DispatchEvent) and lays Driftwood.Context over the
# kernel nouns (Carrier/Shipper/Load aliases + settlement netting reshape).
config :driftwood,
  ecto_repos: [Driftwood.Repo],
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
    Driftwood.Freight,
    Driftwood.Aggregate,
    Samen.Scopes.Chat,
    Samen.Scopes.Approvals,
    Samen.Scopes.Primitives,
    Samen.Scopes.Identity,
    Samen.Scopes.Analytics,
    Samen.Scopes.Automation,
    # T155 (ADR-043 §6.3): adopt the reusable AI-plane domain (Samen.AI.Prompt +
    # Samen.AI.SupportReplyDraft) so AI support-reply drafts PERSIST in a real host
    # (repo overrides + migrations below; the ai_support_reply approval kind registered
    # in the Approvals.Registry block).
    Samen.AI.Domain,
    # ADR-052 P2 — the framework replay capture storage (Samen.Replay.Session / Frame).
    Samen.Replay.Domain
  ]

# The abbrevs of this app, in a file of its own (ADR-062); `mix samen.abbrev.reserve` writes it.
config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)

# The samen_core verifiers (catalog_parity/prefixes/pii_reads/pii_classify/…)
# discover domains from :samen_core :host_domains. Register Driftwood's domains so
# the gate scans the mounted CRM scope + the vertical Freight resources + the
# token-blind aggregate plane (T5.3 clause (b)).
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
  Driftwood.Freight,
  Driftwood.Aggregate,
  Samen.Scopes.Chat,
  Samen.Scopes.Approvals,
  Samen.Scopes.Primitives,
  Samen.Scopes.Identity,
  Samen.Scopes.Analytics,
  Samen.Scopes.Automation,
  # T155 — verifiers must scan the mounted AI-plane resources too.
  Samen.AI.Domain,
  # ADR-052 P2 — and the mounted replay capture resources.
  Samen.Replay.Domain
]

# ADR-058: the tables of Primitives and Approvals came from this app's own mounts, and keep their names. This map says which of the
# framework's resources has which abbrev; a router or a stored name that says `Driftwood.Primitives` still means the suite.
config :samen_core, Samen.Scopes.Primitives,
  adopted_from: Driftwood.Primitives,
  prefixes: [notification: "fnt", notification_preference: "fnp", file: "ffl", search_index: "fsh", webhook: "fwh", feature_flag: "fff"]

# The records any app keeps: the tables came from mounts of this app too.
config :samen_core, Samen.Scopes.Work, adopted_from: Driftwood.Work, prefixes: [project: "dwp", task: "dwt"]
config :samen_core, Samen.Scopes.Calendar, adopted_from: Driftwood.Calendar, prefixes: [event: "fce"]
config :samen_core, Samen.Scopes.Docs, adopted_from: Driftwood.Docs, prefixes: [doc: "fdd", note: "fdn"]
config :samen_core, Samen.Scopes.Tags, adopted_from: Driftwood.Tags, prefixes: [tag: "ftt", tagging: "tft"]
config :samen_core, Samen.Scopes.Locations, adopted_from: Driftwood.Locations, prefixes: [location: "fll"]
config :samen_core, Samen.Scopes.Analytics, adopted_from: Driftwood.Analytics, prefixes: [product_event: "fae"]

# The scopes of sales: contacts and deals, vendors and leads, campaigns.
config :samen_core, Samen.Scopes.Crm,
  adopted_from: Driftwood.Crm,
  prefixes: [company: "fcm", person: "fpr", pipeline: "fpp", opportunity: "fop", attachment: "fat"]

config :samen_core, Samen.Scopes.SalesOps, adopted_from: Driftwood.SalesOps, prefixes: [vendor: "dvs", lead: "dls"]

config :samen_core, Samen.Scopes.Marketing,
  adopted_from: Driftwood.Marketing,
  prefixes: [
    campaign: "fmc", segment: "fmg", subscriber: "fms", template: "fmt",
    send: "fmn", email_event: "fme", suppression: "fmp", consent_event: "fmv"
  ]

# The workflows and the conversations.
config :samen_core, Samen.Scopes.Automation,
  adopted_from: Driftwood.Automation,
  prefixes: [workflow: "dwf", reminder: "drm", escalation: "des", run: "dru", transition: "dtr"]

config :samen_core, Samen.Scopes.Chat,
  adopted_from: Driftwood.Chat,
  prefixes: [chat_thread: "dct", chat_participant: "dcp", chat_message: "dcm", chat_disclosure_setting: "dcd"]

# Identity too: its tables came from the mount in `Driftwood.Operator`, a module this app no longer has. The router, the auth gate and the
# operator's authority go on naming `Driftwood.Operator`: it means the framework's Identity, Billing and Support.
config :samen_core, Samen.Scopes.Identity,
  adopted_from: Driftwood.Operator,
  prefixes: [
    org: "doo", user: "dou", membership: "dom", role: "dor", api_key: "dok", invitation: "don",
    credential: "doc", auth_token: "dot", session: "dos", user_identity: "doi", login_failure: "dol"
  ]

# Billing: the app had it twice, and has it once now. The tables of `Driftwood.Billing` stay; the rows of the operator's own book, from
# `Driftwood.Operator`, are in them as the rows of `operator_org_id`. Both names go on meaning the framework's Billing.
config :samen_core, Samen.Scopes.Billing,
  adopted_from: Driftwood.Billing,
  prefixes: [
    customer: "fbc", subscription: "fbs", plan: "fbp", price: "fbr", invoice: "fbi",
    payment: "fby", usage: "fbu", entitlement: "fbe", subscription_event: "fbv", usage_event: "fbx"
  ],
  merged_from: Driftwood.Operator,
  merged_prefixes: [
    customer: "dpc", subscription: "dps", plan: "dpp", price: "dpr", invoice: "dpi",
    payment: "dpy", usage: "dpu", entitlement: "dpe", subscription_event: "dpv", usage_event: "dpx"
  ]

# Support: twice as well, and once now. The tables of `Driftwood.Support` stay; the operator's desk, from `Driftwood.Operator`, is in them.
config :samen_core, Samen.Scopes.Support,
  adopted_from: Driftwood.Support,
  json_api: true,
  prefixes: [
    ticket: "fsk", conversation: "fsc", message: "fsm", agent: "fsa",
    sla: "fsl", macro: "fsn", csat: "fss", csat_survey_token: "dcs"
  ],
  merged_from: Driftwood.Operator,
  merged_prefixes: [
    ticket: "dqk", conversation: "dqc", message: "dqm", agent: "dqg",
    sla: "dql", macro: "dqn", csat: "dqs", csat_survey_token: "dco"
  ]

config :samen_core, Samen.Scopes.Approvals, adopted_from: Driftwood.Approvals, prefixes: [approval: "fap"]

# Driftwood's own full-text search on the file table: the framework lists these two and leaves them alone.
config :samen_core, :schema_extras, %{"ffl_file" => ["ffl_file_search_gin_idx", "ffl_file_search_vector_trg"]}

# Where `samen_unsubscribe_routes` is mounted: the emails of a campaign link to it.
config :samen_core, Samen.Marketing.Unsubscribe, paths: %{Samen.Scopes.Marketing => "/unsubscribe"}

# The routes anybody may open, each with its reason (`mix samen.verify.routes`; every other route needs a gate).
config :samen_core, :public_routes, %{
  "GET /" => "only sends the visitor on: to their workspace, or to a page that asks for the sign-in",
  "GET /healthz" => "the load balancer asks whether the process is up; it names nothing",
  "GET /readyz" => "the load balancer asks whether the app can serve; it names no tenant",
  "* /api/v1" => "the API checks the key itself (KeyAuthPlug in its endpoint); without a key it answers no rows"
}

# WS-A A4/A5 — the kernel notification ENGINE (`Samen.Notifications.Engine`) wired to
# Driftwood's mounted Primitives resources (the ADR-014 SendWorker config convention:
# the kernel is mount-agnostic; the host names its concrete modules + repo). The
# realtime broadcast rides the samen_web PubSub broadcaster over `Driftwood.PubSub` —
# id-only envelopes (Invariant N1); each inbox subscriber re-reads per its OWN scope,
# so masking survives the realtime path by construction.
config :samen_core, Samen.Notifications.Engine,
  notification_module: Samen.Scopes.Primitives.Notification,
  preference_module: Samen.Scopes.Primitives.NotificationPreference,
  repo: Driftwood.Repo,
  broadcaster: Samen.Web.Notifications.PubSubBroadcaster

config :samen_web, Samen.Web.Notifications.PubSubBroadcaster, pubsub: Driftwood.PubSub

# Uploads (`/files`): the types and the size the app takes, and where it keeps them, as `mix samen.gen.app --modules files` writes it. In
# production config/runtime.exs reads the directory from SAMEN_FILES_DIR. A file is locked until a
# virus scanner calls it clean; SAMEN_FILE_SCANNER chooses one.
config :samen_core, Samen.Files,
  file_module: Samen.Scopes.Primitives.File,
  repo: Driftwood.Repo,
  storage: Samen.Files.Storage.Local,
  max_bytes: 26_214_400,
  allowed_content_types: ~w(image/png image/jpeg application/pdf text/plain text/csv)

# WS-B B9 (AC-X1) — the product-analytics capture emitter (ADR-021):
#   * `Samen.Analytics.track/1` writes into Driftwood's `fae` ledger;
#   * every flag-variant assignment (ADR-020 §3.4 seam) flows to `track/1`.
config :samen_core, Samen.Analytics, product_event_resource: Samen.Scopes.Analytics.ProductEvent
config :samen_core, Samen.FeatureFlags, emit: {Samen.Analytics, :track}

# ADR-010 — the well-known OPERATOR org id (the SaaS company's own org). The operator
# workspace (`/operator/accounts` · `/billing` · `/desk`) scopes to this org over its OWN book
# of business (tenant orgs as accounts) on the TENANT plane (PII of the SaaS's own customers
# CLEAR). `Samen.Web.Operator.org_id/1` resolves it: label → this app-env → single seeded row.
operator_org_id = "0f000000-0000-4000-8000-0000000000aa"
config :driftwood, operator_org_id: operator_org_id

config :ash, disable_async?: true

# F2 (ADR-031) — the launch AUTH gate, ARMED BY DEFAULT IN PROD (ADR-045 §2 V-F1, Option A).
# dev/test keep the query-param convenience identity (a `?org=<uuid>` is trusted, so the dogfood
# needs no login); prod derives the tenant actor ONLY from an authenticated session. This is
# EXPLICIT here AND enforced by the framework env-aware default + the `Samen.Web.TenantGate` boot
# guard (a prod host that is disarmed refuses to boot). `:auth_credentials` is empty by design —
# this PUBLIC repo commits no working password; the operator provisions credentials (phx.gen.auth
# / IdP for real). See docs/launch-checklist.md.
config :driftwood, auth_required?: config_env() == :prod
config :driftwood, auth_credentials: %{}

# T146 — the OPERATOR-ROLE authority resolver `Samen.Web.AuthGate` reads at the conn level (the
# `:require_authenticated_operator` pipeline every `/operator/*` scope pipes through). Called with
# the authenticated principal id; returns an operator role (`Samen.OperatorPlane.Actor.roles/0`)
# or `nil` (NOT an operator → refused). `Driftwood.Auth.operator_role/2` resolves a configured
# `:operator_roster` in prod, with a dev-only `:operator_admin` grant while `:auth_required?` is
# false. The `[:driftwood]` args list is the J3 PRODUCT-SCOPE carrier (ADR-044 §6.2/§6.3a #4) —
# a role granted here confers scope ONLY on :driftwood. Empty by design in this PUBLIC repo — a
# real launch provisions the operator roster.
config :driftwood, :operator_authority, {Driftwood.Auth, :operator_role, [:driftwood]}
config :driftwood, :operator_roster, %{}

# J3 — the FLEET-WIDE role read (`Samen.Fleet.Authz` `:fleet_authority` seam, ADR-044 §6.2/§6.3a #1).
# Returns %{scope => role} for the cockpit's tile gating. `:fleet_operators` grants the reserved
# `:fleet` cockpit scope (default empty ⇒ fail-CLOSED: no cockpit access until provisioned).
config :driftwood, :fleet_authority, {Driftwood.Auth, :fleet_roles, []}
config :driftwood, :fleet_operators, %{}

# J3 / Amendment 1 — the `:fleet_resolution` name-resolution + drill-in scope seam (ADR-044 §16.2).
# T83 ships the framework seam SHAPE (`Samen.Fleet.Resolution`, fail-closed to :none); the host
# resolver + the assignment resource it reads are T84 (operator ruling R-A). LEFT UNWIRED here so
# the seam fails CLOSED (every name masked, every scoped drill-in denied) until T84 provisions it.
# config :driftwood, :fleet_resolution, {Driftwood.Auth, :resolution_scope, [:driftwood]}

config :driftwood, Driftwood.Repo,
  migration_primary_key: [name: :id, type: :binary_id]

# catalog_parity allow-list (mirrors demo's cnt_tier precedent, Gate-1 F3):
# stl_settlement_note is a raw-DDL operational shadow column added by the
# ExpandAddSettlementNote expand migration (UXD-04) — nullable, backward-compatible,
# NOT an Ash resource attribute, so catalog_sync never emits a fld_field row for it.
# Allow-listed so C1 catalog_parity does not flag it. Lives in the SHARED config
# (not config/test.exs) so `bash driftwood/ci.sh` is green in any MIX_ENV. Keyed
# under :driftwood — the verifier reads Application.get_env(Mix.Project.config()[:app], …).
config :driftwood, :catalog_parity_allow_list, [
  {"stl_settlement", "stl_settlement_note"}
]

# T5.4 rollup registry — the DRIVER-keyed load-count rollup the crypto-shred
# game-day governs across BOTH erasure arms (rebuild-or-exclude-on-erasure).
# `drl_driver_load_count`: per-day / per-org / per-driver dispatch-event counts
# over the raw append-only `aud_event` tier. Plain maps (config is evaluated before
# `Samen.Rollup.Spec` loads; `Samen.Rollup.specs/0` builds the struct at runtime).
# The refresh framework, the erasure orchestration, and the `no_plaintext_pii`
# Rollup oracle tier all read this single registry.
#
# The rebuild SQL counts DISPATCH-class events (aud_event_type = 'dispatch') per
# driver subject — a driver's load-dispatch stream. A pre-shred rollup that counted
# a driver's loads must NOT resurrect the driver after erasure (T5.4 red path); the
# rebuild arm recomputes it driver-free, the suppress arm flags the derived row.
config :samen_core, :rollups, [
  %{
    name: :driver_load_count,
    table: "drl_driver_load_count",
    subject_column: "drl_subject_id",
    suppressed_column: "drl_suppressed",
    bounded_columns:
      ~w(drl_id drl_day drl_org_id drl_subject_id drl_load_count drl_suppressed drl_refreshed_at),
    rebuild_sql:
      {"DELETE FROM drl_driver_load_count",
       """
       INSERT INTO drl_driver_load_count
         (drl_day, drl_org_id, drl_subject_id, drl_load_count, drl_suppressed, drl_refreshed_at)
       SELECT
         aud_occurred_at::date AS drl_day,
         aud_correlation_id    AS drl_org_id,
         -- a subject is a UUID OR a token (issue #47): carried as TEXT, never cast to uuid
         aud_subject_id        AS drl_subject_id,
         COUNT(*)::int         AS drl_load_count,
         FALSE                 AS drl_suppressed,
         now()                 AS drl_refreshed_at
       FROM aud_event
       WHERE aud_subject_id IS NOT NULL
         AND aud_event_type = 'dispatch'
       GROUP BY aud_occurred_at::date, aud_correlation_id, aud_subject_id
       """}
  },
  # WS-B B9 (AC-X1) / ADR-018: the DOMAIN-SOURCED revenue-movement rollup
  # (`mrr_revenue_rollup` — host-invariant table name, the demo B2 spec verbatim),
  # recomputed from the operator's rows of the movement ledger (`fbv_subscription_event`
  # of the operator organisation — tenants' subscriptions to the SaaS, the operator
  # cockpit's revenue semantic; the rows of every other organisation are its own
  # book and stay out of the cockpit rollup). Subject-free aggregate by
  # construction (period/kind grain); the erasure hook is the ledger-side
  # `subject_delete_sql` keyed on the movement's customer (AC-G7-7 stance).
  %{
    name: :revenue_rollup,
    source: :domain,
    table: "mrr_revenue_rollup",
    subject_delete_sql: "DELETE FROM fbv_subscription_event WHERE fbv_customer_id::text = $1",
    domain_table: "fbv_subscription_event",
    domain_subject_column: "fbv_customer_id",
    bounded_columns:
      ~w(mrr_id mrr_org_id mrr_period_month mrr_kind mrr_delta_cents mrr_count mrr_suppressed mrr_refreshed_at),
    rebuild_sql:
      {"DELETE FROM mrr_revenue_rollup",
       """
       INSERT INTO mrr_revenue_rollup
         (mrr_org_id, mrr_period_month, mrr_kind, mrr_delta_cents, mrr_count, mrr_suppressed, mrr_refreshed_at)
       SELECT
         fbv_org_id                              AS mrr_org_id,
         date_trunc('month', fbv_occurred_at)::date AS mrr_period_month,
         fbv_kind                                AS mrr_kind,
         COALESCE(SUM(fbv_mrr_delta_cents),0)::int AS mrr_delta_cents,
         COUNT(*)::int                           AS mrr_count,
         FALSE                                   AS mrr_suppressed,
         now()                                   AS mrr_refreshed_at
       FROM fbv_subscription_event
       WHERE fbv_org_id = '#{operator_org_id}'
       GROUP BY fbv_org_id, date_trunc('month', fbv_occurred_at)::date, fbv_kind
       """}
  },
  # WS-B B9 (AC-X1) / ADR-021: the DOMAIN-SOURCED funnel/retention rollup
  # (`paf_product_event_rollup` — host-invariant table name, the demo B8 spec with
  # Driftwood's `fae` ledger as source). Erasure stance per design §4.4: `fae` has
  # NO subject column — `fae_actor_ref` is a per-subject HMAC pseudonym, so the
  # load-bearing erasure is key destruction; the `subject_delete_sql` + residue
  # scan key the pseudonym column against the RAW subject id and match zero rows
  # BY CONSTRUCTION (they exist to catch a sabotaged track/1 leaking a raw id).
  %{
    name: :product_event_rollup,
    source: :domain,
    table: "paf_product_event_rollup",
    subject_delete_sql: "DELETE FROM fae_product_event WHERE fae_actor_ref::text = $1",
    domain_table: "fae_product_event",
    domain_subject_column: "fae_actor_ref",
    bounded_columns:
      ~w(paf_id paf_org_id paf_kind paf_stage paf_cohort_week paf_week_offset paf_actor_count paf_suppressed paf_refreshed_at),
    rebuild_sql:
      {"DELETE FROM paf_product_event_rollup",
       """
       INSERT INTO paf_product_event_rollup
         (paf_org_id, paf_kind, paf_stage, paf_cohort_week, paf_week_offset,
          paf_actor_count, paf_suppressed, paf_refreshed_at)
       SELECT
         fae_org_id                                AS paf_org_id,
         'funnel'                                  AS paf_kind,
         CASE fae_event_name
           WHEN 'session.signed_in'   THEN 'signup'
           WHEN 'first_run.completed' THEN 'first_run'
           ELSE 'first_record'
         END                                       AS paf_stage,
         NULL::date                                AS paf_cohort_week,
         NULL::int                                 AS paf_week_offset,
         COUNT(DISTINCT fae_actor_ref)::int        AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM fae_product_event
       WHERE fae_event_name IN ('session.signed_in', 'first_run.completed', 'record.created')
       GROUP BY fae_org_id, fae_event_name
       UNION ALL
       SELECT
         a.fae_org_id                              AS paf_org_id,
         'retention'                               AS paf_kind,
         NULL::text                                AS paf_stage,
         f.cohort_week                             AS paf_cohort_week,
         ((date_trunc('week', a.fae_occurred_at)::date - f.cohort_week) / 7)::int
                                                   AS paf_week_offset,
         COUNT(DISTINCT a.fae_actor_ref)::int      AS paf_actor_count,
         FALSE                                     AS paf_suppressed,
         now()                                     AS paf_refreshed_at
       FROM fae_product_event a
       JOIN (
         SELECT fae_org_id, fae_actor_ref,
                date_trunc('week', MIN(fae_occurred_at))::date AS cohort_week
         FROM fae_product_event
         WHERE fae_actor_ref IS NOT NULL
         GROUP BY fae_org_id, fae_actor_ref
       ) f
         ON f.fae_org_id = a.fae_org_id AND f.fae_actor_ref = a.fae_actor_ref
       WHERE a.fae_actor_ref IS NOT NULL
         AND ((date_trunc('week', a.fae_occurred_at)::date - f.cohort_week) / 7) BETWEEN 0 AND 4
       GROUP BY a.fae_org_id, f.cohort_week,
                ((date_trunc('week', a.fae_occurred_at)::date - f.cohort_week) / 7)
       """}
  }
]

# Reveal-grant + non_pii + verify repos (T1.6/T1.7): wire the Driftwood repo.
config :samen_core, :reveal_grant, Samen.Reveal.Grants
config :samen_core, :reveal_grant_repo, Driftwood.Repo
config :samen_core, :non_pii_repo, Driftwood.Repo
config :samen_core, :verify_repo, Driftwood.Repo
config :samen_core, :vault_repo, Driftwood.Repo

# T35 §4.7: reveal grants are a CLIENT of the T34 E3 approve/reject engine. The
# framework's Approval resource (Samen.Scopes.Approvals) + the "pii_reveal" kind registered to
# Samen.Reveal.ApprovalHandler — Grants.approve/2 now routes its happy path through
# Samen.Approvals on this host.
config :samen_core, Samen.Approvals,
  approval_resource: Samen.Scopes.Approvals.Approval,
  repo: Driftwood.Repo

config :samen_core, Samen.Approvals.Registry,
  kinds: %{
    "pii_reveal" => {:operator, Samen.Reveal.ApprovalHandler},
    # T155 (ADR-043 §6.3 D5): the AI support operator's human-gated send. Operator plane;
    # requester (the AI service principal) is never the decider (distinct-party by construction).
    "ai_support_reply" => {:operator, Samen.AI.SupportOperator.ReplyHandler},
    # ADR-047 A4/A6 (§9#1 TAKEN, ADR-043 §6.2 unamended): the ONE agent-write kind. An
    # `effect: :write` agent tool NEVER executes in the turn — it opens this E3 Face-1
    # approval (requester = the AI service principal, which the distinct-party CHECK bars
    # from ever deciding) and the run parks `:awaiting_approval` until a DISTINCT human
    # approves; the write then executes with the APPROVER's authority. TENANT plane: the
    # org's own member decides a write against the org's own record.
    #
    # A6 wires it because an UNREGISTERED kind is refused at request time — an unwired host
    # is honest ("the agent cannot propose") but its decision card can never do anything.
    "ai_agent_write" => {:tenant, Samen.AI.Agent.WriteProposal}
  }

# ADR-047 A5/A6 (§5.3) — where the app keeps its memberships. `Identity.Membership` is
# materialized INTO the host namespace (ADR-004), so samen_core cannot name it; the host
# does. At decision time the clicking principal is resolved against a REAL membership row
# in the RUN's org (pinned from the durable run row, never a caller argument) and executes
# under that row's REAL role. Driftwood's Identity spine is `Driftwood.Operator` — the same
# mount `samen_settings_routes`/`samen_auth_routes` use. An UNWIRED host refuses
# `:approver_unresolvable` (fail-closed); before A6 driftwood WAS that unwired host, so its
# inherited decision card was structurally non-functional.
config :samen_core, Samen.Identity.ActiveMember, membership: Samen.Scopes.Identity.Membership

# T155 (ADR-043 §5.2 / §6.3): point the reusable AI-plane resources (mounted via
# Samen.AI.Domain above) at Driftwood.Repo so Prompt templates + support-reply drafts
# PERSIST in this host. Compile-time (the resources read it via compile_env, the
# tnt_record_repo / samen_ai_*_repo precedent in samen_core/config/config.exs).
config :samen_core, :samen_ai_prompt_repo, Driftwood.Repo
config :samen_core, :samen_ai_support_reply_draft_repo, Driftwood.Repo

# A1 (ADR-047 §4.1/§6): the agent-loop cursor resources ride the same Samen.AI.Domain
# mount — point them at Driftwood.Repo so run/turn rows persist in this host (the
# `samen_ai_prompt_repo` precedent above).
config :samen_core, :samen_ai_agent_run_repo, Driftwood.Repo
config :samen_core, :samen_ai_agent_turn_repo, Driftwood.Repo

# ARCH-4 (`mix samen.verify.indexes` found it): `Samen.AI.Agent.FoldSource` has a table here
# (`20260908100000_ai_agent_fold_source`) but its repo defaulted to `SamenCore.TestRepo`, a repo
# this host does not have — compaction would have written to a database that does not exist.
config :samen_core, :samen_ai_agent_fold_source_repo, Driftwood.Repo

# A5 (ADR-047 §6): the durable per-{org, definition} agent kill switch.
config :samen_core, :samen_ai_agent_kill_repo, Driftwood.Repo

# Plan O1 (ADR-043 §3.2c): the model-call trace table (`ai_model_call`, `Samen.AI.ModelCall`) persists in this
# host's repo. Compile-time for the resource; read at run time as the switch that makes the chokepoint write a row.
config :samen_core, :samen_ai_model_call_repo, Driftwood.Repo

# ADR-063: the datasets evals of AI features run on (`ai_eval_dataset`, `Samen.AI.EvalDataset`).
config :samen_core, :samen_ai_eval_dataset_repo, Driftwood.Repo

# ADR-052 P2 — the replay capture tables (Samen.Replay.Session / Frame) persist in this host's
# repo (compile-time; the `samen_ai_*_repo` seam above). Capture itself stays OFF until the host
# passes `replay:` to `Samen.Observability.child_specs/2` AND an org's `samen.replay` flag is on.
config :samen_core, :samen_replay_repo, Driftwood.Repo

# The FMCSA dispatch gate reads the CDL vault-token PRESENCE (not plaintext) via a
# bounded repo query on the pii_vault table (design §4 / OR-7). It needs the repo.
config :driftwood, :vault_repo, Driftwood.Repo

# T4.1 masked impersonation over Driftwood tenants (T5.3 clause (b)): the repo backing
# impersonation sessions. An operator opens a bounded, reason-required session over ONE
# brokerage tenant org and sees its REAL load board / driver roster with PII (••••).
config :samen_core, :impersonation_repo, Driftwood.Repo

# T4.5 aggregate-privacy floors for Driftwood's token-blind cross-tenant plane. The
# samen_core defaults are k=5 / l=2; the dogfood datasets are small, so — exactly as the
# demo does — Driftwood uses a small-but-non-trivial floor (k=2 / l=2): a count-of-one
# lane/tier still suppresses (the load-bearing k-anon guarantee that one brokerage's exact
# volume/MRR is never released). Production hosts keep the k=5 default.
config :samen_core, :k_anonymity_min_cohort, 2
config :samen_core, :l_diversity_min_distinct, 2

# The query-budget ledger repo (T4.5 SCAFFOLD — accounting only, WARN-not-enforce).
config :samen_core, :query_budget_ledger_repo, Driftwood.Repo

# T5.3: the DriftwoodWeb.Endpoint that serves the tenant + operator LiveView planes
# over localhost (the Fly/Neon target is an OPERATOR TODO — see docs/driftwood-dogfood.md
# "deploy seam"). The live_view signing salt is a LOCAL DEV/DOGFOOD constant. The endpoint's
# secret_key_base is not set here: config/dev.exs and config/test.exs carry fixed local values, and a
# production build reads SECRET_KEY_BASE in config/runtime.exs.
config :driftwood, DriftwoodWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || "4010")],
  live_view: [signing_salt: "driftwood_lv_salt_dogfood"],
  render_errors: [formats: [html: DriftwoodWeb.ErrorHTML], layout: false],
  pubsub_server: Driftwood.PubSub,
  server: false

config :phoenix, :json_library, Jason

# Oban: T2.1 canonical queue taxonomy. NO hand-listed `queues:` — B-OBAN: this
# host used to maintain its own list (the only one that registered :automation /
# :automation_timers, and like every other host it dropped :webhooks_in). config.exs
# runs before dependency modules load, so it cannot call the canonical
# `Samen.Jobs.default_queue_config/0` here; `Driftwood.Application` starts Oban via
# `Samen.Jobs.install_defaults/1`, which installs the whole taxonomy (plus the
# canonical cron) at boot. `mix samen.verify.oban_queues` gates the parity.
config :samen_core, Oban,
  repo: Driftwood.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60}
  ]

# ADR-039 §3.2: the automation engine uses the resources of the suite Automation, which this app lists; so do the reminder and the
# escalation actions. The scans that make schedules, reminders and escalations fall due come with `Samen.Jobs.install_defaults/1`.
# The example workflow waits for a change of the company it is about.
config :samen_core, Samen.Automation, event_resources: [Samen.Scopes.Crm.Company]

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
