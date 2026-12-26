import Config

# ADR-036 D1 / ADR-037 §5.2: AshMoney/ex_money wiring — the mounted test-support
# CRM Opportunity / Billing Price Money attributes. No FX feature — the background
# exchange-rate poller stays off.
# Ash 3.32+ (CVE-2026-82752): string `min_length`/`max_length`, the `string_length`
# validation and `string_length/1` count UNICODE CODEPOINTS — how Postgres counts — so a
# length bound actually bounds the stored value. Grapheme counting (the old behaviour)
# lets one "character" carry an unbounded number of combining marks.
config :ash, default_string_length_count: :codepoints

config :ash, :known_types, [AshMoney.Types.Money]
config :ex_money, auto_start_exchange_rate_service: false

# samen_web is a LIBRARY — in a host app the host owns this config. These entries
# exist ONLY for the standalone test-support host (Samen.WebTest.*), so the framework
# render tests can materialize real scope resources + exercise PiiResolution against a
# scratch repo, with NO dependency on any vertical.

config :samen_web,
  ecto_repos: [Samen.WebTest.Repo]

# NOTE: the test-support host domains (Samen.WebTest.{Crm,Billing,Support}) live in
# test/support and exist ONLY in :test — they are registered as :ash_domains in
# config/test.exs, not here, so a dev/prod compile of this LIBRARY does not try to verify
# domains that aren't loaded.

config :ash, disable_async?: true

config :samen_web, Samen.WebTest.Repo,
  migration_primary_key: [name: :id, type: :binary_id]

# Wire the test repo into every samen_core repo seam PiiResolution/vault need. Mirrors
# driftwood/config/config.exs so the tenant-clear / operator-masked resolution paths
# behave identically against the samen_web scratch DB.
config :samen_core, :reveal_grant, Samen.Reveal.Grants
config :samen_core, :reveal_grant_repo, Samen.WebTest.Repo
config :samen_core, :non_pii_repo, Samen.WebTest.Repo
config :samen_core, :verify_repo, Samen.WebTest.Repo
config :samen_core, :vault_repo, Samen.WebTest.Repo
config :samen_core, :impersonation_repo, Samen.WebTest.Repo

# UXD-04 follow-up (W5): `swp_engagement_note` is an operational shadow column added
# by priv/repo/migrations/20260905100000_expand_add_person_engagement_note.exs, not an
# Ash attribute, so it is allow-listed here rather than catalogued — same pattern as
# driftwood/config/config.exs's `stl_settlement_note` entry.
config :samen_web, :catalog_parity_allow_list, [
  {"swp_person", "swp_engagement_note"}
]

# The framework lists the column of the app's own and leaves it alone.
config :samen_core, :schema_extras, %{"swp_person" => ["swp_engagement_note"]}

