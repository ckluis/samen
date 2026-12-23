# ADR-056 — A generic record surface for any governed resource, and the operator's audited reveal of a tenant's records

- **Status:** **ACCEPTED (2026-12-21).** D1-D4 are built: a reveal is asked for on the operator's record screen, decided by the
  tenant, shown inside a session, and listed on the tenant's Security page with the operator and the record.
- **Date:** 2026-12-21
- **Governs:** `Samen.Web.Records` (`samen_web/lib/samen/web/records.ex`), `Samen.Web.Records.IndexLive`,
  `Samen.Web.Records.RecordsController`, the `samen_records_routes/3` macro in `Samen.Web.Router`, the `:records` mount kind and
  the `:records_resource` / `:records_path` mount labels, the generated app's `router_ex.eex` and the authored `Vertical.Record`
  (`keyset_sort: :inserted_at`); `Samen.Web.Settings.RevealDecision` and `Samen.Web.Settings.RevealApprovalsController` (D4's
  decision); `Samen.Web.Operator.RecordsLive`, the `records:` option of `samen_operator_routes/2` and the `:records_domain` mount label
  (D4's screen); `Samen.Web.Operator.RecordReveal` and `Samen.Web.Operator.RecordsController` (D4's request and the POST forms);
  `Samen.Web.Settings.RevealTrail` and the reveal ledger of `Samen.Web.Settings.SecurityLive` (D4's account to the tenant); journey steps r1-r5 of `samen_core/priv/gen_app_journey.exs`.
- **Builds on:** ADR-009 (mounting framework screens), ADR-010 §7.2 (the operator acts in an account), ADR-013 §5.2 (the session
  org write), ADR-040 §4 (the approvals engine; the reveal grant is its first client, §4.7), ADR-002 (the audit chain), ADR-035 §4.3 (the identity spine).

---

## 1. Context

A governed, organisation-scoped resource that a host mounts has a record screen: one table, one create form, archive and restore, on
the same kit, the same reads and the same actor rules as the other framework screens. A generated `--web` app mounts it for its
authored `Vertical.Record`. The operator's audited, masked view of a tenant's records and the reveal of it (D4) are recorded here and
built in phases.

## 2. Decisions

**D1. A record screen for a governed, organisation-scoped resource.** `Samen.Web.Records.IndexLive` is built on `Samen.Web.ListLive`,
`Samen.Web.Reads.page!/3` and the `Samen.UI` kit. Columns are every public attribute and every PII attribute of the resource
(minus `id`, `org_id`, the timestamps and `archived_at`), newest first, 25 a page (keyset, bounded). A create form has the same
fields the resource's `:create` action accepts. Archive and restore appear when the resource is archivable. Edit is a later round.
A newest-first page is index-served when the resource declares `keyset_sort: :inserted_at` (the generated `Vertical.Record` does).

**D2. No client JavaScript is required.** The create form is a real `method="post"` form with a CSRF token. `RecordsController.create`
runs the SAME governed `:create` action as the LiveView event (`Samen.Web.Records.create/4`). The organisation comes from the
server-side gate (`Samen.Web.CurrentOrg`) and the actor from `Samen.Web.TenantActor`; a posted `org_id`, `id` or any other key that
is not a form field is dropped. A person below `:member` is refused at the page (no form, 403 on the POST), on top of the
resource's own policy (a resource whose policy only checks the organisation, like `Vertical.Record`, is held to the page rule,
the same rule `TenantActor.member?/1` gives every such surface).

**D3. Mount.** One router macro, `samen_records_routes(:records, <Domain>, resource: <Resource>, repo: <Repo>, labels: …)`, mounted on the tenant plane only (naming another plane fails when the router compiles): the
LiveView at `/records` and the POST fallback at the same path. The resource travels on the mount and is accepted only when it is
a resource of the mount's domain. The generated `router_ex.eex` carries the one line; the home list reaches it through
`Samen.UI.Routes`.

