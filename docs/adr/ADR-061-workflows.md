# ADR-061 — Workflows: one stored shape, made of steps

- **Status:** **ACCEPTED (2026-12-23); BUILT in part.** Built: the step form, its rules, the pure conversion, the dry run over stored
  workflows, the two columns, the move of a run from step to step with its history (§6), and the engine that runs `actions` and
  `condition` steps (§5), the conversion of stored rows with the way back (§4), waits for a time and for an event, and decisions by a person (§6). Not built: the page on
  which a person decides, and the editor for steps.
- **Date:** 2026-12-23
- **Governs:** `Samen.Automation.Engine`, `Samen.Automation.StepWorker`, `Samen.Automation.Steps`, `Samen.Automation.Steps.Save`, `Samen.Automation.Steps.Validate`, `Samen.Automation.Convert` (`mix samen.automation.convert`),
  `Samen.Automation.Advance`, `Samen.Automation.Decide`, `Samen.Automation.Migration`, the columns `steps` and `steps_from_digest` of the Automation scope's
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
organisation. The note of a decision (D29) is the one field that may hold personal data, and it is in the vault.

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

**D23. A wait for an event is for the run's own record.** The step names `updated` or `destroyed` and always has a time limit. The run stores
the resource, the record and the event, and a write of that record looks for the runs that wait for it, in the same organisation, with one
indexed lookup in the write's transaction. It leaves one job for each, and the job moves the run (cause `event`). Nothing waits for `created`:
the record is there when the run is. A run without a record ends, `:no_subject_record`. After a deletion that was waited for, the run goes on
without the record.

**D24. Which resources send events is the app's choice, at compile time** (`event_resources`, `Samen.Automation.EventSources`). A resource that is
not listed gets no change, so its writes cost nothing. A save refuses a wait for an event the resource does not send. For a listed resource a
creation costs one query, and a change or a deletion two: is there a workflow to start, and is there a run to wake. The rows of the workflows,
runs and moves themselves send no events.

**D25. No event is lost between two steps.** An event counts from the moment the step directly before the wait begins: that step's move already
notes the record, and the move to a waiting step locks the record, so a write comes before the move or finds the run waiting. Where the wait is
the first step, a change of the record after the event that started the run counts, to the second; one in the same second may be missed, and the
time limit remains. An event that arrives while the workflow is stopped is kept on the run and counts when the workflow is started again,
also when the time limit has passed by then.

**D26. An event a run caused does not wake it.** The event carries the chain and the depth of the writes that led to it (ADR-039 §4.7). A run is not
woken when its workflow is in the chain, or past the depth limit. A run that is woken goes on with the event's chain and the greater depth, so
two workflows that wake each other end.

**D27. Who decides is looked up at the click.** `Samen.Automation.Decide.decide/5` takes the page's scope as the name of a person, never as
their rights: `Samen.Identity.ActiveMember` says whether they are an active member of the organisation now and with which role. They are the
named person, or hold at least the named role. The operator plane, an impersonation, an API key and a read-only page decide nothing. A
refused decision changes nothing and the run goes on waiting. So does one while the workflow is stopped, after the time limit, or for a
visit of the step that is over; of two people who decide at once, one is told that it was decided. The decision is a move like any other
(cause `click`, with the person), and what follows runs as the owner: a person who decides lends no rights. A save refuses a named person
who is not an active member. One who leaves later cannot decide, and the time limit or a cancel ends the wait.

**D28. A choice may need two persons.** It says `"second_person": true`, and the step names a role. The first click opens an approval of the
kind `workflow_decision` (ADR-040 §4) and the run goes on waiting; the same choice by another person confirms it. The engine of the approvals
keeps the rule that they differ, in its policy and in the database. The confirmation, the move and the audit entries are one transaction, and
both persons must hold the role then: when the first no longer does, the second click opens an approval of its own. The other choices need
one person. An approval that is still open when the run leaves the step is cancelled with the move. An app without an approval resource
cannot save such a choice; the kind needs no entry in its registry.

**D29. A decision may have a note.** It is vault-routed on the history row, so the operator plane sees a mask, and logs, job arguments and audit entries
never have it. It belongs to the click that moves the run: the first of two persons gives none. At most 2,000 characters.

**D30. The people who can decide are told, once the run waits.** The move to a `person` step leaves a job in its transaction, with ids only. The job
looks whether the run still waits there and writes one in-app notification for the named person, or for each active member with at least the
named role, at most 500. The text is the framework's and says no name, title or value; the inbox links it to the run. An app whose membership is a
function cannot be asked for a list: there the workflow's owner is told, when they can decide.

