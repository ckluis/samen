# Upgrading from 0.9.0

<!-- upgrade: 0.9.0 to 1.0.0 -->

This guide takes an app that runs on samen 0.9.0 to 1.0.0. Release 0.9.0 runs workflows and sequences in two ways, the earlier one and the one
of today, and has the commands that convert what is stored. Release 1.0.0 has only the one of today. What 0.9.0 still accepts under an earlier name,
1.0.0 does not. Read [README.md](README.md) first for how upgrading works. To hand the work to an AI coding agent, give it the prompt in
[prompts/from-v0.9.0.md](prompts/from-v0.9.0.md).

An app on an earlier release takes 0.9.0 first ([from-v0.1.0.md](from-v0.1.0.md)), is deployed on it, and then takes 1.0.0. There is no way around it:
the commands of step A1 are in 0.9.0 only.

How to use it.

- `mix samen.upgrade --to v1.0.0` in the app says what changes in `mix.exs`. With the new release there, `mix samen.upgrade --from v0.9.0`
  lists the steps for your app and names the migration that is missing.
- Do A1 while 0.9.0 runs, the steps of group B and D before the deploy, and D59 with it. G1 comes last.
- `<app>` is your OTP app name, `<App>` its module.
- The migration of D59 removes columns. While it runs, no server of the app runs, and afterwards 0.9.0 does not start on that database. The way
  back is the backup made before it.

## Steps a person does on the running deployment

`**Operator step.**` under a heading says that a person does all of it on the deployment, `**Operator part.**` that the source or config part is for
whoever edits the app and the rest is for a person. The marked steps, in order:

- **A1** Let 0.9.0 finish its own work — The person converts the stored workflows and sequences, lets the open enrollments end, and runs the queries of the last point, all on the deployment that runs 0.9.0.
- **D59** The earlier engines and their columns go — The agent writes and tests the migration; the person stops the app, makes a backup, runs the migration on the production database and starts 1.0.0.
- **D100** The language of a person and of an organization — The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and decides which languages the app offers.
- **D101** A contact is found by a fingerprint of its address — The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and runs one command after the release before has stopped.
- **D102** The time zone of a person, an organization and a schedule — The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and may name the app's default time zone.
- **D104** What a person and an operator do with an account — The agent writes the migration and changes the code named below; the person applies the migration before the new release starts.

## A. While 0.9.0 runs

### A1. Let 0.9.0 finish its own work

**Operator step.** The person converts the stored workflows and sequences, lets the open enrollments end, and runs the queries of the last point, all on the deployment that runs 0.9.0.

<!-- applies: `Samen\.(Scopes\.)?(Automation|Outreach)\b` in lib config -->

**When this applies.** Your app has workflows or sequences: `rg -n 'Samen.Scopes.(Automation|Outreach)' lib config`. Every server runs 0.9.0.

1. Workflows. Store the steps of each one:

       mix samen.automation.convert            # counts, and changes nothing
       mix samen.automation.convert --apply

   On a release without Mix call `Samen.Automation.Convert.dry_run()` and `Samen.Automation.Convert.convert()`. It names each workflow it cannot
   convert, with the reason: one with more than 10 actions has to be split or shortened by its author, or deleted. It also takes out again the runs
   that were parked for the release before. Run it again until it converts nothing more and lists none.
2. Sequences, in an app with Outreach. Make a workflow of each one, with the module your app lists in `config :samen_core, :host_domains`:

       mix samen.sequences.convert --domain Samen.Scopes.Outreach
       mix samen.sequences.convert --domain Samen.Scopes.Outreach --apply

   On a release without Mix call `Samen.Sequences.Convert.dry_run/1` and `apply/1`. A sequence that stays as it is has its reason on its line: change
   it, or set its status to archived. An app with sequences and without workflows adds Automation first (steps D57 and D62 of
   [from-v0.1.0.md](from-v0.1.0.md)), or archives them: in 1.0.0 only a workflow sends the emails of a sequence.
3. Enrollments. 0.9.0 sends the rest of the emails of those that are open. One that is blocked goes on when its reason is gone; one that is paused waits for a
   person, who resumes it, answers on `/crm/sequences` what to do about an email of unknown fate, or stops it. The last line of the command counts them, with
   those that a reply paused; those have ended, and need nothing. The rest, by the table your app has (`Samen.Catalog.table_name/1` names it):

       SELECT qak_id, qak_org_id, qak_status, qak_paused_reason FROM qak_enrollment
       WHERE qak_status IN ('active', 'blocked') OR (qak_status = 'paused' AND qak_paused_reason IS DISTINCT FROM 'replied');

   One that nobody wants any more is stopped in the running app (`bin/<app> remote`, or `iex -S mix`):

       Samen.Scopes.Outreach.Enrollment |> Ash.get!("<id>", authorize?: false) |> Ash.Changeset.for_update(:stop, %{}) |> Ash.update!(authorize?: false)

