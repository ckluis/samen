# ADR-014 — Outbound delivery adapter contract, fail-honest send semantics, and abbrev-derived suppression

- **Status:** Accepted (design; WS-A phase A1 implements this contract).
- **Date:** 2026-07-09
- **Task:** Kernel DESIGN for WS-A/G2 — a pluggable outbound-email delivery adapter behaviour in `samen_core`, replacement of the no-op send stub with **fail-honest** semantics (an unconfigured adapter must NEVER fake `:delivered`), and removal of the hardcoded `msp_suppression` table name in favour of an abbrev-derived check. Kernel-only; verticals inherit.
- **Deciders:** opus (kernel layer), grounded in the WS-A non-negotiables ("Delivery: an unconfigured adapter must FAIL (or queue-and-alert), never fake `delivered`"; "framework-first"; "samen_core stays web-dep-free").
- **Builds on:**
  - The existing `Samen.Scopes.Marketing.SendWorker` (`send_worker.ex` — Oban `:webhooks_out` queue, token-only args convention, `send_id` idempotency).
  - The Marketing blueprint `:create_checked` action + suppression check (`marketing/blueprint.ex:446–471`).
  - `Samen.Info.abbrev/1` (`info.ex:10–19` — reads the declared abbrev from the `[:samen]` DSL section) and the abbrev registry (`samen_core/priv/abbrev_registry.json`, ADR-006).
  - The vault reveal path (recipient email is revealed under a grant at delivery time, never in job args or the message struct).
