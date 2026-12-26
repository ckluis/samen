import Config

config :samen_web, Samen.WebTest.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  database: "samen_web_test" <> System.get_env("SAMEN_TEST_DB_SUFFIX", ""),
  pool: Ecto.Adapters.SQL.Sandbox,
  # pool_size 20 + queue slack (mirrors samen_core config/test.exs, WS-B B9 gate F1 /
  # WS-F4 QA): the render suite fans out many concurrent DB-backed reads under the
  # shared sandbox; the default 4s queue timeout could hit checkout pressure under an
  # unlucky seed. Headroom kills the flake — not a correctness change.
  pool_size: 20,
  queue_target: 200,
  queue_interval: 2_000

config :logger, level: :warning

# Quiet Ecto's per-query debug logging in the test suite (the render tests issue many reads).
config :samen_web, Samen.WebTest.Repo, log: false

# Ash notifications are structurally "missed" under the SQL sandbox: every test body runs
# inside a checked-out transaction, so `Ash.Notifier.notify/1` can never fire and Ash logs a
# ~20-line warning WITH a captured `Process.info(self(), :current_stacktrace)` for each write.
# This suite writes through Ash 1389 times per run — 54k lines of guaranteed-noise output that
# drowns the failures a reader is scrolling for, and that makes the gate unprofilable (a
# per-line timestamping filter over this tier inflates it from 38.5s to 82s). samen_core
# (config/config.exs) and driftwood (config/test.exs) already set this; samen_web was the
# outlier. Test-env only — dev/prod keep Ash's default :warn.
config :ash, :missed_notifications, :ignore

# The library does not boot an application supervisor; the test setup starts the repo.
config :samen_web, start_repo?: false

config :samen_core, Oban, testing: :manual, plugins: false

# T82 fix round (fail-honest MED): Samen.Fleet.Registry.cockpit_identity/1
# refuses (fail-honest) unless a host EXPLICITLY configures
# :fleet_local_credential — this test suite opts into the reference
# (non-durable in-process) implementation explicitly, mirroring
# samen_core/config/test.exs.
config :samen_core, :fleet_local_credential, Samen.Fleet.LocalCredential.Agent

# A5 (AC-G5-3): the sample-data offer is FAIL-CLOSED by default (env defaults :prod,
# enabled defaults false). The test host declares its env; the RP-G5-3 red path
# overrides this at runtime to prove the prod-without-flag refusal.
config :samen_web, Samen.Web.SampleData, env: :test

# The test-support host domains exist only in :test (test/support). Register them under
# :samen_web (for `mix ash.*` niceties) but NOT under :samen_core :ash_domains — the render
# tests + PiiResolution reference resources by module directly, so samen_core does not need
# to discover them, and listing not-yet-compiled test/support domains during samen_core's
# own compile would raise a spurious "not a Spark DSL module" verifier warning.
config :samen_web,
  ash_domains: [
    Samen.Scopes.Crm,
    Samen.WebTest.Billing,
    Samen.WebTest.Support,
    Samen.Scopes.Work,
    Samen.Scopes.Calendar,
    Samen.Scopes.Marketing,
    Samen.WebTest.Operator,
    Samen.Scopes.Identity,
    Samen.Scopes.Primitives,
    Samen.Scopes.Approvals,
    Samen.WebTest.RichTypes,
    Samen.WebTest.Automation,
    # Every other domain the test host mounts, so `mix samen.verify.indexes` (which reads
    # this list) inspects their tables too instead of silently skipping them.
    Samen.Scopes.Mailbox,
    Samen.Scopes.Chat,
    Samen.Scopes.Views,
    Samen.Scopes.Analytics,
    Samen.WebTest.Fleet,
    Samen.Scopes.Tags,
    Samen.Scopes.Docs,
    Samen.WebTest.Records,
    Samen.Scopes.Outreach,
    Samen.Scopes.Cms,
    # The framework-owned domains whose tables the host migrates (AI agent loop + replay).
    Samen.AI.Domain,
    Samen.Replay.Domain
  ]

# ADR-058: the tables of Identity, Primitives and Approvals came from mounts of this test host, and keep their names. A mount that names
# `Samen.WebTest.Operator` or `Samen.WebTest.Primitives` serves the framework's resources.
config :samen_core, :host_domains, [
  Samen.WebTest.Operator,
  Samen.Scopes.Identity,
  Samen.Scopes.Primitives,
  Samen.Scopes.Approvals,
  Samen.Scopes.Work,
  Samen.Scopes.Calendar,
  Samen.Scopes.Docs,
  Samen.Scopes.Tags,
  Samen.Scopes.Analytics,
  Samen.Scopes.Views,
  Samen.Scopes.Crm,
  Samen.Scopes.Marketing,
  Samen.Scopes.Outreach,
  Samen.Scopes.Mailbox,
  Samen.Scopes.Chat,
  Samen.Scopes.Cms
]

