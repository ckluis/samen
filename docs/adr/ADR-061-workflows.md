# ADR-061 — Workflows: one stored shape, made of steps

- **Status:** **ACCEPTED (2026-12-23); BUILT in part.** Built: the step form, its rules, the pure conversion, the dry run over stored
  workflows, the two columns, the move of a run from step to step with its history (§6), and the engine that runs `actions` and
  `condition` steps (§5), the conversion of stored rows with the way back (§4), and waits for a time (§6). Not built: waiting for an event, decisions by a person, and the editor
  for steps.
- **Date:** 2026-12-23
- **Governs:** `Samen.Automation.Engine`, `Samen.Automation.StepWorker`, `Samen.Automation.Steps`, `Samen.Automation.Steps.Save`, `Samen.Automation.Steps.Validate`, `Samen.Automation.Convert` (`mix samen.automation.convert`),
  `Samen.Automation.Advance`, `Samen.Automation.Migration`, the columns `steps` and `steps_from_digest` of the Automation scope's
  Workflow, the step columns of its Run, and its Transition.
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
(ADR-039 §5.2), the last one done first. An earlier step is not undone; the `failed` outcome is where the author says what happens then. For a workflow of one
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
would not convert and what would be reported. Without `--apply` or `--back` it changes nothing.

**D17. The conversion writes two columns.** `--apply` stores `steps` and `steps_from_digest` and touches nothing the release before reads, so a
converted workflow of one step runs there as it did. It writes a row only while its digest is the one it read. No run depends on it (D5, D7).

**D18. The way back is a command too.** `--back` pauses the active workflows whose list of actions only stands for their steps (D15), since the
release before would fail every run of them. It parks the runs that release cannot read: a run that waits or is held as `skipped / :killed`, and an error
kind it has no name for as `:action_failed`. `parked_state` and the outcome keep what stood there. `--apply` restores both; a run that waited comes back held, because its time may have passed.

**D7. A later edit of the old fields wins.** A row's list of actions is the mirror of its steps (§5). When it is not, the release before
wrote it afterwards, and its step form is what runs. `steps_from_digest` holds the digest of the flat fields as they stood when the
steps were written.

## 5. One engine, one stored form

**D13. The engine runs steps and nothing else.** `Samen.Automation.Engine` executes one step in one job and takes its outcome as the next
move (§6), which puts the job of the next step in the queue. The checks of ADR-039 stay: the owner's role, the two stop switches, the
organisation and the governed re-read of the record are read anew at every step. The workflow's conditions are judged once, before
the first step. A definition the engine cannot follow ends the run `skipped / :invalid_definition`.

**D14. A step's actions run at most once.** A step begins under a compare-and-set that gives the run a lease. A job that comes back to a
step that had begun ends the run as failed, `:internal_error`, and repeats nothing. `Samen.Automation.RunRecoveryWorker` ends a run
whose lease has passed.

**D15. A save writes both forms.** `Samen.Automation.Steps.Save` stores the steps and the list of actions that mirrors them, whichever of
the two was given. One `actions` step is mirrored by its actions. Any other workflow is mirrored by the one action
`{"kind": "steps"}`, which the release before does not know, so it ends such a run as failed and runs none of it. An action that
release adds beside the mirror leaves two versions; neither runs until the list is the mirror again or the steps are written anew. A
list of more than ten actions has no stored step form and runs as the list it is.

**D16. Runs have a queue of their own,** `automation_steps`. The release before does not have it, so it never takes a job whose steps it
would not understand. The jobs it left in `automation` are run by the same engine, on the list they pinned.

A `person` step and a `wait` for an event are refused on a save: nothing runs them yet.

## 6. A run and its moves

**D8. A run is a row, and a move is one transaction.** Between two steps nothing is held in memory, so a deploy or a restart loses no
run. `Samen.Automation.Advance.take/5` is the one way a run goes from step to step. It writes, together or not at all:

1. the run, only while it is still in the state and at the number of moves (`step_seq`) the caller saw;
2. a row of `Automation.Transition`: from and to (state and step), the outcome, the cause (`click`, `clock`, `event` or `engine`) and the
   person, when one moved it;
3. the audit entry: ids, step keys and closed lists;
4. the job that goes on with the run.

Of two callers that saw the same run one moves it. The other is told `:stale_step`, and nothing of its move is written. A run that comes
back to a step is at a higher number, so a click on the first visit does not count for the second.

**D9. The pinned definition decides where a run goes** (ADR-039 §8.5), never the workflow as it is today. A list of actions is followed as
the one step of D5. An `actions` or `condition` step is `running`, a `wait` or `person` step is `waiting`; `end` is `succeeded` and
`end_failed` is `failed`. `cancelled` is the state of a run somebody ended.

**D10. What a run waits for belongs to one step.** The time it wakes, the event, the person or the role, and the lease are columns of the
run. Each move clears them and sets those of the step it goes to; a run that has ended waits for nothing.

**D11. The history is append-only.** The resource has no action that changes or deletes a move, the database refuses an update, and
`(run, seq)` is unique. Nobody writes it but the engine: the policies refuse every actor. A member reads the history of their
organisation. It holds no personal data by schema.

**D12. One open run for a record, where the workflow can wait.** `open_key` is unique while it is set, and it is cleared when the run
ends. A second event of the record is recorded as `skipped / :already_open`. A workflow that cannot wait leaves the key empty and runs
for every event.

**D19. A wait is a time on the run.** The `:step_due` scan runs every minute over `wake_at` and moves each run whose time has come. A wait is
for a number of minutes, or until a date field of the record; a day begins at midnight UTC. The date is read when the run comes to the step
and again when it is due, so one that was moved to later is waited for. No date, or one more than 365 days away, ends the run,
`:invalid_at_attribute`. A run more than a day past its time is held like all overdue work (ADR-039 §4.8). After a wait the next step
has the event, the record, the depth and the chain the run started with; it has no list of changed fields.

**D20. A stopped workflow holds its runs.** A run that comes due, or is between two steps, while its workflow is paused or stopped keeps its
place, with `held_at` set. So does one whose owner is no longer an active member; the admins are told once. Starting the workflow by any
switch, or giving it a new owner, releases them in the same transaction, and a time that passed meanwhile is due at once. A run that has not
begun is `skipped / :killed`, as before (ADR-039 §8.4).

**D21. Who may change a workflow may cancel its runs,** one or all (`Samen.Automation.Runs`). A cancel is a move like any other, so of a
cancel and a timer one wins. A step that is running finishes its actions, and nothing after it starts; the outcomes of that step are not
added to the cancelled run. A workflow with open runs is not deleted.

**D22. The limits.** 200 moves for a run (`failed / :too_many_moves`), 1,000 open runs for a workflow that can wait and 10,000 for an
organisation (`skipped / :too_many_open_runs`).

## 7. Consequences

- An app that mounts Automation adds two columns with one migration (`Samen.Automation.Migration.add_steps/2`, which derives the names
  from the app's resource), and the step columns of the run and the table of its moves with a second one
  (`add_run_states/3`). The release before runs on them unchanged: every new column is empty or has a default.
- A workflow with more than 10 actions has no step form and is listed by the dry run. Its author splits it or shortens it.
- One stored form means the list of actions goes away once the conversion has run everywhere. That is a later decision with its own
  upgrade step.

## 8. Rejected

- **A free canvas with coordinates.** The order of steps and where outcomes lead is the whole definition; a picture can be drawn from it.
- **Reading both forms for good.** Two forms mean two editors, two validators and two readings of every rule.
- **Converting when a row is read, without a stored form.** The way back to an earlier release and the check of what converts both need
  the stored rows to be known beforehand.