**D31. Three pages show the runs.** The mount of the builder serves them too: the runs of the organisation or of one workflow, one run, and "My
decisions", the runs that wait for a role the person covers or for them by name. A run is listed and shown only to somebody who can read its
workflow, so the runs of a deleted workflow are in the database and on no page. A decision is taken on the page of the run, beside the record.
The lists go by the time a run was made, over the index `(org_id, inserted_at, id)`.
Every button names the run and, for a decision, the move the page showed; the engine judges the person again (D21, D27), and a page that is
out of date says who decided. The note, the names and the record are resolved for the plane of the viewer. A webhook is shown by its host. The operator plane
reads and has no buttons.

**D32. A workflow is started on a record from the page of that record.** The company, the contact and the record screen offer an admin the active
workflows that are started by hand and are about that type of record (`Samen.Web.Automation.StartOn`). Everything is looked up again at the click, and
the record is the one the page showed.

**D33. A save says which version it started from.** `:update` takes `based_on`, the digest of the fields an editor shows
(`Samen.Automation.Definition.version/1`). The stored row is read again under a lock, and when it is another version by then the save is refused
with an error on `:based_on` (`Samen.Automation.UnchangedSince`): of two people the second is told, and nothing of the first is overwritten. A pause
or a new owner makes no other version. A save without `based_on` is not judged. Runs under way keep the definition they are pinned to.

**D34. An editor changes what was changed, and nothing else.** The draft (`Samen.Web.Automation.Draft`) names for each action and condition the stored one it
came from. A save writes only the fields that differ, and in an action only the settings whose text differs, so a setting the editor has no field
for and a value that is no text stay as they are. The address of a webhook and the settings of a kind the app registered are never sent to the
page again: an empty field keeps them. The refusals of a save are worded at the step they belong to (`Samen.Web.Automation.Problems`) and repeat no value.

**D35. One page edits a workflow, as one form.** `/automation/new` and `/automation/edit/:id` (`Samen.Web.Automation.EditorLive`) show the trigger, the
conditions and a column of step cards, each with a "then go to" for every outcome; a card also says which steps lead to it. There is no canvas and no
drag and drop: steps are added at an outcome, moved with two buttons and removed. A half-changed workflow is rarely one a run could follow, so nothing is written
before "Save", and a new workflow is a draft until an admin activates it in the list. Every event asks for the role the person has then. After a lost
connection the browser sends the form again; when the stored version is another one by then, the page says so, and the stored settings it does not
show have to be typed again before a save. Steps that were not changed are not judged again, so a name can be changed beside a step that
a later release would refuse.

**D36. A new app has no workflows until it asks.** `mix samen.gen.app` leaves Automation out, so an app that needs none has no table, page or scan of it.
`mix samen.gen.scope --workflows` (`Samen.Gen.Workflows`) adds the framework's domain (`Samen.Scopes.Automation`, ADR-058)
to the config, one migration, one route line and a test, to a new app and to an old one alike; there is no second way with its own code in `gen.app`. The migration calls
`Samen.Schema.up/2`. An app with a mount of its own lays its tables with `Samen.Automation.Migration.create_all/2`; a test compares them with those the migrations of
several releases gave Driftwood.

**D37. An escalation of a tenant's workflow is a wait and a notice.** The `escalate` action opened a case beside the run, which nobody could see or stop. As steps
(`Samen.Automation.Steps.Unfold`) it is the other actions at once, a wait until the deadline and a `notify` for each person of the chain, so the run shows
where it is and can be cancelled. A save of a list of actions and `mix samen.automation.convert` store these steps and leave the list alone: the release
before runs it as it did, and a way back pauses nothing. `of_workflow/1` knows the two for the same. A workflow that is not converted, and a run pinned to a list, open the escalation
as before. An author is not offered the kind, and a save of steps refuses it. Three things differ, and the conversion lists the workflows they touch: a
workflow that waits has one open run for a record, so another start in the meantime is skipped instead of moving the deadline; a run without a
record tells for each start; and a stopped workflow holds its waits. An escalation in a step with more steps after it is not converted, because a wait in its
place would hold those up; an admin replaces it. The escalation engine stays for support deadlines, dunning and chat, and finishes the cases that are open.

**D38. A notice says which workflow and which step it comes from.** The `notify` action names both and holds no id and nothing of the record; the
notification's metadata names the run, and the inbox links to it. The names are the author's free text, so they stand in the vaulted body only, and an operator sees
the mask. The notices the engine sends by itself (`Samen.Automation.Notices`) still name neither.