4. The jobs of the earlier engines end by themselves within minutes. Ask the database, on the day itself too:

       SELECT worker, state, count(*) FROM oban_jobs
       WHERE worker IN ('Samen.Automation.RunWorker', 'Samen.Sequences.SendWorker')
         AND state NOT IN ('completed', 'discarded', 'cancelled')
       GROUP BY 1, 2;

**Check.** Both commands end without an error and change nothing more, and the two queries answer no row.

Why: nothing in 1.0.0 would do this work. If skipped: the migration of D59 refuses to start, changes nothing, and says what is open; the app has to go
back to 0.9.0 for it.

## B. The release and the config

### B1. Take the release

<!-- applies: every -->

1. In the app: `mix samen.upgrade --to v1.0.0`, and with `--apply` it writes the tag into `mix.exs`. An app that names a checkout by path moves the
   checkout to the tag. Then `mix deps.get`. An app that merged 0.9.0 into a changed copy of Samen merges the tag `v1.0.0` the same way, without the graft (step A3 of [from-v0.1.0.md](from-v0.1.0.md#an-app-that-holds-a-changed-copy-of-samen)).
   An app that uses an adapter package (`samen_postmark`, `samen_ses`, `samen_resend`, `samen_stripe`, `samen_anthropic` or `samen_kms_aws`) runs `mix deps.unlock mint` before `mix deps.get`: they ask for `mint` 1.12.2 or later (EEF-CVE-2026-155482).
2. `mix samen.upgrade --from v0.9.0` lists the steps of this guide for your app.

### B2. The app's registry of abbrevs is its own

<!-- applies: no `abbrev_registry` in config -->

From 1.0.0 on the build refuses an app that has no registry of its own; 0.9.0 prints a notice. Do step D85 of [from-v0.1.0.md](from-v0.1.0.md):
`mix samen.abbrev.extract` writes the file, and `config :samen_core, :abbrev_registry` names it.

Find it: `rg -n 'abbrev_registry' config`

If skipped: the app does not compile, and the message names the command.

### B3. Config keys under their present name

<!-- applies: `approver_membership|Samen\.Sequences\.SendWorker|config :samen_core, *:?ash_domains|config :samen_core,$` in config lib test -->

| 0.9.0 also read | write |
|---|---|
| `config :samen_core, Samen.AI.Agent, approver_membership: M` | `config :samen_core, Samen.Identity.ActiveMember, membership: M` |
| `config :samen_core, :ash_domains, [...]`, when `:host_domains` was not set | `config :samen_core, :host_domains, [...]`. `config :<app>, :ash_domains` is Ash's own key of your app and stays |
| `config :samen_core, Samen.Sequences.SendWorker, step_send_resource: ..., adapter: ..., adapter_config: ...` | nothing: delete it. Emails leave through `config :samen_core, :delivery_provider` |

Find it: `rg -n 'approver_membership|Sequences.SendWorker|samen_core.*ash_domains' config lib test`

If skipped: with the first, no workflow runs and no agent's proposal is approved, with the reason `approver_unresolvable`. With the second, the app does not start
and the message names the key. The third is not read any more.

## D. Code and database

### D1. Code that calls the earlier engines

<!-- applies: `Automation\.(RunWorker|Convert)|RunRecord\.(claim|succeed!)|Steps\.(from_flat|of_workflow|mirror)|Sequences\.(SendWorker|Convert|ask|advance|transition!|next|later|fetch)|Consent\.state\(|SequencesReads\.(enroll|answer)\(|parked_state|steps_from_digest|SequenceStepDue|Outreach\.(Enrollment|StepSend|Sequence)|\.actions\b` in lib test priv -->

| What is gone | what to use |
|---|---|
| `Samen.Automation.RunWorker` | the engine starts runs itself: `Samen.Automation.trigger_manual/2`. In a test drain the queues `:automation`, `:automation_steps` and `:automation_emails` |
| the field `actions` of a workflow | `steps`. A save still takes a list as `actions: [...]` and stores the one step it is. `Samen.Automation.Steps.from_actions/1` gives that step |
| `:start`, `:park` and `:unpark` of a run, and its field `parked_state` | `:advance`, which only the engine calls |
| `Samen.Automation.RunRecord.claim/1` and `succeed!/2` | nothing: a run moves through `Samen.Automation.Advance` |
| every action that made or changed an enrollment (`:enroll`, `:pause`, `:resume`, `:stop`, `:go_on`, `:send_again`) | `:enroll_person` of the sequence, with `person_id`, starts a run; `Samen.Automation.Runs.cancel/2` ends one |
| the field `steps` of a sequence in a save | the emails are in its workflow, on `/automation`. The field stays readable |
| `:queue` and `:requeue` of an email (`StepSend`) | nothing: a run queues its emails |
| the functions of `Samen.Sequences` other than `reasons/0`, and `Samen.Sequences.SendWorker` | nothing: they were the engine of the sequences |
| `Samen.Web.CRM.SequencesReads.enroll/4` and `answer/4` | `enroll_person/3`; an email whose fate is not known is answered on the page of its run |
| `Samen.Marketing.Consent.state/3` | `state_result/3`, which answers `{:ok, state}` or `{:error, :unavailable}` |
| `mix samen.automation.convert` and `mix samen.sequences.convert` | nothing: A1 was their last use. Take them out of scripts and release functions |

Find it: `rg -n 'RunWorker|parked_state|steps_from_digest|SendWorker|Consent.state\(|:enroll\b|:resume\b|SequencesReads' lib test priv`

The enrollments of before stay in their table, and the page of the sequences lists them as earlier enrollments. An admin can delete one; nothing changes one.

If skipped: the compiler names each call of a function that is gone, and a call of an action that is gone answers `no such action`.

### D59. The earlier engines and their columns go

**Operator part.** The agent writes and tests the migration; the person stops the app, makes a backup, runs the migration on the production database and starts 1.0.0.

<!-- applies: `Samen\.(Scopes\.)?(Automation|Outreach)\b` in lib config -->

**When this applies.** Your app has workflows or sequences. Release 0.9.0 ends at version 10 of the framework's schema; this is version 11. An app with neither has no such migration: `mix samen.schema.status` says its database is as it should be.

1. An app that lists the framework's own domains (`Samen.Scopes.Automation`, `Samen.Scopes.Outreach`) in `config :samen_core, :host_domains`:
   `mix samen.upgrade --from v0.9.0 --apply` writes the migration, for this step, D100, D101, D102 and D104 in one: `version: 15` in place of 11. For this step alone it is this one:

       defmodule <App>.Repo.Migrations.SamenSchemaV11 do
         use Samen.Migration, phase: :contract

         def up, do: Samen.Schema.up(__MODULE__, version: 11, otp_app: :<app>, repo: <App>.Repo)
       end

2. An app that mounts them in modules of its own writes it by hand, with a line for each of the two it has:

       defmodule <App>.Repo.Migrations.EarlierEnginesEnd do
         use Samen.Migration, phase: :contract

         def up do
           Samen.Automation.Migration.finish_steps(repo(), <App>.Automation)
           Samen.Sequences.Migration.finish_sequences(repo(), <App>.Outreach)
         end
       end

   Nothing checks at the start whether this one ran. Without it the columns stay, unread, and a workflow that was not converted does not run.
3. It has no `down/0`. What it removes: `actions` and `steps_from_digest` of the workflow, `parked_state` of the run, and their catalog rows. It changes
   no other column and no row of yours. The tables of Outreach stay as they are.
4. Run it in development, and write the schema dictionary again: `mix samen.catalog.dump --output schema.dict.json`.
5. The person, on the day, after A1:

       # site up, on 0.9.0: both commands of A1 convert nothing more
       # stop every server of the app
       # make a backup of the database
       mix samen.schema.status      # with the new release: "will remove ..." for each table, no "will refuse"
       mix ecto.migrate             # or bin/<app> eval '<App>.Release.migrate()'
       # start 1.0.0

   The app is stopped because 0.9.0 cannot work on the tables without the columns: its workflows would fail from the moment they are gone.

**It refuses** while the database holds work that only 0.9.0 can finish, and changes nothing. The message has one line for each kind, with the ids and what to do:

       2 workflow(s) are not converted to steps: run `mix samen.automation.convert --apply`; ...
       1 run(s) are parked for an earlier release: ...
       3 enrollment(s) are open (active, blocked or paused), ...: let them finish, or stop them with the `:stop` action of the enrollment
       1 sequence(s) with emails have no workflow: run `mix samen.sequences.convert --apply`; ...
       4 job(s) of Samen.Sequences.SendWorker are not finished: let 0.9.0 run them

Start 0.9.0 again, which still runs because nothing was changed, do what the lines say, and stop it again.

**A way back.** Restore the backup and start 0.9.0. What was written after the migration is not in the backup. A job of a scan of enrollments that was
waiting (its worker ends in `SequenceStepDueScheduler` or `SequenceStepDue`) carries no work: Oban logs that its module is gone and discards it after its last try.

**Check.** `mix samen.schema.status` says that nothing is pending, and a workflow you start ends as `succeeded` in the run log.

Why: one engine runs the workflows and sends the emails, with one history of each run. If skipped: an app that lists the framework's domains does not start, and the
message names the command. In an app with modules of its own, a workflow that was not converted does not run.

### D100. The language of a person and of an organization

**Operator part.** The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and decides which languages the app offers.

<!-- applies: every -->

**When this applies.** Always for points 1 to 4. An app that offers one language looks and works as before; its database gets two columns that stay empty.

1. Add a migration with the newest timestamp of the directory:

       defmodule <App>.Repo.Migrations.LanguageOfAPerson do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 12, otp_app: :<app>, repo: <App>.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 11, otp_app: :<app>, repo: <App>.Repo)
       end

   `down` says the version your last such migration has: 11 after D59, 10 in an app that did not need D59. The app does not start before this one ran: the message names the version. `mix samen.upgrade --from v0.9.0 --apply` writes it for you, in one
   migration for this step, D59, D101, D102 and D104, those your app needs.

   An app that has its own Identity (`use Samen.Scopes.Identity` in a module of the app) adds the columns to its own tables too, in a migration with `use Samen.Migration`. The prefixes are
   those of your `org` and `user`:

       alter table(:acc_org), do: add(:acc_language, :text)
       alter table(:acu_user), do: add(:acu_language, :text)

   Moving that Identity to the framework later (step D34 of [from-v0.1.0.md](from-v0.1.0.md)) takes these columns as they are.

   Then `mix ecto.migrate`, and `mix samen.catalog.dump --output schema.dict.json`. An app that keeps descriptions of its columns names these two as well.
2. In the router, put `plug(Samen.Web.Language)` in each pipeline whose pages are made by the app itself, after `fetch_session`. An app with its own Identity names it:
   `plug(Samen.Web.Language, namespace: <App>.Operator)`. A LiveView of the app that is open to anybody takes
   `on_mount: [{Samen.Web.Language, :page}], session: {Samen.Web.Language, :page_session, [%{}]}` in its `live_session`. Pages
   behind `Samen.Web.TenantAuthz`, `Samen.Web.Operator.Authz` and `Samen.Web.Auth`, and all pages of the framework, have it already.
3. In a root layout of the app, write `<html lang={Samen.Web.Language.tag()}>` in place of `lang="en"`.
4. In your own code, change the calls that make the text of a mail. The language is an argument now, because a mail is in the language of who gets it and not of who caused it:

   | call | now |
   |---|---|
   | `Samen.Delivery.Rendering.auth_content(context, token, opts)` | `auth_content(context, token, language, opts)` |
   | `Samen.Delivery.Rendering.account_exists_content(opts)` | `account_exists_content(language, opts)` |
   | `Samen.Delivery.Rendering.lifecycle_content(event)` | `lifecycle_content(event, language)` |
   | `Samen.Delivery.Rendering.csat_survey_content(token, opts)` | `csat_survey_content(token, language, opts)` |

   `Samen.Identity.Language.of_person/3` gives the language of a person. `Samen.Delivery.AuthMailer` asks for it by itself: whoever only calls that has nothing to change.
   `Samen.Identity.Language.of_recipient(org_id, user_id)` gives it when you know no more than that, and the default of the organization for somebody who is no user of it. `Samen.Delivery.Rendering.render/5`
   runs the template of a mail in the language named as `language:`. A notice you send with `Samen.Notifications.Engine.notify/2` is in the reader's language when its `rendered_body` is a function
   (`fn -> gettext("Your trial ends soon.") end`); a text stays as it is.
5. **To offer a second language, the person decides which**, and the agent writes `config :samen_core, Samen.Languages, default: "en", offered: ["en", "nl"]`. The profile page then lets a
   person choose, and an admin the default of the organization. `mix samen.verify.routes` names each page that does not set the language of who reads it. samen has no translations of its own
   texts yet: until your app gives them, those stay English in every language. `mix samen.text.language nl` writes the files to translate, for the app's own texts and for the
   framework's, and says which backend the app still needs ([docs/guides/languages.md](../guides/languages.md)). An app that has such a backend in a directory inside `priv/gettext` moves it to `priv/samen_gettext`.

**On the deployment, the person** applies the migration with the release, as for every release: `bin/<app> eval '<App>.Release.migrate'`. The site stays up, and the release before runs with
the two columns too. An app that does D59 has the site down for that step, and applies all of them then. To go back in an app that did not need D59, start the release before. `mix ecto.rollback` from the new one removes the two columns, and with them the languages people chose.

Find it: `rg -n 'auth_content|account_exists_content|lifecycle_content|csat_survey_content|lang="en"|pipeline :browser' lib`

**Check.** `mix samen.schema.status` prints `installed at version 12` (15 after step D104), and `mix samen.verify.routes` passes.

Why: a page and a mail are then in the language of the person who reads them. If skipped: the app does not start.
(CHANGELOG: "Added: a person chooses a language, and an organization its default")

### D101. A contact is found by a fingerprint of its address

**Operator part.** The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and runs one command after the release before has stopped.

<!-- applies: every -->

**When this applies.** Always for point 1. The command is for an app with contacts (CRM) or billing customers; it finds nothing to do in another.

1. Add a migration with the newest timestamp of the directory:

       defmodule <App>.Repo.Migrations.FingerprintsToFindBy do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 13, otp_app: :<app>, repo: <App>.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 12, otp_app: :<app>, repo: <App>.Repo)
       end

   An app that has none of the two is not refused without it, and can add it later. `mix samen.upgrade --from v0.9.0 --apply` writes one migration for this step, D59, D100, D102 and D104.
