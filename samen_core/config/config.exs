import Config

# samen_core is a library. The Repo and domains below exist only so the kernel's
# own test/dev fixtures (test/support/*) can be introspected by `mix ash.codegen`
# and exercised against a real Postgres. Host applications configure their own
# repo + domains.
kernel_domains = [
  SamenCore.Support.Crm,
  SamenCore.Support.Clinical,
  SamenCore.Support.PropDomain,
  SamenCore.Support.PiiClassifyDomain,
  SamenCore.Support.CustomFields,
  SamenCore.Support.RichTypes,
  Samen.CustomObjects.Domain,
  # T3.10 bounded-context DSL toy KERNEL domain (aliased/reshaped by Ctx.Toy).
  Core.Ctx,
  # T68 (ADR-043 §7.5): the D3 versioned Prompt resource. Real kernel infra (the
  # Samen.CustomObjects.Domain precedent) — registered here so samen_core's OWN
  # test/dev suite can exercise it against SamenCore.TestRepo with a real migration.
  # Host apps mount it by adding Samen.AI.Domain to THEIR OWN :ash_domains.
  Samen.AI.Domain,
  # ADR-052 P2: the replay capture storage (Samen.Replay.Session / Frame) — the
  # Samen.AI.Domain precedent; hosts that serve tenant LiveViews mount it too.
  Samen.Replay.Domain
]

# `ash_domains` is Ash's own key (samen_core's own build checks its resources against it); `host_domains` is
# samen's verifier/catalog registry (`Samen.HostDomains`). In samen_core's own env both are the kernel's domains.
config :samen_core,
  ecto_repos: [SamenCore.TestRepo],
  ash_domains: kernel_domains,
  host_domains: kernel_domains

# ADR-058: the names map of the kernel's fixture suite (test/support/suite_fixture.ex), written the way an app that already has
# the tables writes it for a framework suite. The fixture domain is not registered above; its tests register it.
config :samen_core, SamenCore.Support.SuiteFixture,
  adopted_from: SamenCore.Support.EmbeddingsDomain,
  prefixes: [article: "emb"]

# The same for an app that had Approvals, Primitives, Identity, Work, Tags and the sales scopes from its own mounts (test/support/moved_suites_fixture.ex). The names are
# those the registry holds for Driftwood; the tables are built from the migrations in test/fixtures/old_app_migrations, old_app_identity
# and old_app_records.
config :samen_core, SamenCore.Support.MovedSuites.Approvals, adopted_from: Driftwood.Approvals, prefixes: [approval: "fap"]

config :samen_core, SamenCore.Support.MovedSuites.Primitives,
  adopted_from: Driftwood.Primitives,
  prefixes: [notification: "fnt", notification_preference: "fnp", file: "ffl", search_index: "fsh", webhook: "fwh", feature_flag: "fff"]

config :samen_core, SamenCore.Support.MovedSuites.Identity,
  adopted_from: Driftwood.Operator,
  json_api: true,
  prefixes: [
    org: "doo", user: "dou", membership: "dom", role: "dor", api_key: "dok", invitation: "don",
    credential: "doc", auth_token: "dot", session: "dos", user_identity: "doi", login_failure: "dol"
  ]

config :samen_core, SamenCore.Support.MovedSuites.Work, adopted_from: Driftwood.Work, prefixes: [project: "dwp", task: "dwt"]
config :samen_core, SamenCore.Support.MovedSuites.Tags, adopted_from: Driftwood.Tags, prefixes: [tag: "ftt", tagging: "tft"]

# The tables of these come from the migrations in test/fixtures/old_app_sales. Driftwood has no mailbox and sends no sequences, so the last
# two stand for the app that is the test host of samen_web.
config :samen_core, SamenCore.Support.MovedSuites.Crm,
  adopted_from: Driftwood.Crm,
  prefixes: [company: "fcm", person: "fpr", pipeline: "fpp", opportunity: "fop", attachment: "fat"]

config :samen_core, SamenCore.Support.MovedSuites.SalesOps, adopted_from: Driftwood.SalesOps, prefixes: [vendor: "dvs", lead: "dls"]

config :samen_core, SamenCore.Support.MovedSuites.Marketing,
  adopted_from: Driftwood.Marketing,
  prefixes: [
    campaign: "fmc", segment: "fmg", subscriber: "fms", template: "fmt",
    send: "fmn", email_event: "fme", suppression: "fmp", consent_event: "fmv"
  ]

