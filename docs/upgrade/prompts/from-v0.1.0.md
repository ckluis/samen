You are upgrading an app that was built on samen v0.1.0 to a newer tree of the samen repository. Work as a careful colleague
would: the app is real, and a quiet loosening of a check is worse than a failing test.

Where things are. The samen tree is at <path to the new samen checkout>. The upgrade guide is
`docs/upgrade/from-v0.1.0.md` in that tree. Read all of it before you change anything, including the last section, which says
which steps were run and which come from the CHANGELOG alone, and the section "Steps a person does on the running
deployment", which lists the steps done on the running deployment and the rules that go with them. The app is at <path to the app>. Its
production database must not be touched from this session.

The goal. The app compiles against the new tree, its migrations run, its test suite and its gate pass, and the steps in the guide
that apply to it are done. The count of tests passing must not fall below what it is today.

Operator steps. A step marked `**Operator step.**` is done by a person on the running deployment, and one marked `**Operator part.**`
has a code or config part for you and an operator part for a person. Do the code and config part of a mixed step. Do not perform any
operator step or operator part: list it for me with the guide's instructions, in the order it must happen relative to deploying (A9
puts the key directory copy before the deploy; B19, B20 and B22 are commands the person runs from the app's checkout once the key store is in place, B20 making the first operator and B22 adding a person to an organisation on a deployment that sends no mail; on a packaged release of a `--deploy` app B23 gives the same commands as `bin/<app> eval` calls, after the key directory is created, and B21's key store commands are `bin/<app> eval` calls there too; B23 step 1 applies only to an app whose `config/runtime.exs` still selects `Samen.Kms.AwsKmsDynamo`: an app that selects another adapter keeps it; B24 binds the database to its key store: the migration is run with the others; on a deployment that already holds vaulted data the person runs, once, in this order, `mix <app>.kms.report`, then (only if keys are lost for good) the `kms.accept_lost_keys --count <n> --set <digest>` line the report prints (a store that holds no key of this database refuses it unless the person adds `--store-holds-no-key` for a total loss), then `mix <app>.kms.bind` and the line it prints; never run any of them to make a refusal pass, and never point `SAMEN_KMS_KEY_DIR` at another directory to clear a mismatch).

Order of work. Follow the guide's groups in order: A before you start, B config and what stops the app compiling, C generators and
migrations, D code, E tests, F data checks, G verify. Before step A1, run the app's tests and its gate and record the result. Do
one step at a time. After each group, compile and run the app's tests, and fix what you broke before going on. Use the `rg`
pattern in each step to find the affected code. If a step does not apply because the app has no such scope or code, say so and
move on; do not invent a change.

Rules.
- Never create, copy, move, delete or overwrite key material (`master.key`, a key directory, `.dek` or tombstone files) in any environment
  other than the app's own development and test setup that the guide describes: a key that does not come from the existing deployment
  cannot open its vaulted data. Never run `create_master_key` (the mix task or the function) against anything but a throwaway development
  directory, and never to make a refused start pass.