**D4.** An operator acting on a tenant's records sees MASKED values through an audited impersonation session opened with a
reason. A reveal needs a request with a reason and the approval of an owner or admin of that organisation (a different
person), for the kernel's default window. Opening the session, request, approve and deny have plain POST fallbacks. The tenant's Security
page identifies the record by its id, with a link to the tenant's own record screen.

*Built: the decision.* `Samen.Web.Settings.RevealDecision.decide/5` is the one place the framework web layer decides a reveal
request. The `approve` / `deny` events of `/settings/reveal-approvals` and the plain POSTs
(`/settings/reveal-approvals/:request_id/approve` and `.../deny`, CSRF from the host's `:browser` pipeline) call it. It resolves
again, at the moment of the decision: the tenant plane, an active owner or admin membership, the request in the
organisation's own pending queue, and a different person.

*"A different person" is defined by the sign-in.* A party is the session's principal: the credential on the identity spine, or
the host's own user id where the host brings its sign-in. It is never the `Identity.User` id of one organisation, which is
another id in each organisation for the same person. `granted_by` and `denied_by` record the principal, so the engine's
check and the database constraints (`rvg_distinct_party`, the approvals table's `_distinct_party`) compare persons. A request filed
under another id of the same person (a second sign-in the session carries, a user row of the same credential) is that
person's own.

*Built: the operator's record screen.* `Samen.Web.Operator.RecordsLive` at `/operator/records/:org_id`, a per-tenant drill-in
like the console's others, mounted by `samen_operator_routes(..., records: [domain: …, resource: …])`; `samen_records_routes/3` stays
on the tenant plane. The five conditions of the mount apply unchanged.

- *One read.* `RecordsLive.gated_page/3` asks `Samen.Web.Operator.Impersonation.gate/3` (the operator's account scope, then an
  active session for that organisation) and reads `Samen.Web.Records.page/3` as the actor the gate returned. The first render,
  every patch, every list event and every recheck are that read. The session is opened with a reason from the page's own form
  (`Impersonation.open_for_records/5`: a role that may write through the console, the limits, then `open_checked/5`, which also
  holds the account scope).
- *What is clear.* A protected field is `••••` unless a live grant approved by a different person covers the record. A grant covers
  all protected fields of one record, for one operator, for the kernel's window from the approval. A banner names the record by its
  id, the approver and the end of the window.
- *What ends.* An open page asks again one second after the session's or a window's end, and every ten seconds while a value is
  clear. A read that is refused or fails leaves no row on the page.
- *Read-only.* The screen has no create, archive or restore; those events are refused.

*Built: the request.* `Samen.Web.Operator.RecordReveal.request/4` is the one place the framework web layer files a reveal request.
It resolves, at the moment of the request and in this order: a role that may write through the console, a reason, the limits
(20 an hour per operator, 50 per organisation), the operator's active session for the organisation inside their account scope, a
record of that organisation, a reveal action on the resource, and no pending request of this operator for this record. The request
row and its `requested` event are written in one transaction on the organisation's own audit chain, and it grants nothing.

- *What the browser says.* The record's id and the reason, nothing else. The requester is the session's operator, the organisation
  is the session's, the resource and action are the mount's. A record of another organisation, an unknown id and a malformed one
  get the same answer.
- *Without JavaScript.* `POST <operator>/impersonation/:org_id` opens the session and `POST <operator>/records/:org_id/reveal` files the
  request (`Samen.Web.Operator.RecordsController`). They are declared with the screen (`records:`), sit in the host's operator pipeline
  (CSRF, the operator gate) and resolve the operator role themselves in every environment. Each calls the page event's own function
  and answers with a redirect to the screen and a flash, never a value.
- *On the page.* A masked row carries the form, its reason filled in from the session's; a row with a pending request says
  "Requested"; a row shown in clear carries neither.

*Built: the tenant's account.* `/settings/security` lists every impersonation session and, from the organisation's own audit chain,
every reveal request, grant, denial, revoke and end of a window, the latest 50 events. It stays read-only.

- *Who.* Each row names the operator who asked (looked up from the request or the grant, for the organisation's own requests only)
  and, apart from that, who made the event: the approver of a grant, the person who denied, the system at the end of a window.
- *Which record.* The id, never a field value. Where the page's router mounts a record screen that serves it, the id links to
  `/records?focus=<id>`; without a screen, on the operator plane, or for an id that is no record of the organisation it is
  text. `Samen.Web.Records.one/3` shows the focused record above the table, archived or not, through the screen's own
  organisation filter; any other id gets one answer.
- *What.* A grant reads "all protected fields of this record, for N minutes, until ...", and the approval queue says the same before
  the decision and carries the same link. The page lists the window, not each time the operator looked.

## 3. Guarantees and where they are proven

| Guarantee | Proof |
|---|---|
| A member lists and creates only in their own organisation; a posted org id or another organisation's record id is ignored or refused | `samen_web/test/samen/web/records_surface_test.exs` |
| The mount serves only a resource that meets the five conditions; the screen's own organisation filter holds with a policy that lets reads through | same file (`Records.Item`, `.Loose`, `.Open` fixtures; the refused mounts) |
| The secret is a vault token at rest and clear for the tenant; no `vt_*` token in the DOM | same file, with the journey's SQL check on a generated app |
| A person below `:member` cannot create, archive or restore (page, event and POST) | same file |
| A read on the operator plane resolves the vault field masked | same file (`Records.page/3` with an operator-plane scope; the page is mounted on the tenant plane only) |
| The POST is CSRF-protected | same file |
| A reveal request is decided only by an owner or admin of its own organisation who is a different person than the requester; the page event and the POST run one decision; the POST is CSRF-protected and refused on the operator plane | `samen_web/test/samen/web/reveal_decision_test.exs` |
| No other module of `samen_web` calls the engine's reveal decision; the agent page decides agent write proposals only | `samen_web/test/samen/web/reveal_approve_call_site_scan_test.exs`, `samen_web/test/samen/web/ai/agent_decide_kind_test.exs` |
| The operator's screen lists an organisation's records only inside that operator's active session for it, on the tenant's Security page; no event changes a row; the filter matches no protected value | `samen_web/test/samen/web/operator_records_live_test.exs`, `operator_records_actor_source_scan_test.exs` |
| There a protected field is the mask in the first render, the open page and the cursors, and clear only for a record under a live grant | `samen_web/test/samen/web/operator_records_masking_test.exs` |
| An open page drops what a revoked grant, a closed or ended session or a suspension no longer admits | `samen_web/test/samen/web/operator_records_expiry_test.exs` |
| Only an operator with a write role opens a session from the screen, with a reason, inside their account scope, by event or by CSRF-protected POST; it is on the organisation's audit chain | `samen_web/test/samen/web/operator_impersonation_post_test.exs` |
| A reveal request names one record of the session's organisation, its requester and organisation come from the session, it is on that organisation's chain, it grants nothing, and one operator has at most one pending per record | `samen_web/test/samen/web/operator_record_reveal_test.exs` |
| No other module of `samen_web` files a reveal request | `samen_web/test/samen/web/reveal_approve_call_site_scan_test.exs` |
| The Security page names the operator and the record of every reveal event of its own organisation, links the record only on the tenant's own screen, shows no field value or token, and has no control | `samen_web/test/samen/web/security_page_records_test.exs`, `settings_surface_test.exs` (RP-ST-4) |
| The linked record is one of the acting organisation, clear for the tenant and masked on the operator plane; any other id gets one answer | `security_page_records_test.exs` |
| On a generated app, over HTTP: the operator opens a session, sees the record masked, asks, the owner approves, the operator sees the value; the owner's Security page names the record and leads to it | journey steps r3, r4 and r5 |
| Tenant clear, operator masked, mask assertion refutable | `records_surface_test.exs`, `Samen.MaskingCase` |

## 4. Consequences

A vertical adopts the screen with one line. A console shows the same resource to the operator with one option (`records:`),
and with it the two POST forms. The Security page and the approval queue find the record screens in the router: nothing to configure.
The in-repo hosts (driftwood, pawchart) keep their own screens in this phase.
