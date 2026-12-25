defmodule Driftwood.Automation do
  @moduledoc """
  Driftwood's Automation domain — mounted from the samen_core Automation scope
  blueprint (ADR-039 §3.1; T39/T118), exactly as `Driftwood.Calendar` mounts the
  Calendar scope. The FIRST vertical adoption of `Samen.Scopes.Automation` (no
  host currently dogfoods the E1 engine — T39's engine substrate is confirmed but
  was never wired into a real host router until T118's builder LiveView needed a
  real browser-real proof).

  One `use Samen.Scopes.Automation` expands into five host-owned resources:

    * `Driftwood.Automation.Workflow` — the E1 rule definition (trigger →
      conditions → steps), incl. the §8.4 kill columns. The resource
      `Samen.Web.Automation.EditorLive` edits and `BuilderLive` (T118) lists.
    * `Driftwood.Automation.Reminder` — the E4 first-class reminder (T41).
    * `Driftwood.Automation.Escalation` — the E5 generic escalation primitive (T41).
    * `Driftwood.Automation.Run` — the E8 run log (T42), read-only from either
      plane; the run pages of the builder's mount (`/automation/runs`, `/automation/decisions`)
      and T42's operator health view show it.
    * `Driftwood.Automation.Transition` — the history of the runs, one row for each move.

  Mounted here via `use Samen.Scopes.Automation` (the full-scope framework-first
  macro call) rather than a partial direct `Blueprint.define_workflow/5` call —
  Driftwood is a real dogfood vertical, not a test fixture economizing on rows
  (the `Samen.WebTest.Automation` test host's partial mount is a DIFFERENT,
  deliberately-scoped precedent — see its own moduledoc).

  ## Engine wiring (host side)

  `config/config.exs` names all five resources: `Samen.Automation` (`workflow_module`, `run_module`, `transition_module`), `Samen.Automation.Remind`
  (`reminder_module`) and `Samen.Automation.Escalate` (`escalation_module`), each with `repo: Driftwood.Repo`. With them every
  run writes its run log, and the reminder and escalation actions write their rows.

  `Samen.Jobs.install_defaults/1` (`Driftwood.Application`) installs the queues and the scans of these resources, so
  schedules, reminders and escalations fall due with no list here.

  ## The example

  `Driftwood.Seeds.demo_all/1` gives each organisation the workflow "Credit check for a customer": an admin starts it on the page of a
  company, an admin decides whether the customer may pay by invoice, and the run waits until the company is changed. Its changes reach the run because
  `event_resources` lists `Driftwood.Crm.Company`. A decision is taken by a person who is signed in, so on the development mount, which
  names nobody, the page of the run refuses it: set `config :driftwood, auth_required?: true`, sign up at `/signup` and call `demo_all/1` with
  the id of the new organisation. `test/automation_example_test.exs` runs it to its end.

  ## Abbrev allocation (fresh abbrevs — the ADR-039 defaults were already claimed)

  `Samen.Scopes.Automation`'s built-in defaults (`awf`/`arm`/`aes`/`sar`) are
  already owned by `samen_core`'s OWN `SamenCore.Support.AutomationFixture.*` test
  fixture (T39) — a global-net collision, not a host-namespace one, but still
  refused by the allocator. Driftwood took fresh, explicitly-reserved abbrevs
  (`mix samen.abbrev.reserve --host driftwood --owner Driftwood.Automation.Workflow
  --abbrev dwf`, and so on for reminder/escalation/run/transition) — the SAME "d"-prefixed
  fresh-abbrev convention `Driftwood.SalesOps`/`Driftwood.Work` already use.
  """
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Scopes.Automation,
    otp_app: :driftwood,
    repo: Driftwood.Repo,
    namespace: Driftwood.Automation,
    abbrevs: %{workflow: "dwf", reminder: "drm", escalation: "des", run: "dru", transition: "dtr"}
end