config :samen_core, SamenCore.Support.MovedSuites.Outreach,
  adopted_from: Samen.WebTest.Outreach,
  prefixes: [sequence: "wso", enrollment: "woe", step_send: "ows"]

config :samen_core, SamenCore.Support.MovedSuites.Mailbox, adopted_from: Samen.WebTest.Mailbox, prefixes: [connection: "mwc", mail_message: "wmm"]

# The tables of these come from the migrations in test/fixtures/old_app_workflows: driftwood's, and demo's for the CMS.
config :samen_core, SamenCore.Support.MovedSuites.Automation,
  adopted_from: Driftwood.Automation,
  prefixes: [workflow: "dwf", reminder: "drm", escalation: "des", run: "dru", transition: "dtr"]

config :samen_core, SamenCore.Support.MovedSuites.Chat,
  adopted_from: Driftwood.Chat,
  prefixes: [chat_thread: "dct", chat_participant: "dcp", chat_message: "dcm", chat_disclosure_setting: "dcd"]

config :samen_core, SamenCore.Support.MovedSuites.Cms,
  adopted_from: Demo.CmsScope,
  prefixes: [
    page: "cpg", post: "cpt", block: "cbl", media: "cmd", navigation: "cnv", seo_meta: "csm",
    page_version: "cpv", post_version: "cvp", block_version: "cbv"
  ]

# Two sets of one suite: the operator's (dp_) move into the organisations' own (fb_).
config :samen_core, SamenCore.Support.MovedSuites.Book,
  adopted_from: Driftwood.Billing,
  prefixes: [customer: "fbc", plan: "fbp", subscription: "fbs"],
  merged_from: Driftwood.Operator,
  merged_prefixes: [customer: "dpc", plan: "dpp", subscription: "dps"]

# Billing itself, in an app that had it twice under the names the registry holds for PawChart.
config :samen_core, SamenCore.Support.MovedSuites.Billing,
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

# Support itself, in the same app.
config :samen_core, SamenCore.Support.MovedSuites.Support,
  adopted_from: PawChart.Support,
  prefixes: [ticket: "vsa", conversation: "vsb", message: "vsc", agent: "vsd", sla: "vse", macro: "vsf", csat: "vsg", csat_survey_token: "psc"],
  merged_from: PawChart.Operator,
  merged_prefixes: [ticket: "pqk", conversation: "pqc", message: "pqm", agent: "pqg", sla: "pql", macro: "pqn", csat: "pqs", csat_survey_token: "pqo"]

# ADR-058 §6: the operator's fields of the kernel's fixture CRM (test/support/crm_scope_fixture.ex), written the way an operator
# writes them. Their columns are in priv/test_repo/migrations/20261223100000_operator_fields.exs.
config :samen_core, :operator_fields, %{
  "SamenCore.Support.CrmScopeFixture.Company" => [
    credit_limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
    tax_id: [type: :text, label: "Tax number", vault: :pii_tax_id, written_by: :tenant],
    tier: [type: :choice, values: [:gold, :silver], not_personal: "how we rank the company", written_by: :tenant, required: true],
    renewal_note: [type: :text, not_personal: "a date we agreed with the company"],
    head_office: [type: :address, vault: :pii_address, written_by: :tenant]
  ]
}

# T3.9 Tier-2 custom objects: the repo backing the `tnt_record` Ash resource +
# the `tnt_object`/`tnt_field` catalog. Host apps configure their own; falls back
# to :vault_repo in the runtime API. Compile-time here because the Record
# resource's `postgres do repo(...) end` reads it via compile_env.
config :samen_core, :tnt_record_repo, SamenCore.TestRepo

# T68 (ADR-043 §7.5): the repo backing the `Samen.AI.Prompt` Ash resource (the
# `:tnt_record_repo` precedent above). Host apps configure their own. Compile-time
# here because the Prompt resource's `postgres do repo(...) end` reads it via
# compile_env.
config :samen_core, :samen_ai_prompt_repo, SamenCore.TestRepo

# T70 (ADR-043 §6.3): the repo backing the `Samen.AI.SupportReplyDraft` Ash resource (the
# `:samen_ai_prompt_repo` precedent above). Host apps configure their own. Compile-time here
# because the resource's `postgres do repo(...) end` reads it via compile_env.
config :samen_core, :samen_ai_support_reply_draft_repo, SamenCore.TestRepo

