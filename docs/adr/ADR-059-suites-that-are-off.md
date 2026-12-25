# ADR-059 — A suite of the framework that an app does not use

- **Status:** **ACCEPTED (2026-12-25); BUILT IN PART** (section 8 says what is not).
- **Date:** 2026-12-25
- **Governs:** `Samen.Suites` and the modules under it, `Samen.Policy.SuiteOff`, `Samen.Transformers.SuiteRules`, `mix samen.suites`.
- **Builds on:** ADR-058 (the suites are domains of the framework), ADR-046 (what is kept, exported and erased).

---

## 1. Context

An app takes the framework's suites by listing their domains. It then has their tables, pages, schedules and API, used or not. Taking a domain out of the list is not a way to
stop using it: the list is also what export, erasure and the schema go by.

## 2. Two questions, two answers

**D1. `:host_domains` says what the app HAS, `off:` what nobody USES.**

```elixir
config :samen_core, Samen.Suites, off: [:billing, :chat]
```

No line means everything listed is on. So an upgrade changes nothing, and a suite the app adds is on without a second line.

**D2. It is read at the start, not at compile time.** Compiled in, 17 switches would need a build each to test, and staging could not run the production build. A change takes a restart, because
the schedules are built once.

**D3. The ids are fixed.** `billing support work calendar docs tags locations analytics views crm sales_ops marketing outreach mailbox automation chat cms` can be off. `identity`,
`primitives` and `approvals` cannot. Apps will store ids, so one never changes. They stand in one table in `Samen.Suites`.

## 3. What the start refuses

**D4.** The app does not start, and the message names the line to change, when

- the value is no list of ids, or holds an unknown one (the nearest is named) or one that is always on;
- a suite that is on needs one that is off: `sales_ops` and `outreach` need `crm`. The other one is never switched off silently;
- a suite that is off is still mounted in a module of the app's own. Such a module can hold the rows of the organisations and of the operator, and a switch could not tell them apart.

A wrong value never reads as "on": every question to `Samen.Suites` raises.

What a suite needs is written in `Samen.Suites` and in the suite itself (`linked:`, ADR-058). A test compares the two, with the links of the blueprint and with the references of the
resources.

**D5. A resource of the app that leads into a suite that is off does not stop the start.** The key in the row stays valid and loading it is refused. The start logs a warning with the names.

## 4. The policy

**D6. Every resource of the framework has one policy ahead of its own**, which forbids while the suite is off. It never authorizes, no `bypass` skips it, and while the suite is on it applies to
nothing. Only the policy for the scopes of an API key stands before it. So a door that forgot to ask is closed.

**D7. The operator organisation goes on with Billing and Support**, which hold its own book and desk. The actor's ORGANISATION decides, not the plane: the console reads its own rows as an
organisation. An operator who looks into a tenant is refused as the tenant is. An app that sets no `:operator_org_id` is told at the start that its operator is refused too.

**D8. The cost is under two percent of a read.** Measured in reductions on a list of plans: 0.4 percent for fifty rows and 0.9 for one, 0.6 and 1.2 while another suite is off.

**D8a. For its neighbours a suite that is off is not there.** A page that shows something of another suite asks `Samen.Suite.Names.sibling/3`. It answers `nil`, and the page has no such
section, as in an app that never had the suite. This holds for the operator organisation too: the pages of Billing and Support stay, the summary of them on a CRM page goes.

## 5. Calls the policy does not see

**D9. A call with `authorize?: false` is on a list** (`samen_core/priv/suites/unauthorized_calls.tsv`), one line for each function, with what it does while the suite is off: `closed` (only reached through
an action the policy refuses), `asks`, `open` with the reason, or `wire` (nothing stops it yet). A test compares the list with the source both ways, so a new call is not left out.

What is open on purpose: leaving a mailing list, bounces and complaints, what the payment provider reports, what an organisation pays the app's company, retention, and commands of the operator.

## 6. Jobs

**D10. Nothing is deleted from the queue, and nothing fails.** Schedules of a suite that is off are not installed. A scan and the jobs it enqueued find no row, so a waiting job ends as one whose row is no
longer due: no second try, no `on_error`, the row as it was. When the suite is on again the scan finds the row, and `Samen.Jobs.OverdueHold` holds what is more than a day late for a person.

Jobs are not kept waiting instead. Oban would wake them again and again, and on the day of the switch all would go out at once.

**D11. A worker of the framework that is no scan leaves its work where a person finds it.**

| Work | While off | Afterwards |
|---|---|---|
| A campaign that is being sent | its job ends, the recipients not reached stay queued | a person presses Continue; nobody gets the email twice |
| A single email of Marketing or Outreach | its row ends as refused with the reason `suite_off`: nothing would look for it later | it is sent again by hand |
| A step of a workflow | the run is held | a person releases it |
| The deadline of a ticket | only the operator organisation's tickets are marked late; built | the others are found by the next run |

## 7. What stays

**D12. Tables, rows and schema steps stay, and so do export, erasure, retention and the data map.** They go through `Samen.HostDomains.registry/0`. What an app shows, offers or schedules goes through
`Samen.Suites.on_domains/0`. Every file that calls the first one is on a list with its reason, and a test compares it. An export names the suite of a record that the app shows nowhere (`suite_off`).

## 8. Not built yet

- The first three rows of D11: these workers do not ask yet, and neither do the other calls marked `wire`. Tested is what the first row rests on: a campaign whose job was cancelled between two steps goes on where it stood.
- The doors: pages and their addresses (404), menus, search, links, the paths of the API, OpenAPI, tools, agents, event types.
- The verifier for the doors, the probe that switches each suite off in one build, the line in a new app, the steps of the upgrade guide.

Not part of this decision: a switch for one organisation or one plan, a switch without a restart, removing the tables.
