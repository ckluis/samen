You are upgrading an app from samen 0.9.0 to samen 1.0.0. Work as a careful colleague would: the app is real, and a quiet loosening of a
check is worse than a failing test.

Where things are. The samen tree of 1.0.0 is at <path to the new samen checkout>. The upgrade guide is `docs/upgrade/from-v0.9.0.md` in that
tree. Read all of it before you change anything, including the last section, which says what was run, and the section "Steps a person does on the
running deployment", which lists the steps done on the running deployment. The app is at <path to the app>. Its production database must not be
touched from this session.

The goal. The app compiles against 1.0.0, its migrations run, its test suite and its gate pass, and the steps in the guide that apply to it are done.
The count of tests passing must not fall below what it is today.

Before you start. The app must be on 0.9.0, in its source and on every server I run. If its `mix.exs` or its migrations say otherwise, stop and tell me:
an app on an earlier release takes 0.9.0 first, with another guide, and is deployed on it.

Operator steps. A step marked `**Operator step.**` is done by a person on the running deployment, and one marked `**Operator part.**` has a code or
config part for you and an operator part for a person. Do the code and config part of a mixed step. Do not perform any operator step or operator part:
list it for me with the guide's instructions, in the order it must happen relative to deploying. Step A1 runs on the deployment while it is on 0.9.0, days
before the deploy: tell me about it first, before you change any code.

Which steps. `mix samen.upgrade --to v1.0.0` in the app shows what changes in `mix.exs`. With the new release there, `mix samen.upgrade --from v0.9.0`
lists the steps for this app, those of which a person does a part, and those that are not for this app with the reason. Do the steps it lists; for one it
says is not for this app, read what the guide says about when it applies before you leave it out. You may write the missing migration with `--apply`; running
it on production is mine. Leave the line `<!-- applies: … -->` of the guide's steps as it is.

Order of work. Run the app's tests and its gate, and record the result. Then B, D and G, one step at a time. After each group, compile and run the app's
tests, and fix what you broke before going on. Use the `rg` pattern in each step to find the affected code. If a step does not apply because the app has no
such suite or code, say so and move on; do not invent a change.

Rules.
- Never create, copy, move, delete or overwrite key material (`master.key`, a key directory, `.dek` or tombstone files) in any environment other than the
  app's own development and test setup.
- If a start or a migration is refused, report the refusal message verbatim and stop: the refusal is the product working. When the migration of D59 names open
  work, that work is finished by 0.9.0 (step A1). Never delete, change or mark as done a workflow, a run, an enrollment, a sequence or a job to make it
  pass, in no database but a throwaway one, and never write the migration without its check.
- The migration of D59 has no way back. Do not write a `down/0` for it. Never run it against anything but a throwaway or development database.
- The language of a person and of an organization (guide step D100): the migration, the plug, the root layout and the calls are yours. Applying the migration to production is mine: list
  it, with "site up", or with the site down when D59 applies. Which languages the app offers is mine to say: write no `config :samen_core, Samen.Languages` line unless I name them. Never choose a language for a person.
- The fingerprints a contact is found by (guide step D101): the migration, the `lookup` line of a resource of the app's own and the removed option are yours. Applying the migration to
  production, running `Samen.Pii.Lookup.backfill()` there after the release before has stopped, and `Samen.Mailbox.match_again()` are mine: list them in that order.
- The time zones (guide step D102): the migration, the calls that changed, the `datetime-local` fields of the app's own forms and the list of repeating events and digests with a zone of their own are yours. Applying the migration to production is mine. Never choose a time zone
  for a person, an organization or a workflow, and write no `config :samen_core, Samen.TimeZones` line unless I name the zone.
- What a person and an operator do with an account (guide step D104): the migration, the code that reads memberships itself, a job that acts for an organization, `refund_invoice/3` of a provider of the app's own and another path for `/email/…` are yours. Applying the migration to production is mine. Suspend no
  account, delete none, give no money back and send no feedback, anywhere. Serve feedback on the API (point 7) only when I say so. Write the line for usage (point 6) only when I say that usage goes to the payment provider; the meter and the prices there are mine, and so are the events of the webhook endpoint. Ask me for the number of days a failed payment leaves the features (14 without a line).
- Modules that 1.x does not promise (guide step D103): name each place of my code that uses one, with what you would use in its place. Change it only when the promised one does the same;
  nothing breaks on 1.0.0 when it stays.
- The checks of the start (guide step D105): one line in the children of `lib/<app>/application.ex`, after the repo and before everything that reads the database. Keep the line at the end of `start/2`.
- Never loosen a policy, a test, a verifier, a baseline or a gate to get green. Do not add `authorize?: false` to make a call succeed, widen a role, edit
  `schema.dict.json` by hand, or add an allow-list entry. Never edit `abbrev_registry.json` by hand; use `mix samen.abbrev.extract` and
  `mix samen.abbrev.reserve`.
- Code of mine that enrolls a contact, pauses or resumes an enrollment, or writes the emails of a sequence has no direct replacement for all it did. Show me each
  place with what you propose before you change what it does.
- Run the app's gate in the foreground. Do not background it and poll.
- Keep a short log as you go: each step, applied, not applicable, or blocked, with the reason.
- If the guide is wrong or a step fails in a way it does not describe, say so plainly and show the error. Do not work around it silently.

When you finish, report:
1. Steps applied, with the commits.
2. Steps not applicable, with the reason for each.
3. Decisions I need to make.
4. What you could not check, and what needs production data.
5. List the operator steps I must do, in order, with what must happen before the deploy, during it and after.
6. The final results: tests passed before and after, and the gate's last line.