2. A resource of the app's own that the mailbox sync matches (`person_resource:` of `Samen.Mailbox.Config`), or that a company is linked to by domain, says so in its `pii` section. Those made
   by `use Samen.Scopes.Crm` and `use Samen.Scopes.Billing` have it:

       pii do
         vault :pii_email
         pii_attribute :emails, Samen.Type.Emails, vault: :pii_email
         lookup :emails, by: :address
       end

   `by: :address` finds a record by the whole address, `by: :domain` by what is after the `@`.
3. `max_match_candidates` is no longer an option of `Samen.Mailbox.Config` or `Samen.CRM.AccountLink.Config`: remove it. `Samen.Mailbox.Match.person_for_address/2` answers `:ambiguous`, and
   no longer `nil`, for an address that two or more contacts have. The result of `Samen.Mailbox.sync/2` has `ambiguous:`, the number of those emails.

**On the deployment, the person**

1. applies the migration with the release: `bin/<app> eval '<App>.Release.migrate'`. The site stays up, and the release before runs with the table too. With D59 it is
   part of that day;
2. starts the new release and stops the one before. From here on each contact that is written gets its fingerprints. Until the next point no email is read or sent in an organization with contacts
   from before: the mailbox page says how many are left, and nothing is lost, because the sync goes on where it was;