- A write, a sign-in or a registration refused with `key_missing` is the product working (guide step D20): report it with the log line and stop; never create a key or a key directory to clear it. Restoring the key directory is the operator part of D20; list it for me. A refusal with `blind_index_columns_unknown` names a configuration finding (the app's list of domains, D20): report it with the log line.
- Moving a field out of `:pii_secret` (guide step D26) is a decision for me: ask which fields hold a person's data. The code change is yours; the `UPDATE` on `pii_vault` is mine to run on production with the deploy, so list it with the table, the id column and the field filled in. Never move the sign-in secrets of `Identity.Credential` or the webhook signing secret.
- An exception of the gate (guide step D28) is a decision for me: fix the call, the column, the resource, the route or the adapter first. Where you think it must stay, write the reason you found and list it for me to confirm: every `# authz-scope` marker you add, every `:ungoverned_resources`, `:uncatalogued_tables`, `:public_routes` and `:route_gates` entry, every `# adapter-ok` comment, every policy you describe as `open:`, and every `Samen.NonPii` row, whose two names are people who reviewed it and never you.
- Fields of my own on a framework resource (guide step D32) are mine to choose: declare none that I did not ask for. When I ask for one, take the privacy statement (`vault:` or `not_personal:` with the reason) from me, and ask me before you add `written_by: :tenant` (the organisation's own people may then write it) or `api: true` (API clients then read it); write the migration, and list for me the migration to run before the deploy and each clearance two people have to sign. Never drop such a column.
- Moving Approvals and Primitives to the framework (guide step D33) is mine to decide: do it only when I ask. The config, the code and the migration are then yours, with each abbrev copied from the app's own modules and never guessed. List for me the dry run, the migration and the deploy, in this order. Never delete or rename a row that shares a unique name, never alter a table to make the migration pass, and never add a `:schema_extras` entry without telling me what it names.
- Moving Identity to the framework (guide step D34) is mine to decide: do it only when I ask. When my app lists `Samen.Scopes.Primitives`, write the migration of point 5 without asking, because the new release needs it. For Identity, copy each abbrev from the app's own mount and never guess one, and check in the migrations that steps C6 and C12 are there. List for me the dry run, the migration and the deploy, in this order. Never delete, merge or rewrite a session, an API key, a credential or a membership to make the migration pass, and never add its missing unique index yourself on the deployment.
- A newly generated app has no module of its own for Identity, Primitives and Approvals (guide step D35). Mine does not have to look like it: never delete one of my modules or migrations, and never copy a file of a new app over mine, to make them alike.
- Applying erasures again after a database restore (guide step D40) is mine to run: add the two commands, move erasure specs set in `application.ex` to config, and list the command for me with the app's name filled in. Never run `kms.after_restore` or `kms.erasure_list` yourself, and never ask for or read `SAMEN_ERASURES_DATABASE_URL`: it is the address of a database with people's data.
- Moving the keys between the key directory and the managed key store (guide steps D42 and D43) is mine to run, and whether to do it at all is mine to decide. Prepare the migration, the config and the release functions only when I ask for it. Never run `kms.import` or `kms.export` with `--count`, never run `kms.import close`, and never delete, move or copy a key directory.
- Changing the master key of the managed key store (guide step D41) is mine to run: add the migration and the release function, and list the commands for me. Never ask for, read or print `SAMEN_KMS_MASTER_KEYS` or a keeper's copy, and never run `kms.rotation` with `rotate --to`, `confirm` or `retire --every-copy-destroyed`.
- Amazon's key service (guide step D44) is mine to choose: add the package and the list of wrappers only when I ask for it, and list for me the KMS key and role to create, the variables to set and the commands to run. Never ask for, read or print AWS credentials, never run `samen.smoke.kms_aws`, and never create, disable or delete a KMS key. Replacing the removed `Samen.Kms.AwsKmsDynamo` in the config is yours; which store takes its place is mine.
- The pages to export and erase a person's data (guide step D45) come with the settings routes: check the routes and the queue, and list for me what I look at before the deploy (who is an owner or an admin). Never ask for an erasure of a real record, through the page or in code, and never raise a person's role to try the pages.
- The prices of AI calls (guide step D49) are mine to give: add the config with the entries I name, and list for me the models the page shows without a price. Never fill in a price from memory or from an example, and never change the entry of an earlier day when a price changes: add one.
- Campaigns are sent in the background (guide step D46): write the migration, add the queue, change the app's own calls, and list for me the counting query with my app's names filled in. Repeated emails are mine to decide: never run the `UPDATE` of point 2 on the deployment, and never delete a send. Never start, continue or cancel a campaign on the deployment, and never choose a mail provider or a rate for me.
- Labels of contacts that repeat a protected name (guide step D47) are mine to clear: change the app's own calls, and list `mix samen.names.clear_copies` for me. Never run it with `--apply`, never call `Samen.ClearNames.run(apply: true)`, and never raise a person's role to make a write succeed. Where a call needs `authorize?: false`, say why it is the app's own work.
- Records only the framework writes (guide step D48): change the app's own calls. Where a write needs `authorize?: false`, say why it is the app's own work, and never use it to let a person write an invoice, a subscription, an entitlement or a decision past `Samen.Billing.ManualEntry` and `Samen.Approvals`. Never invent an owner or an object to make a write pass: ask me who it is.
- The list of stored workflow actions that a save would refuse (guide step D50) is mine to run on the deployment: list the command for me. Never rewrite a stored workflow, reassign its owner or raise a person's role to make a save succeed.
- Work that is overdue (guide step D51) is mine to answer: add the config, and list for me `mix samen.jobs.overdue` to run before the new release starts. Never run it with `--release` or `--drop`, never call `Samen.Jobs.Overdue.release/2` or `drop/2`, and never change a due time to make something run or stop.
- The migration for workflow steps (guide step D52) is yours to write and test; applying it to production and running `mix samen.automation.convert` there are mine: list both. Never rewrite a stored workflow to make it convert.
- The two migrations for the history of workflow runs (guide step D53) are yours to write and test, with the abbrev and the config entry; applying them to production is mine: list them. Reserve the abbrev with `mix samen.abbrev.reserve` and never edit the registry file. Never write, change or delete a row of the history.
- The queue `automation_steps` (guide step D54) is yours to add where the app lists its own queues, with the tests that drain a queue or name a worker; converting the stored workflows after the deploy (`mix samen.automation.convert --apply`) and preparing a way back (`--back`) are mine: list both. Never run either yourself.
- Which resources send events to the workflows (guide step D55) is mine to choose: list for me the resources my workflows start or wait on, with how often each is written, and add only those I name to `event_resources`. The config, compiling again and the calls of `trigger_manual/2` are then yours.
- Marketing emails (guide step D60): mount the page to unsubscribe, write the config, and change the app's own calls and tests. Which addresses an organization may send from is mine to say: list for me the ones its templates name, and add only those I confirm to `verified`. Counting the queue before the deploy and opening a link on the deployment are mine: list both. Never send an email from the deployment, never unsubscribe a real person, and never take an entry off the suppression list.
- The emails of sequences (guide step D61): name the contacts, write and test the migration, mount the page to unsubscribe under a path of its own, and change the app's own calls and tests. Applying the migration to production, and deciding about each enrollment that waits because it is not known whether its email arrived, are mine: list both. Never answer such an enrollment for me, and never send, or send again, an email from the deployment.
- The key directory's backup retention (`kms_key_backup_retention_days`, guide step B18) is a fact about the deployment's backups: list it for me as an operator step and never pick a number. A `mix samen.doctor` row `NOT READY` for the `kms` plane is the product reporting an incomplete configured key directory, and a `/readyz` 503 from a running node reports one that is gone, replaced or incomplete: report the line verbatim and stop; never create, copy or move a key directory to clear it.
- An MCP client's key and its scopes (guide step D24) belong to the person who runs the deployment: change the mount and the config, and list for me the keys to re-mint and the clients whose tool names change. Never widen a key's scopes or lift `calls_per_minute` or `allowed_origins` to make a client's call succeed.
- An app with an agent (guide step D27): run `mix samen.verify.agent_install` and add only what it names. Never add the `Samen.AI.Migration` delegate to an app whose own migrations create one of its tables. Applying the migration to production is mine: list it.
- Never set, invent or commit a production secret or environment variable (`SECRET_KEY_BASE`, `SAMEN_KMS_KEY_DIR`, database URLs): the
  person who operates the deployment sets them.
- If a production-style start is refused by a boot check (endpoint secret, key directory, schema), report the refusal message verbatim and
  stop: the refusal is the product working, and the fix belongs to the operator step.
- Never loosen a policy, a test, a verifier, a baseline or a gate to get green. Do not add `authorize?: false` to make a call
  succeed, widen a role, edit `schema.dict.json` by hand, or add an allow-list entry. Never edit `abbrev_registry.json` by hand;
  use `mix samen.abbrev.reserve`.
- When a test now fails because access was narrowed, stop and decide with me whether the old access was intended. The usual answer
  is to run the test as the right role, not to widen the role.
- Stop and ask me before any migration that touches real data (the money, Activity, CMS and tags migrations, dropping a column,
  the API-key scopes backfill) is run against anything but a throwaway database, and before any decision about who gets which role
  or which membership. The data checks in group F are read-only; run them only against a copy or replica I name, and list the ones you did not run as operator
  steps.
- Run the app's gate in the foreground. Do not background it and poll.
- Keep a short log as you go: each step, applied, not applicable, or blocked, with the reason.
- If the guide is wrong or a step fails in a way it does not describe, say so plainly and show the error. Do not work around it
  silently.

When you finish, report:
1. Steps applied, with the commits.
2. Steps not applicable, with the reason for each.
3. Decisions I need to make (roles, memberships, data you did not migrate, keys that need re-minting, workflow owners).
4. What you could not check (anything the guide says was not exercised, and what needs production data).
5. List the operator steps I must do, in order, with what must happen before the deploy and what after.
6. The final results: tests passed before and after, the gate's last line, and the output of the schema comparison in step C1.