**D22. The limits.** 200 moves for a run (`failed / :too_many_moves`), 1,000 open runs for a workflow that can wait and 10,000 for an
organisation (`skipped / :too_many_open_runs`).

## 7. Consequences

- An app that mounts Automation adds two columns with one migration (`Samen.Automation.Migration.add_steps/2`, which derives the names
  from the app's resource), and the step columns of the run and the table of its moves with a second one
  (`add_run_states/3`), and the column of the note with a third (`add_decision_note/2`). The release before runs on them unchanged: every new column is empty or has a default.
- A workflow with more than 10 actions has no step form and is listed by the dry run. Its author splits it or shortens it.
- One stored form means the list of actions goes away once the conversion has run everywhere. That is a later decision with its own
  upgrade step.

## 8. Rejected

- **A free canvas with coordinates.** The order of steps and where outcomes lead is the whole definition; a picture can be drawn from it.
- **Reading both forms for good.** Two forms mean two editors, two validators and two readings of every rule.
- **Converting when a row is read, without a stored form.** The way back to an earlier release and the check of what converts both need
  the stored rows to be known beforehand.

## 9. Emails and sequences

A sequence is a list of emails with a delay before each. It is a workflow with less to choose, so an email is a kind of step, and the stored sequences become
workflows. The way an email is sent is ADR-014 §8's.

**D39. The step `email` sends one email for each time a run gets to it.** Its config is a subject and a text, sent as they are written with a link to
unsubscribe; the record of the workflow is a contact, which means the resource an Outreach mount names with `contact:`. The move that leads to the step writes
one `StepSend` row, unique for the run and the number of the move, and its job, in the transaction of the move. `Samen.Automation.EmailWorker` takes
the row before it calls the provider, stores the answer, and then moves the run by what the row says. A worker that comes back finds the row and
does what is left.

| The email | The way out |
|---|---|
| The provider accepted it | `sent` |
| The contact replied since the run began, or since a reply was last followed | `replied`, and nothing is sent |
| The contact is on the suppression list, is gone, has no address, or is still enrolled in the sequence | `refused` |
| An error of the provider, or the server stopped while it was being sent | `unknown` |

`unknown` is never repeated by itself. An author leads it to a person, and a way back from there to the step is a new visit with a row of its own. An email that cannot
go now (no provider, no page to unsubscribe, a list that cannot be read) is tried again every five minutes, and the run waits.

**D40. A stopped workflow sends nothing, and a run that ended sends nothing.** The worker reads the workflow, its owner and the run under the lock with
which it takes the row. A held run keeps its row; when the workflow is started again its email goes, once.

**D41. A wait can end with a reply.** `replied` is an event of a wait beside `updated` and `destroyed`. The mailbox tells the runs of a contact as it stores their
message, and the run asks the reply check (`Samen.Sequences.ReplyCheck`) once more when its time is up. An app that reads no replies cannot save such a wait.

**D42. Such a run has a queue and a form of its own.** Its jobs are in `automation_emails`, and its steps are pinned under the name `steps_v3`. The release before has neither: it
finds no step it could follow, moves nothing and sends nothing. A run without an email or a wait for a reply is pinned as before. While both releases run, the earlier one can dispatch
such a workflow and pins the steps under the name it knows; the release that starts the run gives them the new name before it writes the row.

**D43. The definition of a sequence is converted; its enrollments are not.** `mix samen.sequences.convert` makes a workflow of each sequence, owned by the longest-standing
active owner of the organisation, with a person's step after every email. Enrollments that are open get the rest of their emails from the sequence, and
`Samen.Sequences.Convert.open/1` counts them. A contact in one of them starts no run of the workflow until it ends. The sequence engine stays while one is open.

**D44. A member may start what an admin opened to them.** An admin starts any workflow by hand. A row of `Outreach.Sequence` that names a workflow is
the door for everybody else who may write (`Samen.Sequences.Door`): its action `:enroll_person` starts a run in the name of the person who asked. A converted
sequence is such a row, and an admin opens or closes the door of any workflow with emails on the page of the workflow.

**D45. A workflow has at most 75 steps,** so that a sequence of 25 emails, each with its wait and its person, is one workflow.

Unsubscribing puts the contact on the suppression list and ends their enrollments. It does not end a run: the next email takes the way `refused`, and what the author
put there still happens.

Tests: `samen_core/test/automation/emails_test.exs`, `samen_core/test/crm/sequence_door_test.exs`, `samen_core/test/crm/sequence_migration_test.exs`,
`samen_web/test/samen/web/sequence_workflow_test.exs`.
