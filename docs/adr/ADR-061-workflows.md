# ADR-061 — Workflows: one stored shape, made of steps

- **Status:** **ACCEPTED (2026-12-23); BUILT in part.** Built: the step form, its rules, the pure conversion, the dry run over stored
  workflows and the two columns. Not built: the engine that runs steps, waiting, decisions by a person, and the editor for steps.
  Until then a workflow is a list of actions, as ADR-039 describes.
- **Date:** 2026-12-23
- **Governs:** `Samen.Automation.Steps`, `Samen.Automation.Steps.Validate`, `Samen.Automation.Convert` (`mix samen.automation.convert`),
  `Samen.Automation.Migration`, and the columns `steps` and `steps_from_digest` of the Automation scope's Workflow.
- **Builds on:** ADR-039 (the automation engine; its triggers, conditions, actions, owner rule and run log stay), ADR-040 §4 (the
  approvals engine), ADR-054 (one application instance per database).

---

## 1. Context

A workflow is a trigger, a list of conditions and a list of actions. It cannot wait, ask a person, or take another path when something
fails. Outreach sequences and escalations each have an engine of their own for waiting. The product needs one kind of workflow that a
member of the organisation can build in one editor, and one engine that runs it.

## 2. The stored form

**D1. A workflow is an ordered list of steps.** A step is `{key, kind, title, config, outcomes: [{key, label, to}]}`. A run starts at
the first step. `to` names a step, `end` (succeeded) or `end_failed` (failed).

| Kind | Does | Outcomes |
|---|---|---|
| `actions` | Runs actions of ADR-039 §5, in order | `ok`, `failed` |
| `condition` | Judges conditions of ADR-039 §4.4 on the record as it is then | `true`, `false` |
| `wait` | Waits for a time (`for`), a date on the record (`until`) or an event on the record (`event`) | `done`, and `timeout` for an event |
| `person` | Asks one member of the organisation, named by role or by id | 1 to 6 choices, and at most one `timeout` |

**D2. The entry conditions stay on the workflow.** They decide whether a run starts. A `condition` step decides which way it goes on.

**D3. Undo stays inside one step.** When an action of a step fails, the completed actions of that step are undone where they can be
(ADR-039 §5.2). An earlier step is not undone; the `failed` outcome is where the author says what happens then. For a workflow of one
step this is what ADR-039 does today.

## 3. The rules

**D4. One module says what a definition is** (`Samen.Automation.Steps.Validate`), and a save asks it:

- a step has a key of its own, a known kind, the configuration of that kind, and exactly the outcomes of that kind;
- every outcome leads to a step that exists or to an end, and every step can be reached;
- every loop passes a `wait` or a `person` step, so a run cannot go round without end;
- an event wait always has a timeout, and a `person` step has a `timeout` outcome exactly when it has a time limit;
- at most 25 steps, 10 actions in a step, 6 choices, and 365 days for one wait;
- each action passes its own `validate/2` (`Samen.Automation.SavedCheck`);
- every condition, wait and interpolation, in whichever step, is on a condition-eligible field: the check of ADR-039 §4.4
  (`Samen.Automation.NonPiiPredicates`) walks the steps.

A refusal names the step by position and a fixed reason. It repeats no configured value.

## 4. The conversion

**D5. A list of actions is one step.** `Samen.Automation.Steps.from_flat/1` is pure. `actions` becomes the step `s1`, which leads to `end`
or `end_failed`; `conditions` stay where they are. It drops nothing: an action of a kind the app does not register is kept and
reported. A stored value that is no list of actions is refused, and never becomes a workflow that does nothing.

**D6. A dry run comes first.** `mix samen.automation.convert` reads every stored workflow, prints counts, and lists by id and reason what
would not convert and what would be reported. It changes nothing and has no option that does.

**D7. A later edit of the old fields wins.** `steps_from_digest` holds the digest of the flat fields a conversion read. When it differs
from the digest of the row's flat fields, they were written afterwards and are converted again.

## 5. Until the engine runs steps

The columns are there and empty. No action of the Workflow resource accepts them, so no page and no API can store steps that would not
run; a test holds that. The pinned definition of a run (ADR-039 §8.5) is unchanged. The resource checks steps on every write already,
so the action that will accept them inherits D4.

## 6. Consequences

- An app that mounts Automation adds two columns with one migration (`Samen.Automation.Migration.add_steps/2`, which derives the names
  from the app's resource). The release before runs on them unchanged.
- A workflow with more than 10 actions has no step form and is listed by the dry run. Its author splits it or shortens it.
- One stored form means the list of actions goes away once the conversion has run everywhere. That is a later decision with its own
  upgrade step.

## 7. Rejected

- **A free canvas with coordinates.** The order of steps and where outcomes lead is the whole definition; a picture can be drawn from it.
- **Reading both forms for good.** Two forms mean two editors, two validators and two readings of every rule.
- **Converting when a row is read, without a stored form.** The way back to an earlier release and the check of what converts both need
  the stored rows to be known beforehand.
