defmodule Demo.AiGroundingCatalogTest do
  @moduledoc """
  T66 — the D9 runtime catalog (`Samen.AI.Catalog`, ADR-043 §8) wired into demo, the
  API-only dogfood host. Demo authors ZERO new lines for this (the leverage guard,
  INV-5): `Samen.AI.Catalog.schema/1`'s default entry point reads the SAME cross-host
  `config :samen_core, :host_domains` registry demo already sets in
  `demo/config/config.exs` for `mix samen.verify.catalog_parity` and friends (see
  `Demo.E6CatalogAdoptionProbeTest` for the sibling adoption-probe precedent) — so a
  host that already registered its domains for the shipped verifiers gets AI
  grounding for free.

  Proves, from the ACTUAL host app (not samen_core's isolated fixtures):

    * the ≈0-LOC claim — `Samen.AI.Catalog.schema()` with NO arguments surfaces
      demo's own PII-bearing resource (`Demo.Crm.Contact` / `cnt_contact`), because
      demo's existing config already registers it;
    * `Samen.AI.complete/4` (the kernel) auto-populates `:grounding` from that same
      catalog inside demo's own process — the "kernel consumes it for grounding"
      done-criterion, proven at the host, not just in samen_core.
  """
  use ExUnit.Case, async: true

  alias Samen.AI
  alias Samen.AI.{Catalog, MaskedPayload, Provider}

  setup do
    Provider.Fake.reset()
    :ok
  end

  test "Samen.AI.Catalog.schema/0 surfaces demo's cnt_contact table with NO authored wiring" do
    dict = Catalog.schema()
    table_names = dict["tables"] |> Enum.map(& &1["table_name"])

    assert "cnt_contact" in table_names,
           "demo's own PII-bearing Contact resource must appear via the ambient " <>
             ":samen_core, :host_domains registry — no new wiring authored for T66"

    [contact_table] = Enum.filter(dict["tables"], &(&1["table_name"] == "cnt_contact"))
    by_col = Map.new(contact_table["fields"], fn f -> {f["column_name"], f["pii"]} end)

    # Plane-aware metadata (pii flag), NO sample values (same probe as samen_core's).
    assert by_col["cnt_full_name"] == true
    assert by_col["cnt_emails"] == true
    assert by_col["cnt_id"] == false

    for field <- contact_table["fields"] do
      refute Map.has_key?(field, "sample")
      refute Map.has_key?(field, "value")
    end
  end

  test "Samen.AI.complete/4 auto-populates :grounding from the catalog inside demo, unwired" do
    assert {:ok, %AI.Completion{}} = AI.complete(:demo_actor_scope, "summarize this contact", %{})

    assert [{:complete, %MaskedPayload{grounding: grounding}}] = Provider.Fake.sent_payloads()

    table_names = grounding.schema["tables"] |> Enum.map(& &1["table_name"])
    assert "cnt_contact" in table_names

    # Derived, not hand-written: matches a fresh direct catalog call byte-for-byte.
    assert grounding.schema == Catalog.schema()
  end

  test "the CRM blueprint's meaning reaches demo's catalog with zero host code (ADR-043 §8a)" do
    [opp] = Enum.filter(Catalog.schema()["tables"], &(&1["table_name"] == "opp_opportunity"))
    by_name = Map.new(opp["fields"], &{&1["logical_name"], &1})

    assert opp["description"] =~ "sales deal"
    assert opp["synonyms"] == ["deal"]

    assert by_name["value"]["description"] =~ "Expected value"
    assert "amount" in by_name["value"]["synonyms"]
    assert by_name["value"]["units"] =~ "ISO 4217"
    assert by_name["status"]["allowed_values"] == ["open", "won", "lost", "on_hold"]
    # the belongs_to source attribute is described by its relationship
    assert by_name["company_id"]["description"] == "The company this deal is with, if any."
    # framework-injected
    assert is_binary(by_name["org_id"]["description"])
  end

  test "the Identity blueprint's descriptions reach demo's catalog and say what the code enforces (B1)" do
    tables = Map.new(Catalog.schema()["tables"], &{&1["table_name"], &1})
    key = Map.fetch!(tables, "key_api_key")
    by_name = Map.new(key["fields"], &{&1["logical_name"], &1})

    assert key["description"] =~ "SHA-256 digest of the key is stored"
    # the synonym "api token" was dropped: in driftwood it lands on a table the API does not authenticate against
    refute Map.has_key?(key, "synonyms")

    # a credential stores a digest, never the key; the description must say so
    assert by_name["token_digest"]["description"] =~ "the raw key is never stored"
    # the belongs_to source attribute is described by its relationship
    assert by_name["membership_id"]["description"] =~ "membership that minted the key"

    # secrets: a vault reference is named, never a value; the resource refuses every actor
    totp = tables |> Map.fetch!("crd_credential") |> Map.fetch!("fields") |> Enum.find(&(&1["logical_name"] == "totp_secret"))
    assert totp["description"] =~ "stored in the pii_secret vault, never in this row"
    assert totp["description"] =~ "its policies refuse every actor"
  end

  # A described security rule is only as good as the behaviour behind it. Each pair below names the existing
  # behavioural test (file + test name) that exercises the rule through the real policy path: if that test is
  # renamed or removed, the text no longer has a witness and this test fails until the pairing is repaired.
  defp assert_witness!(path, name) do
    full = Path.expand("../../" <> path, __DIR__)
    assert File.exists?(full), "witness file missing: #{path}"
    assert File.read!(full) =~ ~s(test "#{name}"), "witness test missing from #{path}: #{name}"
  end

  test "the Identity security sentences in demo's catalog match the rules their witnesses prove (B1)" do
    tables = Map.new(Catalog.schema()["tables"], &{&1["table_name"], &1})
    fields = fn table -> tables |> Map.fetch!(table) |> Map.fetch!("fields") |> Map.new(&{&1["logical_name"], &1}) end
    key = fields.("key_api_key")
    invitation = fields.("inv_invitation")
    membership = fields.("mbs_membership")
    org = fields.("ido_org")
    authz = "samen_web/test/samen/web/identity_authz_test.exs"

    # --- key expiry: clamped at create, only shortened by update, refused by the shared lookup at or past it
    expires = key["expires_at"]["description"]
    assert expires =~ "Create clamps it to at most 365 days ahead (90 days when empty)"
    assert expires =~ "an update that sets it can only shorten it and refuses a revoked or expired key"
    assert expires =~ "Samen.Scope.ApiKey.active_query refuses a key at or past it"
    assert Samen.Scope.ApiKey.max_ttl_seconds() == 365 * 24 * 60 * 60
    assert Samen.Scope.ApiKey.default_ttl_seconds() == 90 * 24 * 60 * 60
    now = ~U[2026-01-01 00:00:00Z]
    assert Samen.Scope.ApiKey.expired?(%{expires_at: now}, now)
    refute Samen.Scope.ApiKey.expired?(%{expires_at: DateTime.add(now, 1, :second)}, now)
    assert_witness!(authz, "RED: expiry is clamped on every write that sets it (default create and update)")
    assert_witness!(authz, "RED: an admin cannot EXTEND a live key by update (a later time, or nil) — update may only shorten")
    assert_witness!(authz, "RED: an expired key cannot be revived by update, and the shared lookup still refuses it")
    assert_witness!(authz, "RED: a revoked key and an expired key are never resolved; CONTROL: a live key and a legacy nil-expiry key are")

    # --- key revocation: one-way, one action
    revoked = key["revoked_at"]["description"]
    assert revoked =~ "No action accepts it as input; the revoke action sets it once"
    assert revoked =~ "keeps the original instant on a repeat"
    assert_witness!(authz, "RED: an admin cannot un-revoke a key (revocation is one-way)")

    # --- effective role: the lower of the stored role and the membership's current one; non-active refused
    role = key["minter_role"]["description"]
    assert role =~ "effective_role takes the lower of this and that membership's current role, refusing a non-active one"
    org_id = "6f1c5b3a-1111-4111-8111-000000000001"
    keyrow = %{org_id: org_id, minter_role: :admin}
    assert {:ok, :member} = Samen.Scope.ApiKey.effective_role(keyrow, %{org_id: org_id, role: :member, status: "active"})
    assert {:ok, :admin} = Samen.Scope.ApiKey.effective_role(keyrow, %{org_id: org_id, role: :owner, status: "active"})
    assert :error = Samen.Scope.ApiKey.effective_role(keyrow, %{org_id: org_id, role: :owner, status: "suspended"})

    assert_witness!(
      "samen_core/test/scope_api_key_effective_role_test.exs",
      "RED: a membership in another org (or with no/unloaded org) yields no role; CONTROL: the same org yields the capped role"
    )

    assert_witness!(authz, "RED: minter_role may not exceed the bound membership's CURRENT role (an admin claiming :owner via an owner-scoped actor)")

    # --- key scopes: the wording says the scopes ARE enforced on every API request (the lower of scope and role) and that
    # an empty set authorizes nothing; each claim has a witness through the real router, and the policy that does it is
    # on the exposed resources; `api_key_scope_paths_guard_test.exs` proves every key-authenticated path either enforces them or is named
    # in this wording as outside them
    scopes = key["scopes"]["description"]
    assert scopes =~ "A request over the JSON:API and MCP needs a scope that covers the action and a role that allows it"
    assert scopes =~ "no scopes authorizes nothing"
    assert_witness!("demo/test/mcp_endpoint_test.exs", "RED: a key scoped identity:read is not listed contact_index over /mcp and calling it is refused; CONTROL: crm:read lists and reads it")
    assert scopes =~ "create refuses an empty or malformed set"
    refute scopes =~ "A key's authority at use is its effective role"

    assert Samen.ApiKeyScopeGuard.guarded?(Demo.Crm.Contact)
    scope_witness = "demo/test/api_key_scope_enforcement_test.exs"
    assert_witness!(scope_witness, "RED: a key scoped identity:read is refused /api/v1/contacts; CONTROL: crm:read reads them")
    assert_witness!(scope_witness, "RED: a key with no declared scopes authorizes nothing on the API; CONTROL: the same org reads with scopes")
    assert_witness!(scope_witness, "RED: the scope policy precedes a bypass; CONTROL: the same role writes once its scope says write")
    assert_witness!("samen_web/test/samen/web/api_keys_hygiene_test.exs", "RED: minting with no scopes is refused; CONTROL: a key with a scope mints")

    # --- mark_used is system-only
    assert key["last_used_at"]["description"] =~ "through the system-only mark_used action"
    assert_witness!(authz, "RED: an authorized admin (or owner) cannot forge last_used_at; CONTROL: the auth path (no actor) still stamps it")

    # --- invitation: pending with a 14-day expiry on every create, role rule, no edits afterwards
    invited = invitation["role"]["description"]
    assert invited =~ "Creating needs a verified admin or owner and a role strictly below their own"
    assert invited =~ "no actor can edit it afterwards"
    assert invitation["expires_at"]["description"] =~ "14 days after creation, set by every create"
    refute Samen.Scope.Role.may_manage?(:admin, :admin)
    assert Samen.Scope.Role.may_manage?(:owner, :admin)

    assert_witness!("samen_web/test/samen/web/auth/invitation_test.exs", "RED: an admin cannot invite another admin (the offered role must be STRICTLY below the inviter's own)")
    assert_witness!(authz, "RED: even an owner has no generic update (role/status/email are not actor-writable after creation)")
    assert_witness!(authz, "RED: status is not an input of the generic create (accepted, revoked, junk); CONTROL: without one the row is pending with a 14-day expiry")
    assert_witness!(authz, "RED: a direct create (not through Invite.create) always carries the 14-day expiry")

    # --- membership: out-rank the stored role and the new one; one membership per user and org; only active counts
    assert membership["role"]["description"] =~ "changing or deleting a row also needs its stored role strictly below"
    assert tables["mbs_membership"]["description"] =~ "a create is refused when the user already has a membership there"
    assert membership["status"]["description"] =~ "Only an active membership resolves a role in the organization for a signed-in session or an API key"
    assert_witness!(authz, "RED: an admin cannot demote or suspend an owner or a peer admin (role, status, or both in one write); CONTROL: it can demote a member")
    assert_witness!(authz, "RED: an admin cannot add a second :viewer row for the owner or a peer admin; CONTROL: the owner still resolves as owner, and a fresh user can be added")
    assert_witness!(authz, "RED: a suspended member's EXISTING session resolves no actor and no access to the org; CONTROL: active, and active again after reactivation")

    # --- org: slug check, session cap counts live sessions only
    assert org["slug"]["description"] =~ "refuse a non-empty slug that matches another organization's slug (trimmed, ignoring case) or id"
    assert org["max_concurrent_sessions"]["description"] =~ "live (unrevoked, unexpired) sessions"
    assert_witness!(authz, "RED: `Acme`, ` acme ` and `ACME` collide with `acme`, on update and on create; CONTROL: a different slug is free")
    assert_witness!(authz, "RED: an abandoned EXPIRED session does not occupy a slot, so the live session is not evicted; CONTROL: two live sessions still evict the oldest")

    # --- demo mounts Identity with the public API, so the vault-field wording names the planes PiiResolution implements
    user = fields.("usr_user")
    assert user["full_name"]["description"] =~ "A tenant-plane actor reads it in clear"
    assert user["full_name"]["description"] =~ "an operator only under a reveal grant (else omitted; masked while impersonating)"
    assert user["full_name"]["description"] =~ "AI egress masks it; only a completion call can carry it in clear"
    # the egress sentence's behaviour: a live grant reveals on :complete only (:mcp masks it, :embed refuses a vault field)
    assert_witness!("samen_core/test/ai/mcp_test.exs", "(b) the SAME live grant reveals on :complete but MASKS on :mcp")
    assert_witness!("samen_core/test/ai_eval/ai_plane_redteam_test.exs", "embed_field on a 🔒 field is refused and the vector store carries no canary; a non-PII body embeds")
    # (the behaviours behind the Org, ApiKey, Invitation, Membership and User sentences run in
    # `Demo.IdentityCatalogBehaviourTest`; the witnesses above pin the samen_web suites that prove the rest)
  end

  # A witness whose name continues on a second string literal is matched by its leading text.
  defp assert_witness_prefix!(path, prefix) do
    full = Path.expand("../../" <> path, __DIR__)
    assert File.exists?(full), "witness file missing: #{path}"
    assert File.read!(full) =~ ~s(test "#{prefix}), "witness test missing from #{path}: #{prefix}"
  end

  test "the Primitives, Tags, Locations, Calendar and Analytics sentences in demo's catalog match the rules their witnesses prove" do
    tables = Map.new(Catalog.schema()["tables"], &{&1["table_name"], &1})
    fields = fn table -> tables |> Map.fetch!(table) |> Map.fetch!("fields") |> Map.new(&{&1["logical_name"], &1}) end
    text = fn table, field -> fields.(table)[field]["description"] end

    # The behaviour behind the security, limit and lifecycle sentences runs in `Demo.PrimitivesCatalogBehaviourTest`
    # (read next to the live action). The witnesses below pin the suites that prove the rest.
    core = "samen_core/test/"
    web = "samen_web/test/samen/web/"

    # --- notification: the engine honours preferences; the body is masked on a plain read; the inbox sets read_at and status
    assert tables["pnt_notification"]["description"] =~ "unless the recipient's preference suppresses that event type and channel"
    assert text.("pnt_notification", "recipient_id") =~ "the digest batches a recipient's unread notifications"
    assert text.("pnt_notification", "status") =~ "the email worker sets sent or failed. A person can only set read"
    assert text.("pnt_notification", "read_at") =~ "the unread count is the rows where it is empty"
    assert text.("pnt_notification", "metadata") =~ "The engine stores a subject_ref in it"
    assert_witness!(core <> "notifications_engine_test.exs", "a SUPPRESSED (in_app_enabled: false) event type creates NO record and dispatches nothing")
    assert_witness!(core <> "notifications_engine_test.exs", "email is opt-IN: with NO preference row, an email event is suppressed")
    assert_witness!(core <> "notifications_engine_test.exs", "a plain Ash.read of the notification masks rendered_body (%Masked{} by default)")
    assert_witness!(web <> "notifications_inbox_test.exs", "unread badge is fed by unread_count; mark_read decrements; mark_all_read zeroes")
    assert_witness!(web <> "notifications_masking_test.exs", "BOTH directions on the SAME record — tenant clear ∧ operator masked (anti-tautology)")

    # --- files: the storage key is minted by upload; fresh uploads are quarantined; the type and size gates run before storage
    assert tables["pfl_file"]["description"] =~ "A direct create or update that sets a storage key is refused; Samen.Files.upload sets it"
    assert text.("pfl_file", "search_vector") =~ "Samen.Search does not read it and matches the registered fields directly"
    assert_witness_prefix!(core <> "files_upload_test.exs", "RP-FI-1: a direct Ash.create carrying a storage_key (bypassing upload/3) is REFUSED")
    assert_witness_prefix!(core <> "files_upload_test.exs", "RP-FI-1 update: a direct Ash.update repointing storage_key (bypassing upload/3) is REFUSED")
    assert_witness!(core <> "files_upload_test.exs", "a freshly uploaded file lands :quarantined, NOT :active")
    assert_witness!(core <> "files_upload_test.exs", "an over-size upload is refused BEFORE Storage.put — no bytes written")
    assert_witness_prefix!(core <> "files_upload_test.exs", "a non-allowlisted content type is refused BEFORE Storage.put")

    # --- search registry: only registered, enabled, non-vault fields are searched
    assert text.("psh_search_index", "vector_column") =~ "Samen.Search builds its match from the registered field names instead"
    assert text.("psh_search_index", "ts_config") =~ "one configuration per resource"
    assert_witness!(core <> "search_engine_test.exs", "a term matching an UNREGISTERED column returns nothing; registering it widens")
    assert_witness!("demo/test/primitives_scope_catalog_parity_red_path_test.exs", "SearchIndexGuard raises when a PII-declared field is registered (red path)")

    # --- webhook: the write-time URL check, the delivery-time check, signing, and the endpoint fields
    assert text.("pwh_webhook", "signing_secret") =~ "Secret that signs each delivery (HMAC, in the Samen-Signature header)"
    assert text.("pwh_webhook", "event_types") =~ "reads an empty list as every type"
    assert text.("pwh_webhook", "status") =~ "the framework's delivery worker does not change it"
    assert text.("pwh_webhook", "failure_count") =~ "The framework's delivery worker does not write it"
    assert text.("pwh_webhook", "last_delivered_at") =~ "the framework's delivery worker does not set it"
    assert_witness!(core <> "egress/url_validation_test.exs", "#25 RED: a cloud-metadata URL cannot be registered")
    assert_witness!(core <> "egress/url_validation_test.exs", "#25 RED: an UPDATE to a private URL is refused too (and a public one is not)")
    assert_witness!(core <> "webhook_delivery_test.exs", "the signed header is verifiable with the correct secret")

    # --- feature flags: the master switch, bucketing, the targeting allowlist, the owner organization's rows
    assert text.("pff_feature_flag", "name") =~ "The engine reads only the owner organization's row of that name; two rows of one name there make the flag off"
    assert text.("pff_feature_flag", "stage") =~ "Evaluation does not read it"
    assert text.("pff_feature_flag", "variants") =~ "the same every time, in proportion to the weights"
    assert_witness!(core <> "feature_flags_engine_test.exs", "kill switch (enabled == false) short-circuits everything, even at 100% rollout")
    assert_witness!(core <> "feature_flags_engine_test.exs", "SABOTAGE TWIN: a :rand-based bucket breaks the monotonic-ramp stability")
    assert_witness!(core <> "feature_flags_engine_test.exs", "a target rule keyed on a PII attribute (email) is REFUSED at flag create")
    assert_witness_prefix!(core <> "feature_flags_engine_test.exs", "CROSS-TENANT: a tenant's row of the same name cannot turn the flag ON")
    assert_witness!(core <> "feature_flags_engine_test.exs", "two rows of one name in the owner org are ambiguous: OFF, not a guess")
    assert_witness!(core <> "feature_flags_engine_test.exs", "a multivariate ON flag assigns a variant deterministically + builds the assignment payload")

    # --- tags: unique live names, the bounded palette, one attachment per object, same-organization tags and subjects
    assert text.("dtt_tag", "color") =~ "chosen from a fixed palette rather than free hex values"
    assert text.("tdt_tagging", "subject_id") =~ "A create is refused unless that row exists in the same organization and is not archived"
    assert tables["tdt_tagging"]["relationships"] |> Enum.find(&(&1["name"] == "tag")) |> Map.fetch!("description") =~ "unless the tag belongs to the same organization"
    assert_witness!(core <> "tags_scope_test.exs", "RED: a duplicate Tag name within the SAME org is refused")
    assert_witness!(core <> "tags_scope_test.exs", "an ARCHIVED Tag's name is reusable (ADR-040 §5.3 partial-index promise)")
    assert_witness!(core <> "tags_scope_test.exs", "RED: an out-of-palette color is refused")
    assert_witness!(core <> "tags_scope_test.exs", "a Tag attaches to the SAME object at most once (unique per tag+subject)")
    assert_witness!(core <> "tags_scope_test.exs", "RED: a cross-org tag_id is refused at create (DB unchanged)")
    assert_witness_prefix!(web <> "tags_test.exs", "RED: a CROSS-ORG subject ref is INERT")

    # --- locations: org-limited reads, no coordinates, the address masked by plane
    assert_witness!(core <> "locations_scope_test.exs", "an actor never reads another org's Locations (RED); reads its own org's (CONTROL)")
    assert_witness!(core <> "locations_scope_test.exs", "address is the ONLY location-shaped attribute — no lat/lng/geometry column")
    assert_witness_prefix!(core <> "locations_scope_test.exs", "RED: operator-without-grant plane resolves Location.address to %Masked{}")

    # --- calendar: the repeat rule's shape, the write-time guard and bounded expansion; attendees masked by plane
    assert text.("dce_event", "title") =~ "exported as the calendar SUMMARY"
    assert text.("dce_event", "owner_id") =~ "stored as a plain uuid rather than a link to a user row"
    assert_witness!(core <> "calendar_scope_test.exs", "cast_rule/1 rejects an unknown :freq (RED) and accepts every supported one (CONTROL)")
    assert_witness!(core <> "calendar_scope_test.exs", "a monthly rule clamps day-of-month across shorter months (no invalid dates)")
    assert_witness_prefix!(core <> "calendar_scope_test.exs", "write-time guard: an invalid recurrence rule is refused at create (RED)")
    assert_witness_prefix!(core <> "calendar_scope_test.exs", "RED: operator-without-grant plane resolves attendees to %Masked{}")
    assert_witness!(core <> "calendar_scope_test.exs", "kind defaults to :event; :meeting is a legal value")

    # --- analytics: capture refusals, the derived kind and the pseudonymous actor
    assert_witness!(core <> "analytics_track_test.exs", "an UNREGISTERED event name is refused")
    assert_witness!(core <> "analytics_track_test.exs", "a freeform / unregistered prop key is refused (default-deny keys)")
    assert_witness!(core <> "analytics_track_test.exs", "an email-shaped prop value is REFUSED (:pii_rejected), never written")
    assert_witness!(core <> "analytics_track_test.exs", "an email-shaped entity_ref REFUSES the whole event — never a silent scrub-to-nil")
    assert_witness!("demo/test/analytics_capture_test.exs", "a subject_id is pseudonymized to actor_ref (never stored raw)")

    # --- views: no host here mounts the Views scope; its sentences are pinned in samen_web
    assert_witness!(web <> "views_catalog_behaviour_test.exs", "SavedView policy: a view is private to its owner inside the organization, and writes need the member role")
    assert_witness!(web <> "saved_views_test.exs", "a create cannot spoof a foreign owner_id (policy-enforced)")
    assert_witness!(web <> "saved_views_test.exs", "a structured FILTER on a vaulted (🔒) field is refused and not persisted")
  end

  test "the Billing sentences in demo's catalog match the rules their witnesses prove" do
    tables = Map.new(Catalog.schema()["tables"], &{&1["table_name"], &1})
    table = fn resource -> Map.fetch!(tables, AshPostgres.DataLayer.Info.table(resource)) end
    text = fn resource, field -> Enum.find(table.(resource)["fields"], &(&1["logical_name"] == field))["description"] end

    # The access, limit and life-of-a-row sentences run in `Demo.BillingCatalogBehaviourTest`; the witnesses below pin
    # the suites that prove the rest.
    alias Demo.BillingScope.{SubscriptionEvent, Usage, UsageEvent}
    assert text.(UsageEvent, "idempotency_key") =~ "unique within the organization, which is how a repeated capture is recognised"
    assert text.(SubscriptionEvent, "from_plan_id") =~ "empty for a new subscription"
    assert text.(Usage, "reported_quantity") =~ "the next report sends the difference"
    assert_witness!("demo/test/usage_event_ledger_test.exs", "dedup is per org: the same source_ref in another org is a different event")
    assert_witness!("demo/test/usage_tally_test.exs", "a rebuild is idempotent — running it again recomputes the same total, one row per metric")
    assert_witness!("demo/test/usage_tally_test.exs", "backwards is refused (it would re-report usage the provider already has)")
  end

  test "the Support, Marketing, CMS, Docs and Work sentences in demo's catalog match the rules their witnesses prove" do
    tables = Map.new(Catalog.schema()["tables"], &{&1["table_name"], &1})
    table = fn resource -> Map.fetch!(tables, AshPostgres.DataLayer.Info.table(resource)) end
    text = fn resource, field -> Enum.find(table.(resource)["fields"], &(&1["logical_name"] == field))["description"] end

    # What can run on demo's own resources runs in `Demo.SupportCatalogBehaviourTest`, `Demo.MarketingCatalogBehaviourTest` and
    # `Demo.ContentCatalogBehaviourTest`; the witnesses below pin the suites that prove the pages, the workers and the mail.
    alias Demo.{CmsScope, DocsScope, MarketingScope, SupportScope}
    core = "samen_core/test/"
    web = "samen_web/test/samen/web/"

    # --- support: the breach worker, mail in, chat, the macro palette and the survey
    assert text.(SupportScope.Ticket, "breached") =~ "with the automation scope it opens an escalation in the same step"
    assert_witness!(web <> "notifications_sources_test.exs", "GREEN sla_breach: the healthy path opens exactly one escalation and never a duplicate on later ticks")
    assert text.(SupportScope.Ticket, "external_id") =~ "or of the chat it came from"
    assert_witness!("demo/test/support_chat_escalation_test.exs", "CONCURRENT double-escalation of the SAME chat yields EXACTLY ONE ticket and ONE email")
    assert text.(SupportScope.Message, "attachments") =~ "so they start quarantined"
    assert_witness!("demo/test/support_inbound_ingest_test.exs", "an inbound attachment lands via Files.upload as :quarantined, key on the message")
    assert text.(SupportScope.Message, "sender_id") =~ "it is the contact made from its address"
    assert_witness!("demo/test/support_inbound_ingest_test.exs", "a fresh inbound creates a ticket + conversation + vaulted contact + message")
    assert text.(SupportScope.Conversation, "status") =~ "A reply by mail is added to the open conversation of its ticket"
    assert_witness!("demo/test/support_inbound_ingest_test.exs", "a reply carrying the ticket plus-address threads onto the SAME ticket (no new ticket)")
    assert text.(SupportScope.Macro, "enabled") =~ "Whether the macro is offered in the reply box"
    assert_witness!(web <> "support_macro_composer_test.exs", "an enabled macro appears in the palette; a disabled one does not")
    assert text.(SupportScope.Macro, "body_template") =~ "{{agent_name}} is replaced by the name of an agent"
    assert_witness!(web <> "support_macro_composer_test.exs", "TENANT plane: expand_macro/2 substitutes the agent's CLEAR full name")
    assert text.(SupportScope.CsatSurveyToken, "sent_at") =~ "empty when nothing was sent"
    assert_witness!(web <> "support_csat_test.exs", "no delivery adapter configured -> honestly BLOCKED, never a fake sent")
    assert text.(SupportScope.CsatSurveyToken, "token_digest") =~ "No two rows hold the same one, by a database index"
    assert_witness!(web <> "csat_token_digest_unique_test.exs", "scw_csat_survey_token: a duplicate digest is refused by the database, a distinct one is not")

    # --- marketing: whom a segment reaches, what stops a send, what the worker writes, and the consent rows
    assert text.(MarketingScope.Segment, "filter_criteria") =~ "the audience is every subscriber in that state"
    assert_witness!(core <> "marketing/campaign_run_test.exs", "sends the template to every subscriber of the segment once, over several jobs, and ends as sent")
    assert text.(MarketingScope.Subscriber, "status") =~ "A campaign is sent to active subscribers only"
    assert_witness!(web <> "marketing_render_test.exs", "send_to_subscribers surfaces per-recipient refusal for a mixed batch (active queued, suppressed refused)")
    assert text.(MarketingScope.Send, "status") =~ "delivered only when the mail provider accepted it, and blocked when no provider is set up"
    assert_witness!(core <> "delivery_provider_test.exs", "RP-D2: adapter {:error, reason} → perform returns {:error, reason}, provably NOT delivered")
    assert_witness!(core <> "delivery_provider_test.exs", "RP-D1: nil adapter in a non-:test env is BLOCKED, never delivered")
    assert table.(MarketingScope.ConsentEvent)["description"] =~ "stay after an erasure"
    assert_witness!("demo/test/marketing_consent_ledger_test.exs", "a withdrawn verdict + subject_hash survive a subject crypto-shred")

    # --- content: the public help pages, and an attachment to an object of the own organization
    assert text.(CmsScope.Post, "visibility") =~ "only when it is public and published"
    assert_witness!(web <> "support/kb_reads_test.exs", "an internal article and a draft public article are both excluded")
    assert text.(DocsScope.Doc, "subject_id") =~ "a write is refused unless the object exists in the same organization and is not archived"
    assert_witness_prefix!(web <> "docs_masking_test.exs", "RED: a CROSS-ORG subject ref is INERT")
  end

  test "every description in demo's catalog is plain schema text: 3+ words, at most 300 chars" do
    texts =
      for table <- Catalog.schema()["tables"],
          text <-
            [table["description"]] ++
              Enum.map(table["fields"], & &1["description"]) ++ Enum.map(table["relationships"], & &1["description"]),
          is_binary(text),
          do: text

    assert length(texts) > 100

    for text <- texts do
      assert length(String.split(text)) >= 3, "too short: #{inspect(text)}"
      assert String.length(text) <= 300, "too long: #{inspect(text)}"
    end
  end

  test "no string anywhere in demo's catalogue carries the vault-token sentinel the chokepoint refuses" do
    leaves = Samen.AI.VtSentinel.leaves(Catalog.schema())

    # anti-tautology: the walk really reaches names, descriptions, labels, synonyms, units and allowed values
    assert length(leaves) > 5_000
    assert Enum.any?(leaves, fn {path, _} -> "allowed_values" in path end)

    offenders = for {path, text} <- leaves, Samen.AI.VtSentinel.in_string?(text), do: {path, text}
    assert offenders == [], "strings the AI chokepoint would refuse: #{inspect(Enum.take(offenders, 5))}"
  end
end