3. runs, in the new release, the next line. It needs a release with a node name: with `RELEASE_DISTRIBUTION=none`, build the release with `RELEASE_DISTRIBUTION=name` and `RELEASE_NODE="<app>@127.0.0.1"` in `rel/env.sh.eex`, as a
   generated `--deploy` app has them. `bin/<app> rpc 'IO.inspect(Samen.Pii.Lookup.backfill())'`. It reads the contacts and billing customers in pages of 200 and holds no page longer than the write
   of its fingerprints. It prints `recorded`, `changed` (written by the app meanwhile, so done) and `unfinished` (an address that could not be read: the log says why). Run it again until `unfinished: 0`; it can be
   stopped and run again at any time;
4. may then run `bin/<app> rpc 'IO.inspect(Samen.Mailbox.match_again())'`, which puts stored emails that are on no record on the contact or company that has the address now. It does not touch
   an email that is on a record.

To go back in an app that did not need D59, start the release before. It does not write fingerprints: when you go forward again, run point 3 again, because a contact it changed is still found by the address it had.
`mix ecto.rollback` from the new release drops the table; nothing else is in it.

Find it: `rg -n 'max_match_candidates|person_for_address|person_resource:|AccountLink' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 13` (15 after step D104). `Samen.Pii.Lookup.backfill()` prints `unfinished: 0`, and the mailbox page no longer says that a contact cannot be found.