config :samen_core, Samen.Scopes.Identity,
  adopted_from: Samen.WebTest.Operator,
  prefixes: [
    org: "woo", user: "wou", membership: "wom", role: "wor", api_key: "wok", invitation: "won",
    credential: "woc", auth_token: "wot", session: "wos", user_identity: "woi", login_failure: "wol"
  ]

config :samen_core, Samen.Scopes.Primitives,
  adopted_from: Samen.WebTest.Primitives,
  prefixes: [notification: "wnn", notification_preference: "wnp", file: "wnf", search_index: "wns", webhook: "wnw", feature_flag: "wng"]

# The records any app keeps: the tables came from mounts of this app too.
config :samen_core, Samen.Scopes.Work, adopted_from: Samen.WebTest.Work, prefixes: [project: "wwp", task: "wwt"]
config :samen_core, Samen.Scopes.Calendar, adopted_from: Samen.WebTest.Calendar, prefixes: [event: "wce"]
config :samen_core, Samen.Scopes.Docs, adopted_from: Samen.WebTest.Docs, prefixes: [doc: "wdd", note: "wdn"]
config :samen_core, Samen.Scopes.Tags, adopted_from: Samen.WebTest.Tags, prefixes: [tag: "wtt", tagging: "twt"]
config :samen_core, Samen.Scopes.Analytics, adopted_from: Samen.WebTest.Analytics, prefixes: [product_event: "wan"]
config :samen_core, Samen.Scopes.Views, adopted_from: Samen.WebTest.Views, prefixes: [saved_view: "wvs"]

# The scopes of sales: contacts and deals, vendors and leads, campaigns, sequences and mailboxes.
config :samen_core, Samen.Scopes.Crm,
  adopted_from: Samen.WebTest.Crm,
  prefixes: [company: "swc", person: "swp", pipeline: "swi", opportunity: "swo", attachment: "swt"]

# The conversations, and the articles of the help centre.
config :samen_core, Samen.Scopes.Chat,
  adopted_from: Samen.WebTest.Chat,
  prefixes: [chat_thread: "wct", chat_participant: "wcp", chat_message: "wcm", chat_disclosure_setting: "wcd"]

config :samen_core, Samen.Scopes.Cms,
  adopted_from: Samen.WebTest.Cms,
  prefixes: [
    page: "cwp", post: "cpw", block: "wcb", media: "cwm", navigation: "wcn", seo_meta: "wcs",
    page_version: "pcv", post_version: "pvc", block_version: "cvb"
  ]

config :samen_core, Samen.Scopes.Marketing,
  adopted_from: Samen.WebTest.Marketing,
  prefixes: [
    campaign: "wmc", segment: "wmg", subscriber: "wms", template: "wmt",
    send: "wmn", email_event: "wme", suppression: "wmp", consent_event: "wmv"
  ]

config :samen_core, Samen.Scopes.Outreach,
  adopted_from: Samen.WebTest.Outreach,
  prefixes: [sequence: "wso", enrollment: "woe", step_send: "ows"]

config :samen_core, Samen.Scopes.Mailbox, adopted_from: Samen.WebTest.Mailbox, prefixes: [connection: "mwc", mail_message: "wmm"]

config :samen_core, Samen.Scopes.Approvals, adopted_from: Samen.WebTest.Approvals, prefixes: [approval: "wav"]

# The test host mounts `Samen.AI.Domain` for the agent-loop tables (`ai_agent_*`) but deliberately
# migrates neither the Prompt nor the support-draft table. `mix samen.verify.indexes` prints these
# as NOT inspected, and fails if an entry goes stale (its table appears).
config :samen_web, :index_unmounted, %{
  Samen.AI.Prompt => "the samen_web test host does not migrate ai_prompt (no prompt registry under test)",
  Samen.AI.SupportReplyDraft =>
    "the samen_web test host does not migrate ai_support_reply_draft (draft rendering is tested in memory)"
}

# T84b / P8 (phase6-punchlist) — `mix samen.verify.fleet_wire`'s closed-catalog
# MEMBERSHIP check (Samen.Fleet.Report.Catalogs, Samen.Fleet.Report.Schema.validate/2)
# needs a REAL declared catalog to smoke-check against — a fixture, not production
# vocabulary. Declaring it here has NO effect on any other fleet test: the ingest
# HTTP path (Samen.Web.Fleet.{Ingress,CockpitIngress}) calls Schema.validate/1
# (the 1-arg default, catalogs: %{}), and Samen.Fleet.Report.build/1's own default
# emits empty checks/oban/mrr_by_tier/activity_counts lists, so no existing fleet
# test payload carries a catalog-shaped value this config could reject.
config :samen_web, :fleet_wire_catalogs,
  closed_check_catalog: ~w(db_reachable redis_reachable queue_healthy),
  closed_plan_tier_catalog: ~w(free pro enterprise),
  closed_app_queue_catalog: ~w(mailers webhooks reports),
  closed_audit_taxonomy_catalog: ~w(login logout org_update billing_update)