- **Supersedes / touches:** replaces the `StubAdapter` unconditional-success behaviour and the literal `msp_suppression` SQL. `samen_web` untouched by this ADR (delivery is kernel; the operator-notification-on-block is wired by ADR-015's engine). Only sanctioned append to the registry is per-mount abbrev rows.

---

## 1 · Context — the send that lies

`SendWorker.perform/1` delegates to a configured adapter, defaulting to `StubAdapter.deliver/2`, which returns `:ok` and the send is marked `:delivered` **unconditionally** (`send_worker.ex:59–62`; harden H-1). A tenant runs a campaign, every send flips to `:delivered`, zero email leaves the system, and any test asserting "send → delivered" is green against a no-op (harden §2, "tautological success"). Separately, the suppression check embeds a literal `SELECT 1 FROM msp_suppression …` (`blueprint.ex:450–458`; harden H-4) — the `msp` abbrev is baked in, so a vertical mounting Marketing under any other abbrev (which ADR-006 FORCES) queries a non-existent table: a crash or a silent suppression bypass (a compliance leak).

Both are honest seams whose **default** is dishonest. This ADR makes the default fail-closed.

## 2 · Decision — the delivery adapter behaviour

**`Samen.Delivery.Adapter`** (new):

```
@callback configured?(config :: map()) :: boolean()
@callback deliver(message :: Samen.Delivery.Message.t(), config :: map()) ::
            {:ok, receipt :: map()} | {:error, reason :: term()}
```

**`Samen.Delivery.Message`** — token-only envelope: `send_id`, `org_id`, `to_subscriber_id`, `template_id`. The recipient email is looked up at `deliver/2` time via the vault reveal path under a grant — NEVER stored in the struct or Oban args (preserves the `send_worker` token-only-args invariant).

**Shipped adapters:**
- `Samen.Delivery.LocalSink` — dev/test. Persists/logs the rendered message and returns `{:ok, %{sink: true}}`. This is an HONEST "captured, not delivered" — it is only selected in dev/test.
- `Samen.Delivery.Smtp` / `Samen.Delivery.Api` — **skeleton**. `deliver/2` performs the real dispatch; `configured?/1` returns false when creds are absent, and `deliver/2` returns `{:error, :not_configured}` rather than faking success. Live-provider integration is an operator TODO.

## 3 · Decision — fail-honest send semantics

`SendWorker.perform/1` becomes:

1. Resolve the configured adapter. If **none configured AND `Mix.env() != :test`** → the send is set to `:blocked` (NOT `:delivered`), an audit event `marketing.send.blocked` is emitted, an operator notification fires (via ADR-015's engine), and the job returns `{:error, :adapter_unconfigured}` so Oban retries/alerts. **It never returns `:delivered`.**
2. `adapter.deliver/2 → {:ok, receipt}` → send `:delivered` with the receipt persisted.
3. `adapter.deliver/2 → {:error, reason}` → send `:failed` (retriable within `max_attempts`), provably NOT `:delivered`.

**Invariant D1:** `status == :delivered` ⟺ a configured adapter returned `{:ok, _}`. There is no code path from an unconfigured/failed adapter to `:delivered`.

## 4 · Decision — abbrev-derived suppression

Remove the literal SQL. Preferred form: an **Ash read on the Suppression resource** (`Ash.exists?`/`Ash.Query.filter(org_id == ^org and subscriber_id == ^sub and active == true)`), which inherits `OrgScope` and needs no table string at all. Where the resource isn't reachable at that expansion point, derive the names from the declared abbrev:

```
abbrev  = Samen.Info.abbrev(<SuppressionResource>)   # "msp", "xyz", …
table   = "#{abbrev}_suppression"
org_col = "#{abbrev}_org_id" ; sub_col = "#{abbrev}_subscriber_id" ; act_col = "#{abbrev}_active"
```

**Invariant D2:** the suppression check queries the table owned by the mounting blueprint's declared abbrev — no `msp` literal survives. Mounting under a different abbrev either finds the correct table or, if the resource is absent, fails closed (refuses the send), never silently allows it.

## 5 · Red paths & anti-tautology

- **RP-D1 (the fail-honest proof):** no adapter configured, non-`:test` env → send is `:blocked`, `marketing.send.blocked` audit present, operator notified, job errored. Asserts `status != :delivered`. Deletes the old vacuous "send→delivered" test.
- **RP-D2:** adapter returns `{:error, _}` → `status == :failed`, never `:delivered`.
- **RP-D3 (suppression under non-`msp`):** mount Marketing under abbrev `xyz`, insert an active `xyz_suppression` row, attempt a send → refused. Proves no crash and no silent bypass.
- **Anti-tautology:** flip the adapter to succeed and assert `:delivered` DOES occur — so RP-D1/RP-D2 are non-vacuous.

## 6 · Consequences
- **+** "Delivered" can no longer lie; the delivery seam is honest by default; suppression is mount-portable.
- **+** `samen_core` stays web-dep-free (the operator-notification-on-block goes through the notification engine's kernel record path; the inbox render is `samen_web`).
- **−** Verticals relying on the silent stub "delivering" in a non-test env will now see `:blocked` — intended; they must configure `LocalSink` (dev) or a real adapter. Documented as an expected behaviour change.
- **−** The `api_contract`/marketing test snapshots shift (expected delta), regenerated in the A1 commit.
- **Operator TODO:** real SMTP/ESP creds + provider integration for `Smtp`/`Api`.

## 7 · Amendment (2026-12-24): a campaign is sent in the background

**The start.** `Campaign.:start_sending` locks the row, checks its state, the template and the segment, and writes the state `:sending`, a
raised `run`, the audit event and one Oban job in one transaction. `:pause`, `:continue` and `:cancel` are the other three moves
(`Samen.Marketing.CampaignChange`); each needs the admin role, like every write of a campaign. No other action takes `status` or `sent_at`.

**The job names, it does not carry.** Its arguments are the host's Marketing domain by name, the organisation, the campaign, the run, the step and
who started it. `Samen.Marketing.Mount.fetch/1` turns the name back into modules, and only for a module that says `use Samen.Scopes.Marketing`. The
job acts for the organisation: every query is bounded by `org_id`. It does not borrow the rights of the person who pressed the button, so a
person who leaves the organisation does not stop a campaign that an admin started. A job whose `run` is not the campaign's stops.

**One email per campaign and person.** The segment becomes `Send` rows, a batch at a time; the rows and the place reached are written together, and a
unique index on campaign and subscriber refuses a second row. Then, for each row, one transaction holds the campaign, checks that it is still being
sent, takes the row from `:queued` to `:sending`, and reads the subscriber, both suppression lists (the mount's own and the delivery layer's) and the
consent ledger. The provider is called after the commit. A taken row is never taken again.

| What happens | What follows |
|---|---|
| The server dies before the commit | the row is still queued and is sent once |
| The server dies after the commit | the row ends as failed with `:interrupted`; whether the email arrived is not known, and it is not sent again |
| Two workers | one of them takes the row (`FOR UPDATE SKIP LOCKED`) |
| A list or the ledger cannot be read | the row stays queued, the step is tried again |
| A pause or a cancel | it waits for the open transaction and comes before the next email |
| The provider asks to wait, or none is configured | nothing left: the row goes back to the queue |
| Any other answer, a time-out or an exception | the row ends as failed and is not repeated: it may have been an accepted email |

At most once is chosen over at least once: a second copy of a mailing cannot be taken back, and a missing one is counted and shown.

**The end.** `:sent` needs at least one email the provider took. Everything else ends as `:failed` with a reason
(`Samen.Marketing.Campaigns.failure_reasons/0`): no provider, no template, no segment, nobody in it, nobody reached, ten failures in a row, or a step
that failed on its last attempt. What is queued then stays queued, and `:continue` goes on with it.

**What the page says.** `Samen.Marketing.Campaigns.progress/2` counts the rows; nothing keeps a counter of its own. A run is stuck when no job is left
for it, or when nothing has moved for ten minutes although a job should be at work.

**Limits.** The rate is per campaign and holds within one job; two campaigns at the same time have it each. `scheduled_at` stays a plan.

**One way for every marketing email.** `Samen.Marketing.Email` makes and hands over the email of a campaign and a single one
(`Samen.Web.Marketing.Reads.enqueue_send/3`, `SendWorker`); `Samen.Delivery.Claim` is the claim before the call, for any table with the states of
`Send`. A single email differs from §3 in this: an error of the adapter ends it as `:failed` and is not retried, for the reason above. Without a
configured provider it is `:blocked` and is tried again.

**Unsubscribing.** Each email has its own link, in the text, in the HTML and in `List-Unsubscribe` with `List-Unsubscribe-Post` (RFC 8058). The token
holds the ids of the organisation, the subscriber and the email and an HMAC over them and the domain, with a key derived from the key store's system
key under a label of its own; it never expires, because an old email must still be able to stop the next one. `GET` asks, `POST` acts, without a session: the holder of a link can only stop emails. The status, the withdrawal in the
ledger and the suppression entry are one transaction, and what cannot be written is a `503`. The path is config per Marketing domain, because the
kernel knows no routes.

**The address, not only the record.** An unsubscribe names one record, and another record of the organization can hold the same address. So the address is stopped too
(`Samen.Delivery.StoppedAddress`, table `dlv_stopped_address`), and the last step before the provider refuses it for every record, of a campaign, a sequence or a workflow. A row holds an HMAC over the
organization and the normalized address under a key derived from the key store's system key, never the address, and the id of the person it came from. A complaint and a bounce the provider calls permanent
stop the address as well; another bounce stops the record. The addresses are read before the transaction that unsubscribes. When they cannot be read, the person is unsubscribed all the same, the row says
that the address is missing, the operator's page counts it, and a job tries again; the audit entry says `address=unfinished`. A list that cannot be read stops the email, as with the others. A new
permission (`opted_in/3`) or an operator who lifts the person's suppression takes the address off; an import or an edit does not. Erasing the person deletes their rows (ADR-046 §4.1).

**The sender.** `from_address` of a template is used when it is the provider's own or is listed for the organisation
(`Samen.Delivery.Senders`). The list is the operator's: only they know what the provider has verified. Any other address refuses the email instead of
falling back to another sender.

**Before the first email.** Each step asks for a provider that carries headers (capability `:headers`), a template that is there and switched on, a
working link and a verified sender, and ends the campaign with the reason when one is missing.

Tests: `samen_core/test/marketing/`, `samen_core/test/delivery/senders_test.exs`, `samen_web/test/samen/web/campaign_send_page_test.exs`,
`samen_web/test/samen/web/unsubscribe_page_test.exs`.

## 8 · Amendment (2026-12-24): an email of a sequence is taken before it is sent

The sequences of the Outreach scope (`Samen.Sequences`) send with the claim and the email of §7. This replaces, for them, "tried again until the
provider accepts it": an error may hide an accepted email, and a contact who gets the same email twice cannot be asked to forget one.

**The claim.** The due scan holds the enrollment and writes one `StepSend` row and its job in one transaction. The worker holds the enrollment
again, then the row, and in that transaction reads whether the enrollment is open and still at this step, whether the contact replied, and whether
they may be mailed. It commits, calls the provider, and stores the answer together with the enrollment's next step.

| What happens | The email | The enrollment |
|---|---|---|
| The provider accepts it | `:delivered` | goes to the next step |
| The server dies before the commit | is still queued, and is sent once | is due again |
| The server dies after the commit | ends as `:failed`, `:interrupted`, after ten minutes | waits for a person |
| Any other error, a time-out or an exception | `:failed`, `:provider_error` | waits for a person |
| The provider asks to wait; a list, the reply check or the address cannot be read | is queued again | is due again after the wait |
| No provider, one without headers, no page to unsubscribe, no `contact:` | `:blocked` with the reason, tried again every five minutes | `:blocked` |
| The contact is on the list, is gone or has no address | `:suppressed` with the reason | ends |
| The contact replied, or a person paused or stopped the enrollment | `:skipped` | stays as it is |
| An admin archived the sequence | is not written, or `:skipped` | is paused with the reason `:manual` until a person resumes it |

**A person decides.** `:go_on` leaves the email and goes to the next step; `:send_again` writes a new row, so that each row is still one email. Both need
the member role, like every write of an enrollment. When the last ten emails of an organisation failed at the provider, the next ones wait a quarter
of an hour, so that an outage does not leave a decision for everybody.

**The state between.** It is `:handed_to_provider`, not `:sending`. A release without the claim treats a row in a state it can load as finished and writes
another one. This name is one it cannot load, so after a rollback it sends nothing for that row.

**The contact.** The scope takes `contact:`, the CRM's `Person`, and reads the vaulted address at the moment of sending. A contact has no consent
ledger; they may be mailed until they are on the delivery layer's suppression list, which is read whether or not the app names a check for the chokepoint.
Unsubscribing writes that list and ends the contact's open enrollments in one transaction. It counts for this contact: the same address on another record
is another entry, and the page says so.

An email of a workflow (ADR-061 §9) is sent by the same claim: its row names the run and the number of the move instead of an enrollment, and the run takes the place of the
enrollment in the table above. A stopped enrollment is final; `:resume` takes a paused one only.

Tests: `samen_core/test/crm/sequence_claim_test.exs`, `samen_core/test/crm/sequence_send_test.exs`, `samen_core/test/crm/sequence_migration_test.exs`,
`samen_web/test/samen/web/crm_sequences_test.exs`.