Why: an email is put on the right contact in an organization of any size, without decrypting every contact for it. If skipped: an app with contacts or billing customers does not start; without the command it
reads no email in an organization that had contacts before.
(CHANGELOG: "Changed: an email finds its contact among any number of them")

### D102. The time zone of a person, an organization and a schedule

**Operator part.** The agent writes the migration and changes the code named below; the person applies the migration before the new release starts, and may name the app's default time zone.

<!-- applies: every -->

**When this applies.** Always for point 1. Nobody has a time zone at first, so pages, digests and workflows stay in UTC until somebody chooses.

1. Add a migration with the newest timestamp of the directory:

       defmodule <App>.Repo.Migrations.TimeZones do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 14, otp_app: :<app>, repo: <App>.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 13, otp_app: :<app>, repo: <App>.Repo)
       end

   `mix samen.upgrade --from v0.9.0 --apply` writes one migration for this step, D59, D100, D101 and D104.

   An app that has its own Identity or its own Automation (`use Samen.Scopes.Identity` or `use Samen.Scopes.Automation` in a module of the app) adds the columns to its own tables too, in a migration
   with `use Samen.Migration`. The prefixes are those of your `org` and `user`:

       alter table(:acc_org), do: add(:acc_time_zone, :text)
       alter table(:acu_user), do: add(:acu_time_zone, :text)
       Samen.Automation.Migration.add_schedule_time_zone(__MODULE__, <App>.Automation.Workflow)

   Then `mix ecto.migrate`, and `mix samen.catalog.dump --output schema.dict.json`. An app that keeps descriptions of its columns names these three as well.
2. `mix deps.get`: samen_core depends on `tz`, which holds the rules of the zones and opens no connection. An app that uses `tzdata` can keep it.
3. In your own code: `Samen.Notifications.Digest.offset_minutes/1` is gone; `Samen.TimeZones.shift/2` gives a moment on the clock of any zone. `Samen.Automation.ScheduleArm.next_fire` takes the zone of the
   schedule: `next_fire(cron, time_zone, now)`.
4. Look at the repeating events and the digests that have a time zone other than `Etc/UTC` already. Such an event keeps its hour on the clock of its zone now, so in the other half of the year it is an hour away
   from where it was, in the calendar and in the calendar file. Such a digest follows summer time, for every zone and not for twelve.
5. Optional: write dates and times on your own pages with `Samen.Format`, which knows the reader's zone and language, and begin with the check `mix samen.verify.dates --write-baseline`
   ([docs/guides/languages.md](../guides/languages.md)). A mail that shows a time takes the zone of who gets it: `Samen.Delivery.Rendering.render/5` has the option `:time_zone`.
6. The pages of samen, and the generated screens that use `Samen.UI.Value`, show a time in the reader's zone. A field `type="datetime-local"` in a form of your app still shows and reads UTC. Where the same time stands on the page
   too, give the field `in_zone`, and call `Samen.UI.Form.params(params)` in the events of the form (`phx-change` and `phx-submit`) before the form reads them. A form that has no such field needs nothing.