# ADR-047 A1: the repos backing the agent-loop cursor resources (`Samen.AI.Agent.Run` /
# `Samen.AI.Agent.Turn` — the `:samen_ai_prompt_repo` precedent above). Host apps
# configure their own; compile-time via compile_env.
config :samen_core, :samen_ai_agent_run_repo, SamenCore.TestRepo
config :samen_core, :samen_ai_agent_turn_repo, SamenCore.TestRepo

# ADR-047 A5: the DURABLE per-{org, definition} agent kill switch — the A2/A3
# cross-tenant blast-radius residual, closed. Same compile_env seam as its siblings.
config :samen_core, :samen_ai_agent_kill_repo, SamenCore.TestRepo

# ADR-052 P2: the repo backing the replay capture resources (Samen.Replay.Session / Frame).
# Same compile_env seam as the AI-plane resources; hosts point it at their own repo.
config :samen_core, :samen_replay_repo, SamenCore.TestRepo

# Ash 3.32+ (CVE-2026-82752): string `min_length`/`max_length`, the `string_length`
# validation and `string_length/1` count UNICODE CODEPOINTS — how Postgres counts — so a
# length bound actually bounds the stored value. Grapheme counting (the old behaviour)
# lets one "character" carry an unbounded number of combining marks.
config :ash, default_string_length_count: :codepoints

config :ash, disable_async?: true

# T145: quiet Ash's benign `[warning] Missed N notifications` runtime log noise. The AI
# plane opens an E3 approval (Samen.AI.SupportOperator.draft_reply) outside a
# notification-collecting Ash transaction, so Ash's default `:warn` posture logs a missed-
# notification line into ci.sh output. No real notification is dropped (the approvals engine
# and reveal-grant auto-revoke drive their side effects via explicit repo transactions +
# Oban, not Ash resource notifications), so ignoring is honest cosmetic cleanup, not
# swallowing a live signal.
config :ash, :missed_notifications, :ignore

# ADR-036 D1/ADR-037 §5.2: AshMoney/ex_money wiring. `known_types` lets Ash's
# operator-overload expr evaluation (sum/compare in calculations) recognize the
# wrapped type transitively; `auto_start_exchange_rate_service: false` is a
# deliberate no-op — samen_core/hosts never do live currency conversion, only
# same-currency arithmetic (ADR-036 D1 "Money is not PII", no FX feature), so the
# background exchange-rate poller (which would otherwise try a network call at
# boot) stays off.
config :ash, :known_types, [AshMoney.Types.Money]
config :ex_money, auto_start_exchange_rate_service: false

# AshPostgres migration primary key shape (matches the S0.2/S0.3 spike convention:
# binary_id named :id — the abbrev transformer then prefixes it per-resource).
config :samen_core, SamenCore.TestRepo,
  migration_primary_key: [name: :id, type: :binary_id]

# The Ecto repo the T1.6 reveal-grant model uses. Host apps configure their own.
config :samen_core, :reveal_grant_repo, SamenCore.TestRepo

# The Ecto repo the T4.1 masked-impersonation session runtime uses. Falls back to
# :reveal_grant_repo if unset. Host apps configure their own.
config :samen_core, :impersonation_repo, SamenCore.TestRepo

# The Ecto repo the T4.3 hash-chained audit (`aud_chain`) uses. Falls back to
# :reveal_grant_repo if unset. Host apps configure their own.
config :samen_core, :audit_chain_repo, SamenCore.TestRepo

# T4.3 WORM anchor adapter. Defaults to the faithful local append-only-file adapter
# (Samen.Anchor.LocalWorm). Production sets Samen.Anchor.S3ObjectLock + :anchor_s3_enabled
# (ADR-002 §3.2 — the config-flagged, never-faked S3 Object Lock compliance-mode skeleton).
config :samen_core, :anchor_adapter, Samen.Anchor.LocalWorm

# T4.4 break-glass. The repo backing the operator-suspension flag + reveal ledger +
# anchor-tracking (falls back to :impersonation_repo then :reveal_grant_repo).
config :samen_core, :operator_suspension_repo, SamenCore.TestRepo

# T4.4 breadth budget: N DISTINCT subjects revealed per rolling window before an
# operator is auto-suspended (all reveal paths then deny, incl. break-glass).
config :samen_core, :break_glass_breadth_budget, 25
config :samen_core, :break_glass_breadth_window_seconds, 3600