# ADR-058 §6: fields of the operator's own, on a company and a contact of the CRM, on a campaign and a segment, on a workflow and a run, on an article, on a conversation, on the organisation itself, on a task and a project of Work, and on the record screen's two
# fixtures. Their columns are in priv/repo/migrations/20261223120000_operator_fields.exs, 20261231110000_operator_fields_2.exs, 20261231130000_operator_fields_3.exs and 20261231150000_operator_fields_4.exs.
config :samen_core, :operator_fields, %{
  "Samen.Scopes.Crm.Company" => [
    credit_limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
    tax_id: [type: :text, label: "Tax number", vault: :pii_tax_id, written_by: :tenant],
    segment: [type: :choice, values: [:key_account, :small], not_personal: "how the company is ranked", written_by: :tenant],
    head_office: [type: :address, label: "Head office", vault: :pii_address, written_by: :tenant],
    insured: [type: :boolean, not_personal: "a yes or no", written_by: :tenant],
    response_time: [type: :duration, not_personal: "a commercial term", written_by: :tenant]
  ],
  "Samen.Scopes.Identity.Org" => [
    credit_limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
    invoice_day: [type: :number, label: "Invoice day", not_personal: "a day of the month", written_by: :tenant]
  ],
  "Samen.Scopes.Work.Task" => [
    budget: [type: :money, label: "Budget", not_personal: "a commercial term"],
    contact: [type: :text, label: "Whom to call", vault: :pii_contact, written_by: :tenant],
    stage: [type: :choice, values: [:first_visit, :follow_up], not_personal: "a step of the work", written_by: :tenant]
  ],
  "Samen.Scopes.Work.Project" => [
    client_code: [type: :text, label: "Client code", not_personal: "a code of the administration", written_by: :tenant]
  ],
  "Samen.Scopes.Crm.Person" => [
    call_name: [type: :text, label: "Call name", vault: :pii_call_name, written_by: :tenant],
    channel: [type: :choice, values: [:by_phone, :by_mail], label: "Best reached", not_personal: "a way to reach the person", written_by: :tenant],
    allowance: [type: :money, label: "Allowance", not_personal: "a commercial term"]
  ],
  "Samen.Scopes.Marketing.Campaign" => [
    budget: [type: :money, label: "Budget", not_personal: "a commercial term"],
    cost_center: [type: :text, label: "Cost center", not_personal: "a code of the administration", written_by: :tenant],
    author: [type: :text, label: "Author", vault: :pii_author, written_by: :tenant]
  ],
  "Samen.Scopes.Marketing.Segment" => [
    team: [type: :text, label: "Team", not_personal: "a name of a department", written_by: :tenant],
    ceiling: [type: :money, label: "Ceiling", not_personal: "a commercial term"]
  ],
  "Samen.WebTest.Automation.Workflow" => [
    department: [type: :text, label: "Department", not_personal: "a name of a department", written_by: :tenant],
    asked_by: [type: :text, label: "Asked for by", vault: :pii_asked_by, written_by: :tenant],
    rate: [type: :money, label: "Rate", not_personal: "a commercial term"]
  ],
  "Samen.WebTest.Automation.Run" => [
    billed: [type: :boolean, label: "Billed", not_personal: "a yes or no"]
  ],
  "Samen.Scopes.Cms.Post" => [
    review_on: [type: :date, label: "Look again on", not_personal: "a day in the work of the editors", written_by: :tenant],
    reviewer: [type: :text, label: "Reviewer", vault: :pii_reviewer, written_by: :tenant],
    fee: [type: :money, label: "Fee", not_personal: "a commercial term"]
  ],
  "Samen.Scopes.Chat.ChatThread" => [
    order_number: [type: :number, label: "Order number", not_personal: "a number of the administration", written_by: :tenant],
    call_back: [type: :text, label: "Call back", vault: :pii_call_back, written_by: :tenant],
    credit: [type: :money, label: "Credit", not_personal: "a commercial term"]
  ],
  "Samen.WebTest.Records.Item" => [
    limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
    tax_id: [type: :text, label: "Tax number", vault: :pii_tax_id, written_by: :tenant],
    remark: [type: :text, not_personal: "a note about the goods", written_by: :tenant]
  ],
  "Samen.WebTest.Records.Loose" => [
    region: [type: :choice, values: [:north, :south], label: "Sales region", not_personal: "a sales region", written_by: :tenant, required: true]
  ]
}

# ADR-047 A5: the agent-loop resources back the tenant AgentLive + operator
# AgentHealthLive surfaces, so samen_web's scratch DB carries their tables (the three
# migrations mirror samen_core's test_repo byte-for-byte apart from the module name) and
# the compile_env repo seams point at it. Without this the resources would compile
# against SamenCore.TestRepo and no render test could exercise a real vault-routed
# transcript.
config :samen_core, :samen_ai_agent_run_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_agent_turn_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_agent_kill_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_agent_fold_source_repo, Samen.WebTest.Repo

# Plan O1 (ADR-043 §3.2c): the model-call trace table (`ai_model_call`) lives in samen_web's scratch DB too
# (migration: the two-line Samen.AI.ModelCall.Migration delegate), so the test host stores a row per model call.
config :samen_core, :samen_ai_model_call_repo, Samen.WebTest.Repo

# ADR-063: the datasets evals of AI features run on (`ai_eval_dataset`, `Samen.AI.EvalDataset`).
config :samen_core, :samen_ai_eval_dataset_repo, Samen.WebTest.Repo

# The support-reply drafts keep a repo of their own that this host never starts: the tests of a host whose draft repo is absent
# or down need one. Every other framework resource without a key here compiles for this host's repo (`Samen.Repo`).
config :samen_core, :samen_ai_support_reply_draft_repo, SamenCore.TestRepo

# ADR-052 P2: the replay capture tables (Samen.Replay.Session / Frame) live in samen_web's
# scratch DB too, so the recorder suite persists a REAL captured tenant session and scans the
# raw JSONB (migration: the two-line Samen.Replay.Migration delegate).
config :samen_core, :samen_replay_repo, Samen.WebTest.Repo


config :phoenix, :json_library, Jason

# Oban base config (the vault/erasure machinery references it). Manual in test.
config :samen_core, Oban,
  repo: Samen.WebTest.Repo,
  queues: false,
  plugins: false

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