**On the deployment, the person** applies the migration with the release: `bin/<app> eval '<App>.Release.migrate'`. The site stays up, and the release before runs with the three columns too. With D59 it is part of that day.
An app whose people are mostly in one zone may name it: `config :samen_core, Samen.TimeZones, default: "Europe/Amsterdam"`. It moves the times on pages and of digests for whoever chose none, and no workflow.

A workflow from before has no zone and runs at the same times in UTC. One that is made after the upgrade gets the zone of its organization; the editor shows it and changes it. To go back in an app that did not need D59,
start the release before: it reads every schedule in UTC. It does so too while it still runs beside the new one: choose the zone of a workflow when it has stopped. A workflow that has a zone, and was run by the release
before, starts one more time at the hour in UTC, and at its own hour from then on. `mix ecto.rollback` from the new one removes the three columns, and with them the zones people chose.

Find it: `rg -n 'datetime-local|offset_minutes\(|ScheduleArm|Calendar.strftime|Date.utc_today|use Samen.Scopes.(Identity|Automation)' lib config`

**Check.** `mix samen.schema.status` prints `installed at version 14` (15 after step D104). The profile page offers a time zone.

Why: a person reads times on their own clock, and "every Monday at 9:00" is 9:00 where the work is, in summer too. If skipped: the app does not start.
(CHANGELOG: "Added: a person has a time zone, and an organization its default")

### D103. Code that calls the machinery of samen

<!-- applies: `Samen\.(Gen|Lint|Verifiers|Transformers|PiiReads|CatalogMeaning|PiiClassify|PiiReasonScan|AbbrevRegistry|Verifier)\b|Samen\.Pii\.Verifiers|Samen\.Kms\.(Binding|Crypto|AfterRestore|Export|Import|Rotation)\b|Samen\.Automation\.(Definition|RunRecord|StepWorker|DispatchWorker|NonPiiPredicates)\b|Samen\.Web\.[A-Za-z.]*[A-Za-z](Live|Controller|Reads)\b|Samen\.Web\.[A-Za-z]+\.Reads\b|Samen\.Backup` in lib test config priv -->

**When this applies.** Your own code or tests name one of these modules. Nothing has to change for the app to run.

1. [compatibility.md](../compatibility.md) lists, under "Not promised", the documented modules that a later 1.x may change or remove: what is behind the Mix tasks, the build
   and the key store, the pages, and what is not built yet. Use what is promised in their place:

   | instead of | use |
   |---|---|
   | `Samen.Verifiers.*`, `Samen.PiiClassify` and the other checks | the task: `mix samen.verify.<name>` |
   | `Samen.Kms.Rotation`, `Samen.Kms.Export`, `Samen.Kms.Import`, `Samen.Kms.AfterRestore` | `mix <app>.kms.*`, or `Samen.Kms.Reconcile.command/4` |
   | `Samen.Automation.RunRecord` | `Samen.Automation.Runs` and the `Run` resource |
   | a page or a controller of `Samen.Web` in a route of your own, such as `Samen.Web.Operator.AggregateLive` | the route macro: `samen_operator_routes(…, include_aggregate: true)`, with `:aggregate_loader` in `labels:` |
   | `Samen.Web.*.Reads` | your own query, or the JSON API |

   Code that stays with one of them works on 1.0.0. Keep a test that fails when it is gone.
2. `Samen.Backup.Verification.verify/1` without tables to compare answers `{:error, :no_expected_manifest}`, and the scheduled check fails with it. Give it an
   `expected_manifest:`; `Samen.Backup.Verification.capture/2` makes one.

Find it: `rg -n 'Samen\.Web\.[A-Za-z.]*[A-Za-z](Live|Controller|Reads)\b|Samen\.Web\.[A-Za-z]+\.Reads\b' lib test`, and `rg -n 'Samen\.(Gen|Lint|Verifiers?|Transformers|PiiReads|PiiClassify|PiiReasonScan|AbbrevRegistry|CatalogMeaning|Backup|Kms\.(Binding|Crypto|AfterRestore|Export|Import|Rotation))\b' lib test config priv`

Why: what is on the list keeps working within 1.x, and these are not on it. If skipped: nothing changes now; a later 1.x may stop such code from compiling.
(CHANGELOG: "Added: a check of a restored database, and what 1.x promises")

### D104. What a person and an operator do with an account

**Operator part.** The agent writes the migration and changes the code named below; the person applies the migration before the new release starts.

<!-- applies: every -->

**When this applies.** Always for point 1.

A person changes the address they sign in with, and deletes their own account, on the page Security of the settings. An operator suspends an account, changes its plan, gives money back for a paid
invoice and writes notes, on a page of the operator console (`/operator/accounts/<id>/actions`). In an app that lists `Samen.Scopes.Support` the people of an organization write what is wrong or missing in
the app (`/settings/feedback`), and the operator reads it (`/operator/feedback`).