# T4.4 (R8): the locally-durable break-glass audit file path. In PRODUCTION this
# MUST point at a PERSISTENT VOLUME mounted per operator node (see the T4.4 runbook,
# docs/runbooks/break-glass.md) — the default tmp path is a dev/test convenience.
# The [:samen, :break_glass, :unanchored] telemetry fires while entries here are
# unanchored (the honest-residue monitor).
config :samen_core, :break_glass_local_audit_path,
  Path.join(System.tmp_dir!(), "samen_break_glass.local")

# T2.3 rollup registry. A rollup is a small derived summary over the raw
# append-only `aud_event` tier — dashboards read the rollup, never scan raw
# events. The framework (Samen.Rollup.rebuild_all/1, RollupRefreshWorker cron),
# the erasure orchestration (rebuild-or-exclude-on-erasure), and the
# no_plaintext_pii oracle tier (Tiers.Rollup) all read this single registry.
#
# The registry is PLAIN DATA (maps), not `%Samen.Rollup.Spec{}` structs: config
# is evaluated before the app's modules are compiled/loaded, so a struct literal
# here cannot resolve `Samen.Rollup.Spec.__struct__/1`. `Samen.Rollup.specs/0`
# builds `%Spec{}` structs from this data at runtime (`Spec.from_config/1`),
# which also validates the shape fail-closed.
#
# `rol_daily_event_count`: per-day / per-org(correlation) / per-subject event
# counts over `aud_event`. Token/bounded-ID/count columns only — no plaintext PII.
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
  }
]

# Oban config (T2.1 queue taxonomy). The test config overrides with
# `testing: :manual` so job rows are written but not auto-executed (the
# same-tx crash test needs observable job rows; the starvation test starts
# its own Oban supervisor with custom queues).
#
# Host apps wire ONLY their repo (+ plugins), and start Oban through the
# framework seam so the canonical queue taxonomy AND cron are installed for them. The config
# key is `:samen_core` (NOT the host's own otp_app) — every shipped host (demo, driftwood,
# pawchart, samen_web, the emitted app) reads Oban's own config back via
# `Application.fetch_env!(:samen_core, Oban)` below, so that is the app env a host must write
# to (luminary A14 — this comment previously said `:my_app`, which no host does and which
# would raise `ArgumentError` at boot if followed literally):
#
#     config :samen_core, Oban,
#       repo: MyApp.Repo,
#       plugins: [{Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60}]
#
#     # application.ex
#     {Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))}
# B-OBAN: NO hand-listed `queues:`. config.exs is evaluated before dependency
# modules load, so it cannot call `Samen.Jobs.default_queue_config/0` — which is
# exactly why four hosts hand-maintained four DIVERGENT lists and `:webhooks_in`
# ended up configured by none of them (jobs enqueued to an unconfigured queue sit
# `available` forever, silently). The taxonomy is installed at start time instead,
# by `Samen.Jobs.install_defaults/1` in application.ex, and gated by
# `mix samen.verify.oban_queues`.
config :samen_core, Oban,
  repo: SamenCore.TestRepo,
  plugins: false

# T2.6 OTel tracing: db_statement MUST be :disabled on a Samen substrate.
# OpentelemetryEcto records SQL text + bind params by default — disabling it
# ensures no pii_ token / plaintext value serializes into db.statement in any
# span. The LogTelemetry tier of no_plaintext_pii asserts this both at config
# level (Phase 1) and at live-setup time (Phase 2, T2.6).
#
# Host apps MUST call:
#   OpentelemetryEcto.setup([:my_app, :repo], db_statement: :disabled)
# in their application start — and configure the same key so the CI tier can
# verify it:
#   config :my_app, :opentelemetry_ecto, db_statement: :disabled
config :samen_core, :opentelemetry_ecto, db_statement: :disabled

# OTel SDK: in test we use the simple (synchronous) processor + the pid
# exporter so tests can assert on spans inline. In prod, the host configures
# its own exporter (OTLP → Honeycomb/Tempo/etc.).
config :opentelemetry,
  span_processor: :simple,
  traces_exporter: :none

# ADR-052 §2.1 — Logger governance. Phoenix is in samen_core's own build (an optional dependency, with ash_json_api), and logs
# request params through this ONE filter. A KEEP-list is default-DENY: every param value not named here prints as `[FILTERED]`
# (Phoenix's default, ["password"], is a deny-list, default-ALLOW). The `no_plaintext_pii` tier `:logger` fails on anything else.
config :phoenix, :filter_parameters,
  {:keep, ~w(id org org_id page per_page limit cursor after before sort sort_by order dir)}

import_config "#{config_env()}.exs"