# B-SEC (luminary pre-merge, S5) — the endpoint of the LiveView-driving tenant-authz red-path suite (`test/samen/web/tenant_authz_live_test.exs`).
# Before it, NO test in the repo drove a tenant LiveView through a real router: every
# tenant-authn proof asserted `Samen.Web.CurrentOrg.resolve/3` as a unit function, which is why
# the `handle_params`-on-dead-render bypass passed every gate. `server: false` — the suite drives
# it through Phoenix.ConnTest / Phoenix.LiveViewTest, never a listening socket.
config :samen_web, Samen.WebTest.SecurityEndpoint,
  secret_key_base: String.duplicate("samen-web-security-probe-", 4),
  live_view: [signing_salt: "sec-probe-lv"],
  # ARCH-13: `Endpoint.broadcast/3` ("disconnect" on a session's live_socket_id) needs a PubSub.
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

# Modules mounted on the operator plane by the route macros alone (`test/samen/web/operator_plane_mount_test.exs`).
config :samen_web, Samen.WebTest.OperatorMountEndpoint,
  secret_key_base: String.duplicate("samen-web-operator-mount-", 4),
  live_view: [signing_salt: "op-mount-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

# The signed-in landing proofs (`test/samen/web/home_landing_test.exs`) drive a second router + endpoint of the
# same shape: the framework sign-in routes, the onboarding wizard and the home page over the test host's Identity
# namespace. `server: false`, like the endpoint above.
config :samen_web, Samen.WebTest.HomeEndpoint,
  secret_key_base: String.duplicate("samen-web-home-landing-", 4),
  live_view: [signing_salt: "home-landing-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

# The operator sign-in proofs (`operator_sign_in_test.exs`): the generated app's operator wiring behind the sign-in.
config :samen_web, Samen.WebTest.OperatorSignInEndpoint,
  secret_key_base: String.duplicate("samen-web-operator-signin-", 4),
  live_view: [signing_salt: "operator-signin-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

# The account-footer and dead-link proofs (`account_footer_test.exs`, `no_dead_links_test.exs`) drive two more routers
# of the same shape, over a CSRF-protected browser pipeline: every module surface, and a subset labelled the way a
# generated app's router labels it.
config :samen_web, Samen.WebTest.AccountFooterEndpoint,
  secret_key_base: String.duplicate("samen-web-account-footer-", 4),
  live_view: [signing_salt: "account-footer-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

config :samen_web, Samen.WebTest.AccountFooterPrefixEndpoint,
  secret_key_base: String.duplicate("samen-web-account-footer-prefix-", 3),
  live_view: [signing_salt: "account-footer-prefix-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

config :samen_web, Samen.WebTest.AccountFooterSubsetEndpoint,
  secret_key_base: String.duplicate("samen-web-account-footer-subset-", 3),
  live_view: [signing_salt: "account-footer-subset-lv"],
  pubsub_server: Samen.WebTest.PubSub,
  render_errors: [formats: [html: Samen.WebTest.SecurityErrorHTML], layout: false],
  server: false

# NOTE: the fictional host app the probe arms/disarms (`:samen_web_security_test_host`) is
# deliberately NOT configured here — it is not a real dependency, and an unset
# `:auth_required?` already reads as DISARMED (`Application.get_env(app, :auth_required?, false)`).
# The suite flips it at runtime via `Samen.WebTest.SecurityHost.arm!/0`.

# A5 fold F1 (ADR-047; the A4 verifier's R2): the approver-membership seam pointed at the
# REAL materialized Identity mount the test support carries, so `Samen.Identity.ActiveMember`'s
# Ash-RESOURCE path is exercised against a genuine `use Samen.Scopes.Identity` Membership
# table (samen_core exercises the {module, function} path against a fixture). Test-env only:
# `Samen.WebTest.Operator` is test-support, and an unwired env must stay fail-closed.
config :samen_core, Samen.Identity.ActiveMember, membership: Samen.Scopes.Identity.Membership

# The read-failure injection seam (Samen.Web.Reads.Guard): compiled in for THIS app's own test
# env only, so a test can make one named read fail through the real failure path. Every other
# env (prod, dev, and the verticals that depend on samen_web) compiles it out.
config :samen_web, :read_fault_seam, true

# Signs keyset cursors (`page[after]` / `page[before]`): a cursor changed after it was issued is refused. This is a local value;
# production has no key unless config/runtime.exs sets one.
config :ash, keyset_signing_secret: "samen_web_local_dogfood_keyset_signing_secret_at_least_32_bytes"

# A test reads the mail a request sent right after the request: the auth mail is sent inline here (production sends it
# after the answer, off the request: `Samen.Delivery.AuthMailer.dispatch_later/3`).
config :samen_core, Samen.Delivery.AuthMailer, async: false

# The binding's test seams (`Samen.Kms.Binding`) are compiled in only where this is set: a test build, never a production one.
config :samen_core, :binding_test_seams, true