1. Add a migration with the newest timestamp of the directory:

       defmodule <App>.Repo.Migrations.AccountActions do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 15, otp_app: :<app>, repo: <App>.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 14, otp_app: :<app>, repo: <App>.Repo)
       end

   `mix samen.upgrade --from v0.9.0 --apply` writes one migration for this step, D59, D100, D101 and D102.

   It adds two columns to the tables of Identity, to an app that lists `Samen.Scopes.Support` the tables of the notes and of the feedback, and to one that lists
   `Samen.Scopes.Billing` a column for the items of a subscription and the table of the invoices that could not be collected. The map of an app that took over its own Support or
   Billing (`prefixes:`) stays as it is: the new tables have the abbrevs `qar`, `qas` and `qat`. An app that has one of them on a table of its own already is told at compile time, and writes `account_note:`,
   `feedback:` or `dunning_case:` with another abbrev in that map.

   An app that has its own Identity (`use Samen.Scopes.Identity` in a module of the app) adds the columns to its own tables too. The prefixes are those of your `org` and `user`:

       alter table(:acu_user), do: add(:acu_new_email, :text)
       alter table(:acc_org), do: add(:acc_suspended_at, :utc_datetime)

   An app that has its own Billing (`use Samen.Scopes.Billing` in a module of the app) adds one column too, with the prefix of its `subscription`:

       alter table(:acs_subscription), do: add(:acs_subscription_items, :map)

   Then `mix ecto.migrate`, and `mix samen.catalog.dump --output schema.dict.json`. An app that keeps descriptions of its columns names the new ones as well.
2. In a suspended organization nobody is an active member. `Samen.Auth.OrgActor` and `Samen.Scope.ApiKey` know that. If a module of your app reads the memberships itself to say in which organizations a person
   may work, take the suspended ones out: `Samen.Identity.Suspended.among/2` names them.
3. `samen_auth_routes` serves `/email/:token`, the link of the confirmation mail, and `samen_settings_routes` serves `security/email`, `security/delete-account`, `account-deleted` and `feedback`. When your app has a page
   at `/email/…`, give the route another one: `email_change_path: "/new-email"`.
4. A payment provider of your own (`Samen.Billing.Provider`) can give money back when it has `refund_invoice/3`. Without it the page says that it cannot, and nothing happens. The callback gets a key and must give the
   money back once for it, also when the same key comes again weeks later; its documentation says what it answers.
5. Digests, notification mails and marketing emails of a suspended organization wait until the suspension is lifted. A webhook that was queued before the suspension still leaves, and so do mails about the account itself, such
   as a password reset. A job of your app that acts for an organization asks for itself: `Samen.Identity.Suspended.among/2`.
6. An app that keeps the operator's book with `Samen.Billing.PlatformMirror` can keep the invoices that could not be collected, and report usage, with the same `platform`. Both are off without their line:

       config :samen_core, :billing_dunning_mirror, {Samen.Billing.PlatformDunningMirror, platform}
       config :samen_core, :billing_usage_mirror, {Samen.Billing.PlatformUsageMirror, platform}

   A failed payment then leaves the features for 14 days from the first failure, and never less than what is paid; `config :samen_core, :billing_grace_days, 7` is another number and 0 is at once. An app that had
   a mirror of its own for failed payments kept them until the end of the invoice's period.

   Usage is reported as the total of the billing period, in Stripe by meter events. It is experimental and was not tried against a real account. The meter, its price and the two jobs are in `docs/guides/generators.md`
   ("Metered usage"). Do not write the second line in an app that reports its usage itself: it would be reported twice. A `Samen.Billing.UsageMirror` of your own names the `customer_ref` in place of the
   `provider_ref`, and a provider of your own gets `:total` in place of `:quantity` in `report_usage/2`: it bills the last one of a period and adds none up.
7. An app that lists `Samen.Scopes.Support` and has a JSON:API can let a program send feedback and list it, on `/api/v1/feedback`. Add `json_api: true` to `config :samen_core, Samen.Scopes.Support` (write the line when
   the app has none), add `Samen.Scopes.Support` to the `domains:` of the API's router, and write the two committed files of the API again: `mix samen.verify.api_contract --version v1 --update` and
   `mix samen.verify.openapi --router <App>Web.Api.Router --version v1 --update`. A key needs the scope `support.feedback`; in an app that took over its own Support the first word is the one its keys have now.

**On the deployment, the person** applies the migration with the release: `bin/<app> eval '<App>.Release.migrate'`. The site stays up, and the release before runs with the new columns and the table too. It does
not know a suspension, so suspend nobody before it has stopped. With D59 it is part of that day. The operator gives money back with the key of your payment provider: a restricted key of Stripe needs the right to
write refunds. For failed payments the webhook endpoint in Stripe also sends `invoice.payment_failed`, `invoice.voided` and `invoice.marked_uncollectible`. Usage needs a meter there, and a restricted key the right to write
meter events. Only the owners and admins of the operator's organization change a plan and give money back.

To go back, lift every suspension first: the release before lets the people of a suspended account in again, and leaves the workflows that were held as they are. `mix ecto.rollback` from the new one removes the columns, and refuses while one of the new tables has rows.

