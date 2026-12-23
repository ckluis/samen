# ADR-056 — A generic record surface for any governed resource, and the operator's audited reveal of a tenant's records

- **Status:** **ACCEPTED (2026-12-21).** D1-D3 are built. Of D4, the decision on a reveal request is built; the operator's
  record screen and the request from it are recorded and not built.
- **Date:** 2026-12-21
- **Governs:** `Samen.Web.Records` (`samen_web/lib/samen/web/records.ex`), `Samen.Web.Records.IndexLive`,
  `Samen.Web.Records.RecordsController`, the `samen_records_routes/3` macro in `Samen.Web.Router`, the `:records` mount kind and
  the `:records_resource` / `:records_path` mount labels, the generated app's `router_ex.eex` and the authored `Vertical.Record`
  (`keyset_sort: :inserted_at`); `Samen.Web.Settings.RevealDecision` and `Samen.Web.Settings.RevealApprovalsController` (D4's
  decision); journey steps r1-r5 of `samen_core/priv/gen_app_journey.exs`.
- **Builds on:** ADR-009 (mounting framework screens), ADR-010 §7.2 (the operator acts in an account), ADR-013 §5.2 (the session
  org write), ADR-040 §4 (the approvals engine; the reveal grant is its first client, §4.7), ADR-002 (the audit chain), ADR-035 §4.3 (the identity spine).

---

## 1. Context

A governed, organisation-scoped resource that a host mounts has a record screen: one table, one create form, archive and restore, on
the same kit, the same reads and the same actor rules as the other framework screens. A generated `--web` app mounts it for its
authored `Vertical.Record`. The operator's audited, masked view of a tenant's records and the reveal of it (D4) are recorded here and
built in the following phases.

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
person), for the kernel's default window. Request, approve and deny have plain POST fallbacks. The tenant's Security
page identifies the subject by its id.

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

*Not built: the operator's record screen and the request filed from it.*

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
| Tenant clear, operator masked, mask assertion refutable | same file, `Samen.MaskingCase` |

## 4. Consequences

A vertical adopts the screen with one line. The operator screen and the request from it (D4) follow in later phases.
The in-repo hosts (driftwood, pawchart) keep their own screens in this phase.