Find it: `rg -n 'Membership|@behaviour Samen.Billing.(Provider|UsageMirror)|"/email' lib`

**Check.** `mix samen.schema.status` prints `installed at version 15`. The page Security offers "Change your sign-in address", and an account of the operator console links to "Suspend, plan, refund, notes". With Support, the settings and the operator console each have
an entry "Feedback".

Why: a person could not change their address, and an operator had no page to stop an account or to give money back. If skipped: the app does not start.
(CHANGELOG: "Added: a person changes their sign-in address, and an operator suspends an account", "Added: feedback to whoever runs the app" and "Added: failed payments and usage at the payment provider are kept")

### D105. The checks of the start come before the app serves

<!-- applies: `Schema\.Status\.checked` in lib -->

**When this applies.** `start/2` in `lib/<app>/application.ex` ends with `Samen.Schema.Status.checked`, as in every generated app.

The checks of the start say whether the app can run on this database: its schema, its suites, its key store, and whether it was restored from a backup. In 1.0.0 they can be a child of the
application, right after the repo, so that a refused start has run no job and answered no request. Add the line to the children, before Oban, the endpoint and whatever else reads the database:

    <App>.Repo,
    {Samen.Schema.Status, <App>.Repo},
    {Oban, ...}

The line at the end of `start/2` stays: it raises the refusal with its message.

Find it: `rg -n '\.Repo,$|Schema.Status' lib/<app>/application.ex`

**Check.** The app starts. On an empty database it stops with the message about the kernel schema, and its log has no line `Running <App>Web.Endpoint`.

Why: without the line the checks run when everything else has started, as in 0.9.0. If skipped: the app starts, and a refused start stops it a moment later instead of before it serves.
(CHANGELOG: "Changed: the checks of a start run before the app serves")

## G. Verify

### G1. The app's gate

<!-- applies: every -->

1. `mix compile --warnings-as-errors`, the app's tests, and its gate (`ci.sh` in a generated app). The count of tests must not fall.
2. `mix samen.upgrade --from v0.9.0` names no missing migration.
3. On the deployment: sign in, open `/automation` and a run, and open `/crm/sequences` in an app that has it.

## What was run to test this guide

`scripts/upgrade_rehearsal.sh second` takes an old app through [from-v0.1.0.md](from-v0.1.0.md) and then through this guide: D100, D101, D102 and D104 with the site up, and D59 with it down.

The migration of D59 comes from the build: `samen_core/test/schema/suites_v11_test.exs` runs it against a database for every kind of open work, for an app that
lists the domains and for one that calls the two functions, and demo, driftwood and the test hosts of the packages took it with the others. The commands of A1 ran on
the rehearsal's app when they were built. No deployed app that took the tag `v0.9.0` went through this guide yet; the lists of B3 and D1 were
made from the public surface of both releases (`priv/samen/public_surface.txt`).

The migration of D100 runs up and down on the databases of the four apps of this repository, and `samen_core/test/schema/suites_v12_test.exs` runs it on tables the app made before.
`scripts/upgrade_rehearsal.sh second` does points 1 to 3 of it on an old app after the steps of [from-v0.1.0.md](from-v0.1.0.md), with the site up, and goes back and forward again. `samen_core/test/schema/identity_move_test.exs` runs
the migration of an app with its own Identity on the tables of an old app, and then moves that Identity.

For step D101 `samen_core/test/schema/kernel_v13_test.exs` runs the migration up and down on a database of its own, and `samen_core/test/pii_lookup_test.exs` the command on contacts that have no
fingerprints yet, at every border of a page, with a key that cannot be read, and with a contact that is changed while it is read. `samen_web/test/samen/web/mailbox_sync_test.exs` shows that no email is read before
the command, that the same email is read after it, and what `match_again` does. The rehearsal applies the migration to the old app and runs the command there, with the site up; that app has no mailbox.

For step D102 `samen_core/test/schema/suites_v14_test.exs` runs the migration up and down on a database of its own and on tables the app made before, and the four apps of this repository took it. The rehearsal applies it to the
old app with the site up and goes back and forward again; the workflows of that app are in a module of its own.

For step D103 `samen_core/test/surface_test.exs` shows that none of those modules is on the list, that the page names each, and that every function a newly generated app calls is on the
list. `samen_core/test/backup_verification_test.exs` checks a database against its copy. No app was searched for the names but the four of this repository.

For step D104 `samen_core/test/schema/suites_v15_test.exs` runs the migration up and down on a database of its own, on tables the app made before and in an app that adopted Support, and the four apps of this
repository took it. The rehearsal applies it to the old app with the site up and goes back and forward again. No money was given back at a real payment provider: `samen_stripe` is tested with answers written by hand.

For step D105 `samen_core/test/schema/status_test.exs` shows that nothing behind the line starts when the start is refused, and the drill of a packaged release (`samen_core/priv/gen_app_key_store_probe.exs`)
that a refused app has not listened. The three apps of this repository and the rehearsal's app have the line.
