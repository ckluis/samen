# Upgrading from v0.1.0

<!-- upgrade: 0.1.0 to 0.9.0 -->

This guide takes an app built on samen `v0.1.0` to Samen 0.9.0, the tag `v0.9.0`; [from-v0.9.0.md](from-v0.9.0.md) goes on from there. It consolidates every upgrade note in `CHANGELOG.md`
between the two, plus what an upgrade of a generated app showed in practice (the last section says what was run), in the order
you should do the work. Read [README.md](README.md) first for how upgrading works today. To hand the work to an AI coding
agent, give it the prompt in [prompts/from-v0.1.0.md](prompts/from-v0.1.0.md); it tells the agent to read this guide in full.

How to use it.

- `mix samen.upgrade --from v0.1.0 --app <path to your app>`, run in `samen_core` of a checkout of `v0.9.0`, lists the steps for your app, with the
  line of the app each is there for, and apart from them what a person does on the running deployment. It reads files only.
- Each step says what to change, how to find the code, why, and what you see if you skip it. The CHANGELOG heading a step came
  from is in parentheses at the end. "Observed in the upgrade test" means the step comes from running the upgrade, not from a
  CHANGELOG entry.
- An app made by `mix samen.gen.app` is a copy of the templates. A template fix reaches your app only if you apply it by hand
  or compare with a freshly generated app (step A5).
- Not every step applies to every app. Skip a step whose scope or code your app does not have, and write down that you skipped it.
- Do the groups in order: A before you start, B config and what stops the app compiling, C migrations, D code, E tests,
  F data checks on production, G verify. The generators in C compile your app, so finish B first. Four steps stand out of the order: step
  D85 is done as A4, B27 comes before B13 in an app that has no sign-in, D97 comes before D96, and step D36, the rehearsal and the day itself, comes last.
- `<app>` is your OTP app name, `<App>` its module. Table and column names below use the prefixes of a generated app; yours
  are in `lib/<app>/operator.ex`, `lib/<app>/billing.ex` and `schema.dict.json`.

## Steps a person does on the running deployment

Most steps change the app's source, config or tests. Some are done on the running deployment: its environment, its key store, its
database. Each of those carries one line directly under its heading: `**Operator step.**` when a person does all of it on the
deployment, `**Operator part.**` when the source or config part is for whoever edits the app and the rest is for a person.
`**Not an operator step.**`, with its reason, marks a step that names a deployment-side term and changes only the app. The marked
steps, in order:

- **A8** Take the endpoint secret from the environment — The person sets `SECRET_KEY_BASE` in the production environment (sub-step 4); the agent changes the source and config in sub-steps 1 to 3.
- **A9** Keep the key store in a directory you configure — before you deploy this release — The person copies the key directory from the running release, places it in the durable directory (on a case-sensitive file system that supports hard links) with its owner and modes, sets the key directory in the production environment and reads a vaulted record back, in that order and before the deploy; the agent checks the boot call in `application.ex` (sub-step 7).
- **B8** Deployed apps: verify the database certificate — The person sets `DATABASE_SSL_CACERTFILE` (or `DATABASE_SSL_VERIFY`) in the production environment; the agent changes `config/runtime.exs`.
- **B10** One instance per database — The person runs one instance per database on the deployment (on Fly, `fly deploy --ha=false` and `fly scale count 1`); the agent removes `dns_cluster` and `libcluster` from the source.
- **B15** An identity provider's unverified email holds no address — The person decides which identity provider is a directory the operator controls, whose addresses are the operator's own; the agent sets `trust_email: true` on that provider's entry in the app's OIDC config and wires the three resources named below where the app builds its own confirm or reset options.
- **B16** Real mail in production (Postmark), or none — The person chooses the mail case and sets its variables in the production environment before the deploy, together with `PHX_HOST` (the public hostname, the base of every mail link): `POSTMARK_SERVER_TOKEN` (the Postmark server token) and `MAIL_FROM` (the address mail is sent from; create its sender signature, or verify its domain, in Postmark), or `MAIL_PROVIDER=none` to run without mail; the agent adds the dependency and the runtime config below.
- **B18** Declare how long the key directory's backups are kept — The person reads the retention of the deployment's backups of the key directory (A9 step 9) from the backup schedule and tells the agent the number; the agent adds the setting to the app's production config.
- **B19** An account without a mail service, and a demo account — The agent adds the three mix tasks and the `setup` alias to the app; the person runs the commands on the deployment (creating an account, setting a password) and, for a deployment that sends no mail, sets `config :samen_core, :mail_declared_none, true` (a generated app sets it with `MAIL_PROVIDER=none`, step B16).
- **B20** The person who runs the deployment can sign in to the operator console — The agent changes the authority function, the config and the router; the person runs `mix <app>.operator.create <email>` once on the deployment.
- **B21** When a key is gone for good: record it, finish the erasure — The agent adds the three key store mix tasks to the app (and, on a `--deploy` app, the three `<App>.Release` functions); the person runs them on the deployment only when keys are lost for good (`mix <app>.kms.report` or `bin/<app> eval '<App>.Release.kms_report([])'`, then the `kms.accept_lost_keys --count <n> --set <digest>` line it prints), and the person runs the index migration of sub-step 2 in a quiet window.
- **B22** A teammate joins by a mailed invitation, or by a server command when there is no mail — The agent adds the task file and the three identity resources to the app's own invitation calls; the person runs `mix <app>.member.add` on a deployment that sends no mail, and on no other.
- **B23** The first operator and the first account on a packaged release — The agent changes `config/runtime.exs` and `lib/<app>/release.ex`; the person sets `SAMEN_KMS_KEY_DIR`, creates the key once and runs one `bin/<app> eval` command for the operator and one for each account.
- **B24** The database and its key store belong together — The agent adds the migration, the `kms.bind` task and (on a `--deploy` app) `Release.kms_bind/1`; the person applies the migration with the others, restarts the app and, on a deployment that already holds vaulted data, runs `mix <app>.kms.bind` (the dry run) and then the line it prints, once, after recording any lost key (`kms.report`, `kms.accept_lost_keys`).
- **B25** The app has a record screen: `/records` — The agent edits the router and the authored resource and writes the index migration in development; the person runs that migration against production data, planned with part F, as in step C5.
- **B27** An app without sign-in: mount it, and give the people it has a password — The agent adds the routes and the config; the person gives each user a sign-in on the deployment, after the new release has started: a dry run, then the same line with `--apply`.
- **C4** Reveal requests — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **C5** Tenant keyset indexes — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **C6** Unique token digests — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **C7** API-key scopes — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **C8** Migrate and re-baseline — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **C11** The kernel schema delegate (every generated app) — The person runs sub-steps 3 to 7 against the production database (the dry run, the grant report, the review of active reveal grants, `mix ecto.migrate` and the new database role); the agent writes the migration and the boot check (sub-steps 1 and 2).
- **C12** Auth-token timestamp precision (Identity) — The agent writes and tests the migration in development; the person runs it against production data, planned with part F.
- **D20** A missing vault subject key or the blind-index key is refused, never replaced — The person restores the key directory the data was written with and restarts the app when a write answers `key_missing`; the agent handles the new error answers in the app's own code.
- **D24** The MCP tools come from your JSON:API — The person lists the keys that MCP clients use on the running deployment, gives each one scopes that cover what its client reads (a re-mint, as in F3), and tells the owners of those clients the new tool names; the agent changes the mount and the config.
- **D26** A subject export names what it leaves out, and a sensitive business field can be exported — The agent edits the resource and the code that reads the export; the person runs the one `UPDATE` of point 4 on the production database with the deploy that carries point 2, after the release before has stopped, only for a field that is moved.
- **D27** An app with an agent has everything the agent runs on — The agent writes the config and the migration in development and runs the verifier; the person applies the migration to the production database with the deploy.
- **D32** Fields of your own on a framework resource — The agent declares the fields and writes the migration; for each release that adds one, the person applies the migration to the production database before the deploy, and two people sign the clearance of a clear text or date field.
- **D33** Approvals and Primitives in the framework — The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists (duplicates, an index on a large table), and applies the migration before the new release starts.
- **D34** Identity in the framework, and the status of a new file — The agent changes the config and the code and writes the migration; the person makes sure that steps C6 and C12 ran on the production database, runs the read-only dry run against it, and applies the migration before the new release starts.
- **D36** Rehearse on a copy, then the day of the upgrade — The agent prepares the two releases and the list of commands with the app's names filled in; the person rehearses the day on a copy of the database and of the key directory, then does it on the deployment, and decides there between going on and the way back.
- **D40** After a database restore, apply the erasures made since the backup — The agent adds the two commands and moves erasure specs into config where step 2 applies; the person runs `kms.after_restore` after every database restore, before the app serves people again.
- **D41** The managed key store: changing its master key — The agent adds the migration and, on a `--deploy` app, the release function; the person makes the new master key, sets it in two deploys and runs the commands, and two people each keep a copy and confirm it.
- **D42** Move from the key directory to the managed key store — The agent adds the migration, the config and, on a `--deploy` app, the release functions; the person stops the app, runs the import, destroys the key directory and closes the import.
- **D43** The way back to the key directory, and closing the import — The person stops the app, runs the way back and deploys the release for the key directory; the agent changes the config.
- **D44** Amazon's key service, and an app that names `Samen.Kms.AwsKmsDynamo` — The agent changes the config and, when you want Amazon, adds the package; the person creates the KMS key and its role, sets the environment and runs the rotation.
- **D45** The settings have pages to export and erase a person's data — The agent checks the routes and the queues; before the deploy the person looks at who is an owner or an admin of each organisation, because they can erase data for good from then on, and declares how long backups are kept (step B18).
- **D46** A campaign is sent in the background — The agent writes the migration, changes the app's own calls and adds the queue; before the deploy the person runs the counting query on the running deployment, decides about repeated emails, and checks the mail provider and the rate.
- **D47** Who writes the framework's records, and names in plain labels — The agent changes the app's own calls; the person runs the counting command on the running deployment, decides, and runs it with `--apply` after a backup.
- **D49** The agent-health page shows what the AI calls cost — The agent adds the price list and the config; the person gives the prices the provider charges and, on the running deployment, compares the shown cost with the provider's bill.
- **D50** Workflows: who writes them, and what is checked when one is saved — The agent edits the app's own code; the person runs the read-only list of step 3 on the running deployment and passes it to the workflows' authors.
- **D51** Timers run by themselves, and what is overdue waits for you — The person counts what is due and held before the new release starts, and releases or drops the held rows afterwards; the agent edits the config.
- **D52** Workflows get columns for steps — The agent writes and tests the migration in development; the person applies it to the production database before the new release starts, and runs the read-only dry run of step 3.
- **D53** Workflow runs get a history — The agent reserves the abbrev, edits the domain and the config, and writes and tests the migration in development; the person applies it to the production database before the new release starts.
- **D54** Workflows run as steps, on a queue of their own — The agent edits the queue configuration and the tests; the person converts the stored workflows after the deploy and, for a way back, runs `--back` first.
- **D55** Workflows that start or wait on a change of a record — The person chooses which resources send events; the agent writes the list into the config, compiles the app again and changes the calls of step 4.
- **D57** Workflows in an app that has none — The agent runs the generator and tests the migration in development; the person decides whether the app gets workflows and applies the migration to the production database before the new release starts.
- **D58** An escalation in a workflow is a wait and a notice — The agent reviews code that builds workflows; the person reads the list the dry run prints, converts, and tells the authors what changes.
- **D60** Marketing emails: a link to unsubscribe, verified senders, one way to send — The agent mounts the route, writes the config and changes the calls and tests; the person has the senders verified with the mail provider and says which organization uses which, lets the queue run empty before the new release starts, and opens a link on the running deployment.
- **D61** Emails of a sequence: sent at most once, to a contact, with a link to unsubscribe — The agent writes the migration, names the contacts, mounts the route and changes the calls and tests; the person applies the migration to the production database before the new release starts, and afterwards decides about the enrollments that wait.
- **D62** Sequences become workflows — The agent writes the migration, adds the queue and changes the calls and tests; the person applies the migration to the production database before the new release starts, and converts the sequences when no server runs the earlier release any more.
- **D63** Datasets for evals of AI features — The agent writes the migration, and the evals the person wants; the person applies the migration to the production database with the deploy, and starts and pays for every live run.
- **D65** A sequence takes contacts while it is active, and closing a conversation is recorded — The agent changes the code and the tests; the person looks at the sequences that are in use and sets their status before the new release starts.
- **D80** What an organisation pays you stands in your own book — The agent wires the checkout, changes the app's access checks and adds the release function; the person stops the app, reads the dry run on the production database and runs it with `--apply`.
- **D81** Billing and Support in the framework, once — The agent changes the config, the code and the raw SQL that names the operator's tables, and writes the migration; the person decides whether the app does this step, and applies the migration in step D82.
- **D82** The day Billing and Support become one — The person runs the read-only dry run against the production database, settles what it lists, stops the app, takes a backup, applies the migration and starts the new release.
- **D83** What the scopes of API keys open — The person runs this read-only command against the production database after step D82, and decides which clients get a new key.
- **D87** The image is built from the app alone — The person builds the image, on a machine with git access to the repository of Samen, deploys it and signs in; the way back is the image before.
- **D90** Tasks, events, documents, tags, locations, analytics and saved views in the framework — The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.
- **D91** Contacts and deals, vendors and leads, campaigns, sequences and mailboxes in the framework — The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.
- **D92** Workflows, conversations and content in the framework — The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.
- **D96** Switch a suite off, and on again — The person decides which suites the app does not use, reads the plan against the production database, changes the config line, restarts the app, and releases what was held once a suite is on again.
- **D98** Version 9 of the schema: addresses that are written to no more, and tokens written to the prompt cache — The agent writes the migration; the person applies it before the new release starts and, in an app with Marketing or Outreach, runs the backfill once in the running app.
- **D99** Much data: indexes, and columns that hold large amounts — The agent writes the migration and changes the calls named below; the person reads the dry run against the production database, prepares the large tables first when it names some, and applies the migration before the new release starts.
- **F1** Users with no active membership — The person runs this read-only query on a copy or replica of the production database and decides what happens to each user it lists.
- **F2** More than one membership for one user in one org — The person runs this read-only query on a copy or replica of the production database and keeps one membership row per user per organisation.
- **F3** API keys — The person runs these read-only queries on a copy or replica of the production database and re-mints the keys they list.
- **F4** Duplicate token digests — The person runs this read-only query on a copy or replica of the production database and resolves any duplicate digest before C6 runs there.
- **F5** Workflow and agent owners — The person lists these workflows and agent runs on a copy or replica of the production database and reassigns their owners.
- **F6** Organisation slugs — The person runs these read-only queries on a copy or replica of the production database, reviews the colliding slugs and the accounts that name a tenant, and rewrites text references to ids.
- **F7** Invitations, calendar events, legacy vault cells and tickets — The person runs these read-only checks on a copy or replica of the production database and reviews what they list.
- **F8** After the migrations — The person runs these checks on the production database after the migrations have run there and reads the backfill output.

Standing rules for whoever performs an upgrade, a person or an agent:

- Key material (`master.key`, the key directory and its contents) is only ever copied or restored from the existing deployment or its
  backup. A key is created only for a new deployment with no vaulted data, or in the app's own development and test setup.
- Production secrets and environment variables (`SECRET_KEY_BASE`, `SAMEN_KMS_KEY_DIR`, the database URLs) are set by the person who
  operates the deployment.
- The order "copy the key directory before deploying" is part of step A9.
- `bin/<app> rpc` and `bin/<app> remote` reach a running release that has a node name. A release has one unless `rel/env.sh.eex` or the environment says `RELEASE_DISTRIBUTION=none`. For the lines of this guide that run in the
  new release, build it with `export RELEASE_DISTRIBUTION=name` and `export RELEASE_NODE="<app>@127.0.0.1"` in `rel/env.sh.eex`, as a generated `--deploy` app has them, and keep the ports of Erlang's distribution closed to the
  outside. Step A9 says what to do with a running release that has no name.
- A production start that a boot check refuses is resolved by the operator step the message names; the refusal is the check doing
  its work.

## A. Before you start

### A1. Start from a clean, green tree

<!-- applies: every -->

Create a branch and commit everything. Run your tests and your gate. For a generated app the gate is
`MIX_ENV=test bash ci.sh` and it ends with `<app> CI gate: ALL PASSED`. Write down: the number of tests passed, the number of
files in `priv/repo/migrations`, and the databases you will migrate.

Why: when something fails later you need to know it was green before. If skipped: you cannot tell an upgrade failure from an
old one. (Observed in the upgrade test.)

### A2. Check the toolchain and dependency pins

<!-- applies: every -->

Elixir `>= 1.20.4` and OTP `29.1.1`. In `mix.exs` set `elixir: ">= 1.20.4"` and Bandit `{:bandit, "~> 1.14 and >= 1.14.1"}`. The current
pins are Ash `3.43.0`, AshPostgres `2.16.1` and AshOban `0.10.2`: the versions this release is tested with, which are in the lock files of samen. Its `mix.exs` files declare ranges from
there on, so you can take a security fix of Ash without a new release of samen. A newer version than the tested one is for your own tests to judge.

A `--deploy` app's `Dockerfile` names the toolchain too: take the `BUILDER_IMAGE` and `RUNNER_IMAGE` lines, pinned by digest, and the
stages that use them from a freshly generated app's `Dockerfile`.

Find it: `rg -n 'elixir:|:ash\b|ash_postgres|ash_oban|bandit' mix.exs`

Why: a lower toolchain does not compile the framework. If skipped: `mix deps.get` or the compile of `samen_core` fails on the
version requirement. (CHANGELOG: "Host action required (existing hosts and generated apps)", item 6)

### A3. Point your samen dependency at the new tree

<!-- applies: every -->

A generated app depends on samen by path (`{:samen_core, path: "../samen_core"}` and `{:samen_web, path: "../samen_web"}`).
Take the checkout those paths point at to the release (`git fetch --tags`, then `git checkout v0.9.0`), or make a second checkout and change the paths,
then run `mix deps.get`. An app that takes samen by its git tag instead of a path does that at the end, in step D86.
An app whose own repository holds a copy of Samen that it changed goes by the part "An app that holds a changed copy of Samen" below.

Find it: `rg -n 'samen_core|samen_web' mix.exs`

Why: this is the upgrade; nothing else changes the framework code your app runs. If skipped: you are still on the old framework
and no later step applies. (Observed in the upgrade test: `mix deps.get` alone moved the pins; no `mix deps.update` was needed.)

#### An app that holds a changed copy of Samen

For an app whose repository has `samen_core` and `samen_web` in it, with changes or files of the app in them. A checkout of the release would
replace them. Ask first what is yours, in a checkout of Samen 1.0.0 or later with its whole history and its tags (the script of 0.9.0 does not know `--to`):

    scripts/vendor_report <the directory of your app that holds samen_core> --to v0.9.0

It writes nothing, and names the commit of Samen the copy came from ("is closest to …"). Then read three of its lists. WHERE counts the files Samen
never had, by directory. CHANGED has the files of Samen with a text of yours. BOTH SIDES has those that the release changed as well.

There are two ways, and an app may take the first now and the second later.

| | Merge the release into the copy | Move your code into the app, and take the release as it is |
|---|---|---|
| Choose it when | CHANGED is long, or the upgrade cannot wait for a move | your code is in directories and files of its own, and for each file in CHANGED you know which of the three answers of step D86 it gets |
| The work | each file in BOTH SIDES that does not join by itself, now and at every later release | the move, once; a later release is another tag |
| Afterwards | the app stays on the path. You keep the tests of `samen_core` and `samen_web` green, too | the app can take the tag (steps D86 and D87) |

**Merge the release into the copy.** The repository of the app and that of Samen usually share no commit, so git has to be told where the copy came from. In
a clone of the app with its whole history, on a clean tree:

    git remote add samen https://github.com/ckluis/samen.git
    git fetch --no-tags samen tag v0.9.0
    git switch -c samen-0.9.0
    git merge-base HEAD v0.9.0

If the last line prints a commit, the two share a history: go on with the merge. If it prints nothing, name the commit of the report as the parent of the app's first
commit, on this clone only. `git rev-list --max-parents=0 HEAD` prints the first commit; of several, take any one:

    git replace --graft <first commit of the app> <the commit the report names>
    git merge-base HEAD v0.9.0          # prints the commit the report names

Then merge. With the copy in a directory of the app, such as `vendor/samen`, add `-X subtree=vendor/samen`:

    git merge --no-commit v0.9.0

1. Settle what git could not join, one file at a time: keep what the app needs, on the text of the release. A change that the release has made in its own way goes. Do not take one side for
   all of them.
2. `samen_core/priv/abbrev_registry.json` and the lock files: take those of the release (`git checkout --theirs <file>`). Your abbrevs go into a file of the app in step A4, which then reads the registry as it was before the
   merge: `git show main:samen_core/priv/abbrev_registry.json > /tmp/registry-before.json`, with the name of the branch you came from.
3. A copy that has only some of the directories of Samen gets new files of the others. `git status -s` shows them: remove them.
4. Commit the merge, and take the mark off: `git replace -d <first commit of the app>`. The merge commit now joins the two histories, so the next release merges without it. Your repository has the history of Samen from here on.
5. `mix deps.get`, and go on with step A4. Run the tests of `samen_core` and `samen_web` in the copy as well: they are the check of your changes there.

**Move your code into the app.** What an app adds to Samen it can have in its own tree. A module there is named `<App>.…`, never `Samen.…`.

| In the copy | In the app | Where it is described |
|---|---|---|
| a scope or suite: a mount macro and a blueprint | the same files as `<App>.Scopes.…` below `lib/<app>/scopes/`, used by a domain of the app. The blueprint does not say `framework: true` | [scope-authoring.md](../guides/scope-authoring.md), "A scope of one app" |
| a domain with its resources | a domain of the app, in `config :<app>, :ash_domains` and in `config :samen_core, :host_domains`. `mix samen.gen.scope` and `mix samen.gen.resource` write new ones | [generators.md](../guides/generators.md) |
| migrations, tests | `priv/repo/migrations` and `test` of the app. `Samen.RedPath`, `Samen.MaskingCase`, `Samen.Factory` and `Samen.TestSandbox` come with `samen_core` | [scope-authoring.md](../guides/scope-authoring.md), sections 8 and 9 |
| rows in the registry of abbrevs | the registry of the app | step D85 |
| a field on a resource of the framework | a field of the operator's own, `x_…` | step D32 |
| tables a suite of the framework has now | the suite, with the map of names: the tables, the abbrevs and the rows stay | steps D81 and D90 to D92, and [ADR-058](../adr/ADR-058-framework-suites-and-names.md) |
| a page, or a route macro in `Samen.Web.Router` | a LiveView on the parts of `Samen.UI`, in a `live_session` of the app's router; a macro in a module of the app when several routers use it | [cookbook.md](../guides/cookbook.md), recipes 7 and 10; steps D2, D3 and D97 |
| an entry in the menu | the label `host_nav_extra` of the mounts: one group, on every page that has the menu | `Samen.UI.Nav.host_nav_extra/1` |
| texts on a page of the app | a Gettext backend of the app, and `mix samen.verify.text` in its gate | [gate-failures.md](../guides/gate-failures.md) |
| another word in a text of the framework | the app's own backend, as `words:` of `config :samen_core, Samen.Languages` | `Samen.Languages.Backend` |
| an action for workflows, a tool or an agent | a module with the behaviour `Samen.Automation.Action`, listed as `extra:` of `config :samen_core, Samen.Automation.Action`; `mix samen.gen.agent` | the documentation of the behaviour, [generators.md](../guides/generators.md), step D97 |
| a kind of personal data | a `vault` in the resource that has it | [vault-class-extension.md](../guides/vault-class-extension.md) |
| an adapter for mail, mailboxes or enrichment | a module of the app with the behaviour, named in the config | [byo-esp.md](../guides/byo-esp.md), [mailbox-seam.md](../guides/mailbox-seam.md), [enrichment-seam.md](../guides/enrichment-seam.md) |
| a check of the gate | a mix task of the app that ends with `Samen.Verifier.halt_if_violations/2`, in its `ci.sh` | [gate-failures.md](../guides/gate-failures.md) |

1. Move first, with the app still on its copy, and upgrade after. A test that goes red then says which of the two did it. Take one directory of WHERE at a time, and run your tests after each.
2. Files of Samen that you changed get one of the three answers of step D86, "Settle the list".
3. A resource that a mount macro makes has the name of your domain (`<App>.Yard.Dock`), so moving the macro changes nothing in the database. A resource that is itself named `Samen.…` gets
   another module name. Its table and its abbrev stay. Do these with step A4, when the release has taken the place of the copy:
   - leave its old name out of `--owner` in step D85, and reserve the abbrev for the new one: `mix samen.abbrev.reserve --owner <App>.Yard.Dock --abbrev <its abbrev> --carried-over`;
   - write the new name in the old migrations that call `catalog_sync` for it, so that a fresh database can be built;
   - add a migration that renames it in the catalog:

         execute("UPDATE tam_table SET tam_resource = 'MyApp.Yard.Dock' WHERE tam_resource = 'Samen.Yard.Dock'")

     The name of a resource also stands in rows of the search index, of workflows, of embeddings and of approvals, when it is used there. Section 5 of [ADR-058](../adr/ADR-058-framework-suites-and-names.md) says which columns: rename it in
     the same migration.
4. When the report lists nothing under ADDED, CHANGED and REMOVED, take the checkout to the release as above, or do step D86.

**Check.** After a merge, `scripts/vendor_report <the directory> --base v0.9.0`, from the same checkout, lists what is still yours. After a move it ends with
"the copy can become the tag". In both, step A4 finds a row for each table of yours.

### A4. Give your app its own abbrev registry

<!-- applies: every -->

Do step D85 now: it writes your app's abbrevs into a file of the app and names that file in the config. It works before anything
compiles, and the steps after this one reserve new abbrevs in that file.

Why: every resource checks its abbrev against a registry at compile time, and the new tree's registry does not have your rows. If
skipped: compile fails with `abbrev "<abc>" for <Module> is not in the abbrev registry`. (Observed in the upgrade test.)

### A5. Generate a reference app in a scratch directory

<!-- applies: every -->

From the new samen tree, generate an app with the same module, prefix, abbrev and flags as yours into a scratch directory,
without reserving abbrevs and without compiling:

    cd <new samen tree>/samen_core
    mix samen.gen.app --module <App> --prefix <pp> --abbrev <abc> --web --api --no-reserve-abbrevs --no-compile --target <scratch dir>

Add `--deploy` if your app was generated with it. Keep the reference app. Later steps say "compare with the reference app": `diff -r` it against your app, ignoring `_build`, `deps` and
`priv/dev_keystore`. `--no-compile` is needed: without it the generator compiles the new app, and the compile fails because
its abbrevs are not reserved.

The reference app has no module of its own for people, billing, support, notifications and files: its files name the framework's
`Samen.Scopes.Identity`, `Samen.Scopes.Billing`, `Samen.Scopes.Support` and `Samen.Scopes.Primitives` (step D35). When you copy a file or a line
from it, write the module your app has in that place, such as `<App>.Operator` for `Samen.Scopes.Identity`. Once your app lists the framework's
domain (steps D33, D34 and D82), both names mean the same.

Why: the CHANGELOG says a template fix reaches an older app only if you re-generate and diff or apply it by hand. If skipped:
you find every template change by reading the CHANGELOG alone. (CHANGELOG: "Host action required (existing hosts and generated
apps)"; observed in the upgrade test for the flags.)

### A6. Raise the dependency pins that carry security fixes, then audit

<!-- applies: every -->

Set Ash to `{:ash, "~> 3.43"}` and AshPostgres to `{:ash_postgres, "~> 2.16 and >= 2.16.1"}` in your `mix.exs`, AshJsonApi, if you name it, to
`{:ash_json_api, "~> 1.9"}`, and
`stream_data`, if you name it, to `{:stream_data, "~> 1.3"}`. If you list these packages directly, raise their floors, keeping your existing range
and adding the floor (a generated app of this tree has them): `{:phoenix, "~> 1.7 and >= 1.8.18"}`,
`{:phoenix_live_view, "~> 1.0 and >= 1.2.17"}`, `{:phoenix_html, "~> 4.1 and >= 4.4.0"}`, `{:bandit, "~> 1.14 and >= 1.14.1"}`,
`{:hpax, "~> 1.0 and >= 1.1.1"}`, `{:mint, "~> 1.0 and >= 1.12.0"}`, `{:plug, "~> 1.18 and >= 1.21.0"}`, `{:assent, "~> 0.3 and >= 0.3.2"}` and, if you use it, `{:ash_phoenix, "~> 2.3 and >= 2.3.27"}`. `samen_core` carries the
floors for `ash_sql`, `db_connection`, `plug_crypto`, `ecto`, `decimal` (`>= 3.2.1`), `ymlr`, `yaml_elixir` and `postgrex` (`~> 0.23.1`), so your lock moves with it. Then move the lock. A
headless app (no web layer) locks fewer packages than a web or API app, so the command differs:

    # headless app
    mix deps.unlock ash ash_postgres ash_sql ash_json_api spark
    mix deps.get
    mix deps.update ash ash_postgres ash_sql spark yaml_elixir db_connection plug phoenix_html decimal postgrex
    mix hex.audit

    # app with the web layer (with or without the API)
    mix deps.unlock ash ash_postgres ash_sql ash_json_api spark
    mix deps.get
    mix deps.update ash ash_postgres ash_sql ash_json_api spark yaml_elixir db_connection plug phoenix_html phoenix phoenix_live_view assent bandit decimal hpax mint postgrex ash_phoenix
    mix hex.audit

The first command lets go of the locked versions that no longer fit; without it `mix deps.get` stops with `the lock is incompatible`. It only warns about a
package your app does not lock. `mix hex.audit` must print `No retired or security advisory packages found`. `mix deps.update` refuses a package your app does not
lock ("Unknown dependency"), so leave out any name it reports. Run `mix hex.audit` with Hex 2.6.0 or later (`mix local.hex --force`):
from 2.6.0 it fails when a registry entry cannot be fetched, so a passing audit always rests on fresh registry data. The releases Samen
itself locks: `ash` 3.43.0, `ash_postgres` 2.16.1, `ash_sql` 0.9.3, `ash_json_api` 1.9.0, `spark` 2.7.12, `yaml_elixir` 2.13.1, `db_connection` 2.10.3, `plug` 1.21.0, `postgrex` 0.23.1, `ash_phoenix` 2.3.27, `phoenix` 1.8.19, `phoenix_html` 4.4.0,
`phoenix_live_view` 1.2.17, `assent` 0.3.2, `bandit` 1.16.0, `decimal` 3.2.1, `hpax` 1.1.1, `mint` 1.12.0. Keep `mix hex.audit` in your own gate: its result changes when a new
advisory is published, not only when your lock changes.

Find it: `grep -nE ':ash\b|:phoenix\b|:phoenix_live_view|:phoenix_html|:bandit|:plug\b|:assent' mix.exs`

Why: Ash below 3.43.0 (EEF-CVE-2026-133554, EEF-CVE-2026-140865, EEF-CVE-2026-147603, EEF-CVE-2026-147785, EEF-CVE-2026-154312, EEF-CVE-2026-155842) and below 3.42.1 (EEF-CVE-2026-137151, EEF-CVE-2026-141257, EEF-CVE-2026-124283, EEF-CVE-2026-120299, EEF-CVE-2026-126333, EEF-CVE-2026-135701, EEF-CVE-2026-137159,
EEF-CVE-2026-137446, EEF-CVE-2026-140867, EEF-CVE-2026-141127, EEF-CVE-2026-118894), `ash_json_api` below 1.9.0 (EEF-CVE-2026-154051), `ash_sql` 0.8.3 to 0.8.5 (retired) and below 0.9.1 (EEF-CVE-2026-128360), `yaml_elixir` below 2.13.0
(EEF-CVE-2026-140436), `db_connection` below 2.10.3
(EEF-CVE-2026-133555), `plug` below 1.21.0 (EEF-CVE-2026-120287, EEF-CVE-2026-155471), `phoenix` below 1.8.18 (EEF-CVE-2026-129344,
EEF-CVE-2026-128361, EEF-CVE-2026-121807), `phoenix_html` below 4.4.0 (EEF-CVE-2026-117645), `phoenix_live_view` below 1.2.17 (EEF-CVE-2026-147458, EEF-CVE-2026-126334, EEF-CVE-2026-144442),
`assent` below 0.3.2 (EEF-CVE-2026-117656), `bandit` below 1.14.1 (EEF-CVE-2026-116078), `decimal` below 3.2.1 (EEF-CVE-2026-137152),
`hpax` below 1.1.1 (EEF-CVE-2026-144493, EEF-CVE-2026-139970, EEF-CVE-2026-129527), `postgrex` below 0.23.1 (CVE-2026-151446; 0.23.0 is retired for security), `ash_phoenix` below 2.3.27 (EEF-CVE-2026-149224) and `mint` below 1.12.0 (EEF-CVE-2026-144982,
EEF-CVE-2026-144881, EEF-CVE-2026-143856, EEF-CVE-2026-142018, EEF-CVE-2026-140329, EEF-CVE-2026-134902) have published advisories.
If skipped: `mix hex.audit` in your app reports them, and nothing else does.

Ash 3.43 encrypts the page cursors of the API with the secret in `:keyset_signing_secret` (A7). A test of your app that compares two reads of a record with
`==` compares the fields instead: a read puts the cursor in the record's metadata, and an encrypted one differs each time.

Tested: the commands above were run in apps generated with `--headless`, with `--web --no-api`, with `--web --api` and with
`--deploy` (the shapes differ in their dependencies, not in how the commands behave: `--web`, `--api` and `--web --api` generate the same
app), each from a lock that held the older releases or a fresh one; `mix hex.audit` printed the line above in each.

### A7. Set the keyset signing secret

**Not an operator step.** The agent edits the config; the production value of `SECRET_KEY_BASE` is set by the person in step A8.

<!-- applies: every -->

With `config :ash, :keyset_signing_secret` set, Ash signs keyset cursors (`page[after]` and `page[before]` on every read with
keyset pagination, which includes the JSON:API index routes) and refuses a cursor that was changed after it was issued. What Samen does:
`config/dev.exs` and `config/test.exs` carry a fixed development value; a web app takes its value in production from the
deployment's `SECRET_KEY_BASE` (in `config/runtime.exs`, step A8); a headless app has no `runtime.exs` and its production cursors are
not signed. For your app:

    # config/dev.exs and config/test.exs
    config :ash, keyset_signing_secret: "<your app>_local_dogfood_keyset_signing_secret_at_least_32_bytes"

    # config/runtime.exs, in the prod block, after secret_key_base is read
    config :ash,
      keyset_signing_secret: :crypto.mac(:hmac, :sha256, secret_key_base, "ash keyset signing")

Which generated apps get what: every generated app has the dev and test setting. Every web app (with or without `--deploy`) has a
`config/runtime.exs` and signs cursors in production; a headless app runs production without a key and issues unsigned cursors.
Never put the setting in `config/config.exs` or `config/prod.exs`: production
builds read both, and a value kept in the repository is not a secret. Cursors issued before you set the key stop working: a client that
holds one gets a client error (4xx) and restarts paging from the first page. Rotating `SECRET_KEY_BASE` has the same effect on cursors
in flight.

Find it: `grep -rn 'keyset_signing_secret' config/`

Why: the Ash upgrade in A6 closes EEF-CVE-2026-124283; the key additionally makes Ash refuse a changed cursor. If skipped: cursors keep
working, unsigned.

### A8. Take the endpoint secret from the environment

**Operator part.** The person sets `SECRET_KEY_BASE` in the production environment (sub-step 4); the agent changes the source and config in sub-steps 1 to 3.

<!-- applies: `secret_key_base|SECRET_KEY_BASE` in config -->

A production build takes its endpoint secret (`secret_key_base`, which keys the session cookie, LiveView tokens and the remember-me
cookie) from the environment, `SECRET_KEY_BASE`, and refuses to start without one; development and test carry fixed local values.
For a web app (with or without `--deploy`):

1. The endpoint's `secret_key_base` belongs in `config/dev.exs` and `config/test.exs` (any fixed development string of at least
   64 bytes); `config/config.exs` and `config/prod.exs` set none. Do this for each endpoint of your app. The `live_view`
   `signing_salt` and the session salts stay in `config/config.exs` and in the endpoint: salts only separate one use of the
   secret from another.
2. Give the app a `config/runtime.exs` with a prod block that requires the variable (an app generated with `--deploy` has it; add the
   endpoint line there for each endpoint if it is missing). The block is the one a freshly generated app has: the `fetch_secret!` reader from the
   generated file, and

       if config_env() == :prod do
         secret_key_base = fetch_secret!.("SECRET_KEY_BASE", "Generate one with `mix phx.gen.secret` (a >=64-byte random string).")

         config :ash,
           keyset_signing_secret: :crypto.mac(:hmac, :sha256, secret_key_base, "ash keyset signing")

         config :<app>, <App>Web.Endpoint, secret_key_base: secret_key_base
       end

   If you did A7 by hand, this block replaces its `keyset_signing_secret` line.
3. Check that `lib/<app>/application.ex` calls `Samen.Web.TenantGate.assert_prod_armed!(:<app>)` first in `start/2` (generated apps and
   the reference hosts do). That call checks each endpoint configured under your app: a production start whose secret is missing,
   blank, shorter than 64 bytes or one of the generator's local values stops with a message naming `SECRET_KEY_BASE`. An endpoint
   configured under another application is covered by calling the guard for that application too.
4. Set `SECRET_KEY_BASE` in the production environment (`mix phx.gen.secret` makes one; on Fly, `fly secrets set SECRET_KEY_BASE=...`).

Sessions issued before the change end and users sign in again. Keyset cursors issued before it stop working too (their key derives
from the secret): a client restarts paging from the first page.

Find it: `grep -rn 'secret_key_base' config/`

Why: production sessions and tokens are keyed on a value only the deployment holds. If skipped: the start check in sub-step 3
stops a production start and names the variable.

### A9. Keep the key store in a directory you configure — before you deploy this release

**Operator part.** The person copies the key directory from the running release, places it in the durable directory (on a case-sensitive file system that supports hard links) with its owner and modes, sets the key directory in the production environment and reads a vaulted record back, in that order and before the deploy; the agent checks the boot call in `application.ex` (sub-step 7).

<!-- applies: no `DatabaseBacked` in config -->

A production build keeps its master key in a directory you configure, and refuses to start without it. The directory holds
`master.key` (32 bytes), `subjects/<id>.dek` (the wrapped data keys) and `subjects/<id>.tombstone` (one per erased subject). This step
applies to an app whose keystore is `Samen.Kms.FileBacked`, which is every app that does not select another adapter.

Take the first copy while the release is running: a stopped container or service may no longer hold the directory. The copies have
fixed names below, and every command after step 3 uses `keys-final`. `<source>` is the directory the running release uses. Each copy
goes into a path that does not exist yet, so a copy never writes over an earlier one.

A release that runs with `RELEASE_DISTRIBUTION=none` does not answer `rpc`. Do not restart it to give it a name: a restart may lose the directory. Run the same expression with `eval`, which starts a second, short-lived Erlang beside
it: `bin/<app> eval 'Application.load(:samen_core); IO.puts(Samen.Kms.FileBacked.key_dir())'`, and the `File.cp_r!` lines alike. It has to run where the release runs, as its user and with its environment: in a
container with `docker exec`. Check that `master.key` and `subjects/` are in the directory it prints. A service with a private temp directory shows them only from inside: copy them from the host's path to that directory.

1. **Find the directory, with the release running.** `bin/<app> rpc 'IO.puts(Samen.Kms.FileBacked.key_dir())'`. Check that
   `master.key` is there and is 32 bytes. A service with a private temp directory (for example a systemd unit with `PrivateTmp=`) has
   its own `/tmp`: the path the release prints is not the path an operator shell sees. Reach it through the running release, which sees
   its own view, by writing a copy to a durable path both can see:
   `bin/<app> rpc 'File.cp_r!(Samen.Kms.FileBacked.key_dir(), "/path/to/keys-running")'`.
2. **Take the first copy, `keys-running`, while the release runs.** With the platform's file-copy tool, or `cp -a <source>/. keys-running/`
   on a host (create `keys-running` first). Keep it until step 9.
3. **Stop writes and take the final copy, `keys-final`.** Choose the route that fits the deployment.
   - Where stopping the app keeps its files (a directory on a host, a stopped container that is not removed): stop the app, then copy
     `<source>` into a second, empty directory `keys-final`. Compare `<source>` with `keys-final`: the same number of files in
     `subjects/` (`ls <source>/subjects | wc -l` and the same for `keys-final`) and `cmp <source>/master.key keys-final/master.key`
     prints nothing.
   - Where stopping the app removes its files (a container that is removed when it stops, a service with a private temp directory): keep
     the release up. Stop sending it traffic and pause its jobs with the controls you already use for them (the framework has no
     switch of its own for this). Export again through the running release into a fresh path `keys-final`
     (`bin/<app> rpc 'File.cp_r!(Samen.Kms.FileBacked.key_dir(), "/path/to/keys-final")'`). Compare `keys-running` with `keys-final`:
     the same number of files in `subjects/`, `cmp keys-running/master.key keys-final/master.key` prints nothing, and
     `diff -rq keys-running keys-final` shows no file that is only in `keys-final`. If a new file appeared, the release was still
     writing: repeat this step with a new first copy. Only when the two exports agree, stop the app.
4. **Place it in the durable directory.** The durable directory is an absolute path on storage that outlives the host: not `/tmp`,
   `/var/tmp`, `/dev/shm` or `$TMPDIR`, not on a tmpfs, ramfs, overlay or aufs mount, with no parent directory that others can write
   to. A volume mount point already exists, so copy the contents and do not nest a directory: `cp -a keys-final/. <durable>/`.
   The durable directory is on a file system that supports hard links, as local disks and standard block volumes do: the key store
   writes each key by linking a complete temporary file, and the start check creates and removes a small probe file in `subjects/`
   to confirm it. A directory on a file system without hard links is refused at start with the rule `no_hard_links`, naming the
   directory and the requirement; place the directory on a volume that supports them.
   The durable directory is also on a case-sensitive file system, because keys are named by subject id: the same probe file is looked
   up again under its upper-cased name, and a directory where that name exists is refused at start with the rule `case_insensitive`,
   naming the directory. Linux file systems such as ext4 and xfs are case-sensitive; macOS and Windows defaults are not, and a
   start on macOS (a development host) is not judged.
5. **Set the owner and the modes.** The directory belongs to the user the app runs as: `chown -R <app uid> <durable>`,
   `chmod 700 <durable> <durable>/subjects`, `chmod 600 <durable>/master.key`. A copy made by a platform tool is owned by the user who
   ran the tool, with that tool's modes: set the owner and the modes after every copy. The refusal names the uid it found and the uid
   the app runs as.
6. **Compare.** `<durable>/subjects` holds the same number of files as `keys-final/subjects`, and
   `cmp keys-final/master.key <durable>/master.key` prints nothing.
7. **Set the directory and deploy.** `SAMEN_KMS_KEY_DIR=<durable>` in the production environment (or
   `config :samen_core, :kms_key_dir, "<durable>"`). Check that `lib/<app>/application.ex` calls `Samen.Kms.assert_prod_adapter_ready!()`
   in `start/2` (generated apps do; add the line to a host that does not, after the tenant-gate call). Deploy.
8. **Read back.** Open a record that held a vaulted field before the change and reveal it: it decrypts.
9. **Remove the old copies** (`keys-running`, `keys-final` and the old directory) once the read-back matches and you no longer want a way
   back to the release before (step D36), and keep your backups. From
   now on back up `master.key` together with `subjects/` and the database; erasure of a subject is complete when the backups that hold
   its key have expired (declare how long they are kept in step B18). The running app keeps the directory and the `master.key` it
   verified at start, compared by device and inode number: a directory renamed away or replaced by another one at the same path, or
   one without `master.key` or `subjects/`, makes `/readyz` answer 503 and the key store answers unavailable until the verified
   directory is back. `mix samen.doctor` runs in its own process and checks that the configured directory has `master.key` and
   `subjects/`; it cannot see a replacement under a running app. The pin holds for the life of the running node; a directory mounted
   again at the same path after a restart is verified afresh at the next start.

Containers. The generated image runs as an unprivileged user (`nobody`) and a new volume's root belongs to root. On any container
platform the operations, and their exact requirements, are:

- the volume is mounted at the key directory (`SAMEN_KMS_KEY_DIR` names the mount point);
- its owner is the numeric uid the app runs as (the uid of that user in the image), set by root before the first start;
- the copy-in of an existing deployment (step 4) is done by root and is followed by a recursive owner change to that uid, with mode
  0700 for the directory and for `subjects/` and mode 0600 for `master.key`;
- the create for a NEW deployment runs as the app user with the volume mounted and with the same environment the release needs to
  evaluate its runtime configuration: `bin/<app> eval` evaluates `config/runtime.exs`, which requires the production environment
  variables (the endpoint secret and, with `--deploy`, the database, host and key settings);
- then the release starts with the volume mounted and `SAMEN_KMS_KEY_DIR` set.

`bin/<app> eval` does not start the application, so it runs while the boot check would refuse. On another platform do the same
operations with its own tools. With Docker they are the commands below.
`<image>` is the image built from the generated `Dockerfile` (its app user `nobody` has the uid 65534), `<volume>` a named volume
(or an absolute host path), `<key_dir>` the mount point `SAMEN_KMS_KEY_DIR` names, for example `/keys` (outside `/app`, the
release), and `<env_file>` a file of `NAME=value` lines without quotes that holds the production variables, `SAMEN_KMS_KEY_DIR`
among them; keep it at mode 0600.

A volume that is new belongs to root. Give it to the app's user, for a new and for an existing deployment:

<!-- drill:kms-container:prepare begin -->

    docker run --rm --user root -v <volume>:<key_dir> <image> chown 65534 <key_dir>
    docker run --rm --user root -v <volume>:<key_dir> <image> chmod 700 <key_dir>

<!-- drill:kms-container:prepare end -->

A NEW deployment with no vaulted data creates its key once, as the app's user. A second run refuses and changes nothing:

<!-- drill:kms-container:create begin -->

    docker run --rm --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!("<key_dir>")'

<!-- drill:kms-container:create end -->

An EXISTING deployment copies its keys in instead. `<keys-final>` is the copy made in steps 1 to 3 above: a directory's absolute path, or a
volume. Set the owner and the modes after every copy:

<!-- drill:kms-container:copy-in begin -->

    docker run --rm --user root -v <keys-final>:/keys-final:ro -v <volume>:<key_dir> <image> cp -a /keys-final/. <key_dir>/
    docker run --rm --user root -v <volume>:<key_dir> <image> chown -R 65534 <key_dir>
    docker run --rm --user root -v <volume>:<key_dir> <image> chmod 700 <key_dir> <key_dir>/subjects
    docker run --rm --user root -v <volume>:<key_dir> <image> chmod 600 <key_dir>/master.key

<!-- drill:kms-container:copy-in end -->

Check the directory before the first start. It prints nothing and exits 0 when the app can use it, and exits non-zero naming the
cause when it cannot:

<!-- drill:kms-container:check begin -->

    docker run --rm --env-file <env_file> -v <volume>:<key_dir> <image> /app/bin/<app> eval 'Samen.Kms.assert_prod_adapter_ready!()'

<!-- drill:kms-container:check end -->

Then start the release:

<!-- drill:kms-container:start begin -->

    docker run -d --name <app> --env-file <env_file> -v <volume>:<key_dir> -p <port>:<port> <image>

<!-- drill:kms-container:start end -->

To take a copy from a running container, ask it which directory it uses and have it write the copy, then bring the copy out with
`docker cp <app>:/app/keys-final <keys-final>` before the container is removed:

<!-- drill:kms-container:export begin -->

    docker exec <app> /app/bin/<app> rpc 'IO.puts(Samen.Kms.FileBacked.key_dir())'
    docker exec <app> /app/bin/<app> rpc 'File.cp_r!(Samen.Kms.FileBacked.key_dir(), "/app/keys-final")'

<!-- drill:kms-container:export end -->

Any other `bin/<app> eval '...'` line of this guide runs in a container the same way, as the command of
`docker run --rm --env-file <env_file> -v <volume>:<key_dir> <image>`.

A new deployment with no earlier directory creates the key once, in a prepared empty directory (mode 0700, owned by the app's user):
`bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!("/path")'` or `MIX_ENV=prod mix samen.kms.create_master_key --dir /path`. The
command never replaces an existing `master.key`; a second run refuses. Creating a key is for a new deployment with no vaulted data.

What the boot says if the step was skipped: the application does not start. The message begins `Samen.Kms refuses to boot:`, states
the rule that failed (no directory configured, temporary storage, an open mode, `master.key` missing, and so on) with the path, the
value found and the value expected, then says what to do: for an app that already stores vaulted data, restore or copy its key directory
(this step); for a new deployment, create the key. When an earlier directory is found under the system temporary directory it names
that path. A `master.key` that is missing from a directory that holds wrapped keys is never recreated: restore it from your backup.
The text is also written to the log before the start fails.

Uploaded files. The key directory is not the only thing the release before kept on disk: an app that passes no `root:` to
`Samen.Files.Storage.Local` stores uploaded files under the system temporary directory (`rg -n 'Storage.Local|storage_config' lib config`).
Move them with the same care: copy the directory while the app is stopped, set `root:` to a durable directory, and open an old file after the
start.

Find it: `grep -rn 'kms_key_dir\|SAMEN_KMS_KEY_DIR' config/`

Why: the keys that open your vaulted data live in this directory, and a production build only starts on a directory that was prepared for
them. If skipped: the boot message above.

### A10. Keep the development key store in the project

**Not an operator step.** This is the developer's machine, not the running deployment; the agent edits the config and the ignore file,
and the developer does the one-time copy or the reset below (key material is never copied by the agent).

<!-- applies: no `kms_key_dir` in config/dev.exs -->

A headless app made by `mix samen.gen.app` and a copy of the demo now keep their development key store in the project, the way a web app,
driftwood and pawchart do. In `config/dev.exs` add:

    # Local dev KMS key store (file-backed) — the vault needs a keystore to boot.
    config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)

and add `/priv/dev_keystore/` to the project's `.gitignore` (the key files are development secrets and are never committed). Compare
with the reference app from A5. A web app generated from this tree already has both.

Then do ONE of these for each development database that holds vaulted rows:

- Copy the old directory once: with the old config, `mix run -e 'IO.puts(Samen.Kms.FileBacked.key_dir())'` prints it (under the system
  temporary directory); copy its contents (`master.key` and `subjects/`) into `priv/dev_keystore`, keeping the mode 0700 on both
  directories, before you run the app with the new line.
- Or reset the development database (`mix ecto.reset`, then `mix run priv/repo/seeds.exs` if the app has seeds) and let the app create a new key
  store in `priv/dev_keystore`.

What you see if you do neither (run against a throwaway development database: one account registered under the old directory, then the
app pointed at a directory that does not exist yet). Nothing creates the new directory or its master key when the app starts; the first
request that needs a key does. In the order it ran:

1. Reading a vaulted row written earlier answers `{:error, :unavailable}` (the new directory has no master key yet).
2. Signing in to the existing account with the right password answers `{:error, :invalid_credentials}`; the log names
   `write=blind_index_key cause=key_missing`.
3. Registering a new email answers `{:error, :key_missing}` and creates nothing; the directory still does not exist.
4. A write for a NEW subject succeeds and creates the directory, the development master key and that subject's key file only.
5. Reading the old row again now answers `{:error, :absent}` (the master key exists; the old subject's key file does not).
6. A write for the old subject answers `{:error, :key_missing}` (D20), and no key is created for it.
7. Signing in still answers `{:error, :invalid_credentials}`.

The most visible effect for a developer is sign-in and registration: while the database holds credentials and the blind-index key is
absent from the key store, sign-in answers the generic `{:error, :invalid_credentials}` for every account, and registration (a new email as
well as an existing one) answers `{:error, :key_missing}`. A subject with no rows yet gets a key as before. Copy the old directory or reset
the database as above. Nothing in production changes.

Find it: `grep -n 'kms_key_dir' config/dev.exs`; `grep -n dev_keystore .gitignore`

Why: two projects on one machine no longer share one master key and one set of key files, and a temporary-directory cleanup no longer
removes the keys of every development database at once. If skipped: the paragraph above.

## B. Config, and what stops the app compiling

### B1. Rename `:ash_domains` to `:host_domains` for `:samen_core`

<!-- applies: `config :samen_core, :ash_domains` in config -->

In `config/config.exs` change `config :samen_core, :ash_domains, [...]` to `config :samen_core, :host_domains, [...]`. Leave your
own `config :<app>, ash_domains: [...]` alone.

Find it: `rg -n 'config :samen_core, :ash_domains' config`

Why: samen reused Ash's own key for `:samen_core`, so builds printed `is not a Spark DSL module` warnings. All samen readers now
use `Samen.HostDomains.registry/0`. The old key is still read when `:host_domains` is not set, with a deprecation warning. If
skipped: that warning, and the `Spark DSL module` warnings on every build. `mix samen.gen.app` and `mix samen.gen.scope` write
and edit the new key.
(CHANGELOG: "Fixed: flakes and guards round 5 (review of the flakes round, 2026-11-25; includes the `:host_domains` rename)")

### B2. Set Ash's string length counting

<!-- applies: no `default_string_length_count` in config -->

Add `config :ash, default_string_length_count: :codepoints` to `config/config.exs`.

Find it: `rg -n 'default_string_length_count' config`

Why: Ash now needs to know how to count string length for `min_length` and `max_length`. `:codepoints` is how SQL counts and is the
value the new template sets. If skipped: compile fails with `` `config :ash, :default_string_length_count` is not set `` on the first
resource that has a string constraint. (Observed in the upgrade test.)

### B3. Add the new resources' abbrevs to your mounts

<!-- applies: `abbrevs: %\{` in lib -->

Each scope mount lists its resources' abbrevs in its `abbrevs:` map. The scopes gained resources after v0.1.0. Add the
missing entries to `lib/<app>/billing.ex` and `lib/<app>/operator.ex` (and any other mount). For
a generated app these are: Billing `usage_event`; Operator identity `credential`, `auth_token`, `session`, `user_identity`,
`login_failure`; Operator billing `usage_event`; Operator support `csat_survey_token`. They are not in
the reference app, because a new app takes these parts from the framework (step D35): the names in this sentence are the list. Choose
three letters that no other resource of your app has, in the style of the ones beside them, and reserve each, in the new tree's
`samen_core`, with `mix samen.abbrev.reserve --app-dir <your app> --abbrev <abc> --owner <App>.Operator.Credential` and so on
(`--propose` in place of `--abbrev` lets the command choose). Reserving them all now saves one compile for each.

Find it: `rg -n 'abbrevs: %\{' -A 14 lib`

Why: without an entry the scope uses its default abbrev, which your registry does not have. If skipped: compile fails with
`abbrev "crd" for <App>.Operator.Credential is not in the abbrev registry`
once you have chosen one. (Observed in the upgrade test.)

### B4. Reveal actions must have the probe shape

<!-- applies: `\breveal\b|actor_id` in lib -->

A `reveal` action declared in `pii do` must be exactly `run({Samen.Reveal.GrantProbe, label: :field})`, take only the argument
`subject_id`, and have the single check `authorize_if(actor_present())` in its policy. Delete the `actor_id` argument and the
hand-written `run(fn ...)`. For a generated app the resource is `lib/<app>/vertical.ex`; the reference app has the finished text.
Drop `actor_id:` from every call to a reveal action and run it as the actor that is asking. `Samen.Reveal.reveal/5` requires
`:subject_id`. The Mailbox `reveal_connection` and `reveal_mail_message` lost their `actor_id` argument too.

Find it: `rg -n 'reveal|actor_id' lib test`

Why: the old probes trusted an identity the caller named, so any code could ask about anyone's grants. If skipped: the resource
does not compile (`reveal action violates the probe rule: ... takes the identity argument :actor_id`), or a call raises an
unknown-argument error or `{:error, :subject_required}`.
(CHANGELOG: "Fixed: authorization and honesty round 5 (evaluation 2026-11-24; tenant roles, authorization and honest reads)",
the entry "Fixed: every generic `reveal_*` probe action trusted a caller-supplied identity and answered anyone"; observed in the
upgrade test)

### B5. Replay (optional)

<!-- applies: choice -->

If you adopt session replay (the `samen_replay` migration in C3), add `Samen.Replay.Domain` to both
`config :samen_core, :host_domains` and your own `config :<app>, ash_domains`, and set
`config :samen_core, :samen_replay_repo, <App>.Repo`.

Find it: `rg -n 'Replay' config lib`

Why: the CHANGELOG asks for the domain in both registries. If skipped: the replay tables are not in the catalog.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 1)

### B6. Hosts that run the AI agent loop

<!-- applies: `Samen\.AI\.Agent` in lib config -->

Add `config :samen_core, :samen_ai_agent_fold_source_repo, <App>.Repo`. Also do D12 (the membership seam) and D27 (every setting and table
an agent needs, with a check).

Find it: `rg -n 'Samen.AI.Agent|gen.agent' lib config`

Why: `Samen.AI.Agent.FoldSource` has no repo wiring of its own. If skipped: it defaults to a test repo module.
(CHANGELOG: "Tenant indexes (ARCH-4)")

### B7. Oban: install the default queues and cron

<!-- applies: `Oban` in lib config -->

In `application.ex` start Oban with `{Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))}` and delete
the hand-listed `queues:` from `config :samen_core, Oban` in `config/config.exs`. If you build the Oban config another way and do
not call `Samen.Jobs.install_defaults/1`, add `{Samen.Jobs.BootRun, workers: Samen.Jobs.default_boot_workers()}` to your
supervision tree instead.

Find it: `rg -n 'Oban|install_defaults|BootRun' lib config`

Why: the audit partition rolls forward at boot; a fresh deploy cannot write audit events from its first request without it. If
skipped: audit writes fail once the last partition month ends.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 7)

### B8. Deployed apps: verify the database certificate

**Operator part.** The person sets `DATABASE_SSL_CACERTFILE` (or `DATABASE_SSL_VERIFY`) in the production environment; the agent changes `config/runtime.exs`.

<!-- applies: `DATABASE_URL` in config -->

In `config/runtime.exs` replace `ssl: [verify: :verify_none]` with
`ssl: Samen.Deploy.db_ssl_opts([{"DATABASE_URL", database_url}, {"DATABASE_DIRECT_URL", direct_url}])` and move
`direct_url = System.get_env("DATABASE_DIRECT_URL")` above the `config ... Repo` call. Set `DATABASE_SSL_CACERTFILE` to a CA file
for a private CA, or `DATABASE_SSL_VERIFY=none` to keep the old behaviour knowingly (it warns on every boot).

Find it: `rg -n 'verify_none|DATABASE_DIRECT_URL' config`

Why: the app now checks the server certificate. If skipped: nothing changes and the app keeps accepting any certificate. Any other
value of `DATABASE_SSL_VERIFY`, a URL `ssl=` other than `true`, or `sslmode=disable|allow|prefer` refuses to boot and names the
variable. An app generated without `--deploy` has no `runtime.exs`; skip this step.
(CHANGELOG: "Fixed: hardening batch 3 (database TLS, API-key digest uniqueness, expired API keys)")

### B9. `config/prod.exs`, the session cookie and the logger filter

<!-- applies: every -->

- Create `config/prod.exs` if you have none (the config ends with `import_config "#{config_env()}.exs"`). Put
  `config :logger, level: :info` and `config :<app>, secure_session_cookie: true` in it.
- In the endpoint's `@session_options` add `secure: Application.compile_env(:<app>, :secure_session_cookie, false)`.
- In `config/config.exs` add a keep-list for logged params:
  `config :phoenix, :filter_parameters, {:keep, ~w(id org org_id page per_page limit cursor after before sort sort_by order dir)}`
  and `config :opentelemetry, traces_exporter: :none`.

Find it: `rg -n 'session_options|same_site|filter_parameters|prod.exs' lib config`

Why: the cookie holds the session token. The verifier `no_plaintext_pii` reads the production config and fails closed. If
skipped: the cookie is sent over plain http too, and gate step 6 (`samen.verify.no_plaintext_pii`) fails with
`[logger] prod config — could not read the host's prod config ... config/prod.exs: no such file`.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 2; "Observability, replay and usage metering"; observed in the upgrade test)

### B10. One instance per database

**Operator part.** The person runs one instance per database on the deployment (on Fly, `fly deploy --ha=false` and `fly scale count 1`); the agent removes `dns_cluster` and `libcluster` from the source.

<!-- applies: every -->

Run one application instance per database. Remove `dns_cluster` and `libcluster` from your config and supervision tree. On Fly:
`fly deploy --ha=false` and `fly scale count 1`. Behind PgBouncer in transaction mode set
`config :samen_core, Samen.SingleNode, lease_url: <direct URL>`.

Find it: `rg -n 'dns_cluster|libcluster|DNSCluster' lib config mix.exs`

Why: ADR-054. If skipped: the app refuses to boot with `libcluster` or `dns_cluster` configured, or with a visible node
connected, and a second instance on one database is reported as `single_node: CRITICAL` in `/readyz` after a five-minute grace
period.
(CHANGELOG: "One instance per database (ARCH-3, ADR-054)"; "Host action required (existing hosts and generated apps)", item 8)

### B11. Optional settings

<!-- applies: choice -->

- `config :samen_web, Samen.Web.Csv, max_export_rows: n` sets the CSV export limit (default 100,000; a larger export is refused
  with 413 before any row is read).
- `config :samen_core, :secret_vaults, [...]` lists a host vault that holds authentication secrets, so a data-subject export
  names it under `withheld` and never decrypts it.

Find it: `rg -n 'vault' config lib | rg -i 'secret'`

(CHANGELOG: "Fixed: authorization and honesty round 5 ..."; "Security: authorization and erasure, round 4")

### B12. Mail in development and test: the sink, the mailbox pages and the production check

**Not an operator step.** The agent edits config, the router and `application.ex`; nothing is done on the running deployment, and a production start that the new check refuses is resolved by removing the sink or the flag from the config, not by a person on the host.

<!-- applies: `:samen_web` in mix.exs -->

Sign-up now dispatches its mail through the Delivery chokepoint: the verification email on a new address, an "account exists" notice on a known one (at most once an hour per
address), and `POST /verify/resend` for a new link (the mail carries a six-digit code as well as the link; see B14). In development and test the mail goes to `Samen.Delivery.LocalSink`, which keeps the
newest 50 messages in memory, and the mailbox pages show them. In a production build the sink refuses every send
(`{:error, :sink_in_production}`), and the production check below refuses to start when it finds the sink or the flag in the places it reads;
production is classified as the key-store guard classifies it.

- In `config/dev.exs` and `config/test.exs` add
  `config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Samen.Delivery.LocalSink` and
  `config :samen_web, dev_mailbox: true`. Do not put either line in `config/config.exs`, `config/prod.exs` or `config/runtime.exs`.
- In the router, inside a scope that holds the framework routes, add `samen_dev_mailbox_routes()` (with `import Samen.Web.Router`). It
  adds `GET /dev/mailbox` and `GET /dev/mailbox/:id` only while the flag above is set when the router compiles. Every generated browser router
  (with or without `--api`) has the line.
- In `lib/<app>/application.ex`, in `start/2` right after `Samen.Kms.assert_prod_adapter_ready!()`, add
  `Samen.Delivery.ProdGuard.assert_prod_ready!()`.
- If your router mounts the sign-up and verify routes by hand instead of with `samen_auth_routes/1`, add
  `post("/verify/resend", Samen.Web.Auth.AccountController, :resend_verification, private: %{samen_mount: mount, samen_signup_path: "/signup"})`
  with the same `mount` your sign-up route uses. If your app has its own sign-up controller, send the verify token from
  `Samen.Identity.Register.register/3` (`raw_verify_token`) with `Samen.Delivery.AuthMailer.dispatch(:email_verify, credential_id: ..., raw_token: ...)`,
  and for `{:ok, %{status: :duplicate, credential_id: id}}` send `AuthMailer.dispatch(:account_exists, credential_id: id)`, so both answers stay alike.
- Look for tests that matched `{:ok, %{status: :duplicate}}` exactly: the map now also carries `credential_id`.

Find it: `rg -n 'EmailWorker|delivery_provider|samen_auth_routes|assert_prod_adapter_ready|status: :duplicate' config lib test`

Why: without the adapter line a development app has no mail transport and the verify email is blocked; without the router line there
is no page to read it on; without the application line a production build would not refuse to start with the sink or the mailbox pages
in place. A production start refuses with `Samen.Delivery refuses to boot: ...` when the sink is the host default provider, a per-org
override or the adapter of the lifecycle or marketing worker, when `:delivery_env` is `:test`, or when `config :samen_web, dev_mailbox: true`
is set; the message names the setting it found, and a delivery adapter other than the local sink must be named there. Sign-up mail is captured in development and test; in a
production build with no delivery adapter it is blocked, and step B16 wires the real provider (Postmark).
If skipped: development sign-ups send no readable mail, and the early refusal never fires (the sink itself still refuses in production).
(CHANGELOG: "Added: sign-up mail is produced and can be read in development")

### B13. After sign-in a person lands on a page of their own: `/home`, the onboarding labels and the signed-out `/`

**Not an operator step.** The agent edits the router and, if the app has its own root page, the page controller; nothing is done on the running deployment.

<!-- applies: `:samen_web` in mix.exs -->

An app whose router has no `samen_auth_routes` does step B27 first.

Sign-in now lands on `/home`, a page that names the signed-in person's own organisation, their name and their role. An administrator of an
organisation whose setup is not finished (`Org.onboarded_at` is empty) is sent to `/onboarding?org=<that organisation>` first. `/` is a signed-out page (the app's name, "Sign in", "Create account");
a signed-in person who asks for `/` is redirected to `/home`.

- In the router, add the labels to the onboarding mount: `samen_onboarding_routes(MyApp.Operator, repo: MyApp.Repo, labels: @current_org_labels)`, with the
  same `@current_org_labels` map your other tenant mounts carry (`:authn`, `:identity_namespace`). With the labels, an enforcing host knows whose organisation `/onboarding` is for: a request without `?org=` is the
  signed-in owner's own wizard and a wizard save names the owner's own organisation.
- In the router, add `samen_home_routes(MyApp.Operator, repo: MyApp.Repo, labels: @current_org_labels)` beside the onboarding line. It mounts `GET /home` behind the same tenant gate. If the wizard is not at `/onboarding`, pass
  `onboarding_path: "/where"` (or an `:onboarding_path` label of your own).
- Point sign-in at it: add `labels: %{tenant_landing: "/home"}` to the `samen_auth_routes(...)` call. An app that already sets `tenant_landing` keeps its own landing and needs no change.
- If the app serves its own `/`, make its controller action one call: `Samen.Web.Home.RootPage.render(conn, name: "MyApp", namespace: MyApp.Operator, repo: MyApp.Repo)`.
  A generated app's `PageController.index/2` is exactly that call. A `--modules` app that served the `Samen.UI` menu (`HomeLive`) at `/` now serves it at `/menu`; in your own `HomeLive`, URL-encode the organisation id
  you put in nav hrefs (`URI.encode_www_form/1`).
- The framework's pages load three scripts and a set of fonts. Compare the `Plug.Static` lines of `lib/<app>_web/endpoint.ex` with the reference app
  and add what is missing (`phoenix.min.js`, `phoenix_live_view.min.js`, `app.js`, `fonts`), and the `body_reader:` of `Plug.Parsers`. Leave your
  session salts as they are, and do not add the `encryption_salt` of a new app: it would end the open sessions.
- One rule now decides which `return_to` is kept (`Samen.Web.ReturnPath`, used by sign-in, the sign-in 2FA step-up and the workspace switcher): a same-site path is kept; a path with a backslash or a tab directly after the slash, a path starting `//`, and an
  absolute URL, answer the default with a 302. Check any test of yours that signs in, or switches organisation, with a `return_to`.
- In the development posture (`auth_required?` false) `?org=` chooses the organisation. `Samen.Web.CurrentOrg.resolve/3` there now resolves `?org=`, the session's organisation, the signed-in person's own first organisation, then
  `:default_org_id`, then the first listed organisation; signing in through the framework clears the session's organisation. A host that sets `:default_org_id` and signs people in sees the person's own organisation
  where the session names none. For `Samen.Auth.OrgActor` the person's first organisation is the one whose membership was created first (to the second; then by membership id); a host that answers through its own `:authorized_orgs` function decides its own order. Framework sign-in (password, 2FA, OIDC without 2FA) all start their session in `Samen.Web.Auth.start_signed_in_session/2`.
- `Samen.Web.CurrentOrg.list_orgs_result/1` answers `{:ok, []}` for a tenant module mount with no `Org` in its namespace and no `:org_directory`; an operator or aggregate mount with none answers `{:error, :unavailable}`.

Find it: `rg -n 'samen_onboarding_routes|samen_auth_routes|tenant_landing|get\("/", PageController|live\("/", HomeLive' lib test`

Why: with the labels the wizard resolves the signed-in owner's organisation; with the home routes and the landing label a person lands on a page of their own at `/home`, and one return-path rule gives every sign-in and switcher
redirect a safe local path or the default.
If skipped: sign-in lands on `/` and the onboarding wizard of an enforcing host shows "no organisation".
(CHANGELOG: "Added: after sign-in a person lands on a page of their own")

### B14. A new person confirms the email by a six-digit code before the first sign-in

**Not an operator step.** The agent edits the app's source and tests; nothing is done on the running deployment by this step. Its one migration is step C12.

<!-- applies: `:samen_web` in mix.exs -->

After `POST /signup` the browser is redirected to `GET /verify/code`, a page that says "We sent a code to <the address typed>" and takes the six digits. The same mail carries the code and the
`/verify/<token>` link; either confirms the address and ends the other. A right code signs the person in through the same step a right password uses (the two-factor step-up, the landing path, remember-me). The link opened on another
device confirms the address and does not sign anyone in. An account with a password whose address is not confirmed has no session: its right password sends the person to the code page with a new code, its existing sessions and
remember-me cookie are treated as signed out until the address is confirmed (an earlier session on another device works again once it is), and an OIDC sign-in of such an account starts no session. A code lives 15 minutes and takes 5 attempts; an account takes at most 50 comparisons of a guess with a live code per 24-hour window (a fixed window; kind `:confirm_code_account` of
`Identity.LoginFailure`, under the credential id and the password fingerprint). Mails have their own limit: `:token_request_account` (3 per 15 minutes per address) is shared by confirmation mails and password-reset mails; comparisons are limited per code (5) and per window (50). The link is not counted against the comparison limits. Accounts created through an identity provider (no password) are not changed by this step.

What the people of an existing deployment meet:

- (a) A person who registered with a password and never confirmed the address is signed out at the deploy and meets the code page at the next sign-in; the mail that code arrives in must be deliverable.
- (b) This needs working mail delivery in production: an app that cannot send mail cannot confirm anyone. Delivery is configured through the Delivery adapter of the app (`config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: ...`; see step B12 for the development sink and the production check). No delivery provider was tested for this step.
- (c) Accounts created through an identity provider are not changed by this step.
- (d) An API key authenticates by the key itself: a key an account created stays valid, whether or not the account's address is confirmed, until an administrator of that organisation removes it on the organisation's API-key page (`Samen.Web.Settings.ApiKeysLive`, administrators only).

- Routes: `samen_auth_routes/1` mounts `GET /verify/code`, `POST /verify/code` and `POST /verify/code/resend`. An app that mounts the auth routes by hand adds them before `live("/verify/:token", ...)`
  (otherwise `code` is read as a token), with `private: %{samen_mount: mount, samen_login_path: "/login", samen_totp_path: "/2fa", samen_code_path: "/verify/code"}`, and gives the `POST /signup` and `POST /login` routes the same `samen_code_path`.
  The mount's labels gain `confirm_code_path` (`"#{verify_path}/code"`).
- Mail: an app with its own sign-up controller sends the code with the link: `Samen.Delivery.AuthMailer.dispatch(:email_verify, credential_id: ..., raw_token: ..., code: ...)`; `Samen.Identity.Register.register/3` returns the code as
  `raw_confirm_code` next to `raw_verify_token`. Both come from the one mint `Samen.Identity.Confirm.mint/3`.
- Tests that register an account and then sign in, or hold a session for it, now meet the code page or a signed-out answer: confirm the account first (`Samen.Identity.Confirm.consume(result.raw_verify_token, mods)`). Tests that expected
  `?registered=1` after sign-up expect a redirect to `/verify/code`. A test that counts `AuthToken` rows after a registration or a resend expects two (the link and the code).
- `Samen.Identity.LoginFailure` accepts the key kinds `:confirm_code` (attempts at one code row) and `:confirm_code_account` (comparisons for one account), and the `AuthToken` context `:confirm_code`: those are text columns, so they need no migration. `AuthToken.inserted_at` becomes microsecond precision: that is the migration of step C12. Regenerate `schema.dict.json`
  (`mix samen.catalog.dump --output schema.dict.json`) because descriptions and a type changed.

Find it: `rg -n 'registered=1|raw_verify_token|samen_auth_routes|post\("/login"|:email_verify|Confirm.resend|consume_code' config lib test`

Why: a person whose address nobody has proved gets no app access, and the code step lets the person finish on the same device without opening a link.
If skipped: sign-up redirects to a page your app does not route, and tests that sign in a freshly registered account end on the code page.
(CHANGELOG: "Changed: a new person confirms the email by a six-digit code before the first sign-in")

### B15. An identity provider's unverified email holds no address

**Operator part.** The person decides which identity provider is a directory the operator controls, whose addresses are the operator's own; the agent sets `trust_email: true` on that provider's entry in the app's OIDC config and wires the three resources named below where the app builds its own confirm or reset options.

<!-- applies: `:samen_web` in mix.exs -->

A new sign-in through an identity provider takes an address only when the provider confirmed it (`email_verified` is `true`), or when the provider is declared `trust_email`. Otherwise nothing is provisioned or linked: no organisation, user, credential, membership or identity is written, and the browser lands on `/login?error=email_unverified`, which says "Your identity provider did not confirm your email address. Sign up with a password, or ask your administrator." The answer is the same whether or not an account holds the address. "Confirmed" means `verified_at` is set, by mail or by a provider's confirmed claim.

A provider entry takes one more option, `trust_email: true` (the boolean, default `false`; the string `"true"`, `1` and every other value are off). For that provider an absent or null `email_verified` claim counts as confirmed; an explicit `false` never does. Set it only for a provider that is a directory the operator controls and whose addresses the operator controls (a company directory that never sends `email_verified`); for a public provider leave it off. `signup:` is also the boolean `true`. Both are read from the provider's entry in `config :samen_web, Samen.Web.Auth.Oidc, providers: ...`.

```elixir
config :samen_web, Samen.Web.Auth.Oidc,
  providers: %{
    directory: [client_id: "...", client_secret: "...", redirect_uri: "...", signup: true, trust_email: true]
  }
```

What the people of an existing deployment meet:

- (a) People whose account a directory provider created earlier keep signing in through the directory as before. Their address becomes confirmed when it is proved: by the mail link, the code, a completed password reset, or a sign-in through a provider identity that is not bound to the account yet and whose claim is confirmed.
- (b) A proof (the `/verify/<token>` link, the six-digit code, a completed password reset, or a sign-in through a provider identity that is not bound to the account yet and whose claim is confirmed) retires, in one transaction, every identity bound to the account before it, every session of the account and every pending second-factor sign-in that has not been completed and, for an account without a password or on a reset, its second factor (secret and recovery codes). A proof by the code or the link on an account with a password keeps its second factor. API keys an account created are not touched. After the link on an account with no password the confirm page says: Sign in with your identity provider, or set a password with "Forgot password". A completed reset also confirms the address, so the account signs in with the new password without the code page. An identity bound after the address was confirmed is untouched, and an account that was already confirmed loses nothing on a reset.
- (c) An app that builds its own options for `Samen.Identity.Confirm`, `Samen.Identity.Reset` or `Samen.Identity.OidcLink` passes `user_identity:`, `session:` and `auth_token:` (the mount's resources). A call that proves an address (`Confirm.consume`, `Confirm.consume_code`, `Confirm.verify_credential`, `Confirm.prove`, `Reset.consume`, and `OidcLink.link_or_provision` when a confirmed claim proves the address of an account with no password) answers `{:error, :identity_mods_missing}` and changes nothing when one is missing; calls that prove nothing do not need them. `Samen.Web.Auth.ConfirmLive`, `Samen.Web.Auth.ConfirmCode.mods/2` and the account controller pass them. The `Confirm.consume` calls of a probe or test pass them too.

Find it: `rg -n 'providers:|signup:|trust_email|link_or_provision|Confirm.consume|consume_code|Confirm.prove|Reset.consume|verify_credential|ConfirmCode.mods' config lib test`

Why: an address belongs to an account only when the provider confirmed it, so a provider's claim never holds an address its owner has not proved, and what was attached to an account while its address was unproved ends when the mailbox is proved.
If skipped: a directory provider that omits `email_verified` signs nobody up and links nobody, and the person is shown the unverified-email message on the login page; `signup:` and `trust_email:` are on only for the boolean `true`, so a string such as `"true"` read from an environment variable leaves them off (convert it in config); a call that proves an address without the resources of (c) answers `{:error, :identity_mods_missing}`.
(CHANGELOG: "Changed: an identity provider's unverified email holds no address")

### B16. Real mail in production (Postmark), or none

**Operator part.** The person chooses the mail case and sets its variables in the production environment before the deploy, together with `PHX_HOST` (the public hostname, the base of every mail link): `POSTMARK_SERVER_TOKEN` (the Postmark server token) and `MAIL_FROM` (the address mail is sent from; create its sender signature, or verify its domain, in Postmark), or `MAIL_PROVIDER=none` to run without mail; the agent adds the dependency and the runtime config below.

<!-- applies: every -->

A production build is in one of three mail cases. (i) The app already configures a provider itself (`config :samen_core, :delivery_provider`, or the per-worker `adapter:` / `adapter_config:` config of `Samen.Delivery.Lifecycle.EmailWorker` or the marketing send worker): it does NOT add the block below and keeps its provider; the content of each send is merged onto that provider's config and a `:resolve_recipient` of its own does not apply to auth mail. (ii) Postmark: `POSTMARK_SERVER_TOKEN` and `MAIL_FROM` both set: the app mails the sign-up code and link, the "account exists" notice, the password-reset link and the invitation, as text and HTML, to the address registered. (iii) `MAIL_PROVIDER=none` (exactly `none`) with neither Postmark variable: the app starts with no mail provider; every send answers `{:error, :adapter_unconfigured}`, and no sign-up, password-reset or invitation mail is sent (accounts are created by the operator). `mix samen.doctor` says which: `SamenPostmark.Provider` for (ii), `mail: declared none` for (iii), `configured by the app (per-worker config)` for a provider wired through the per-worker config. The block refuses the production start, with a sentence of its own naming the variables at fault and both ways out, for: nothing set, only one of the two Postmark variables, `MAIL_PROVIDER=none` together with a Postmark variable, any other `MAIL_PROVIDER` value; values are trimmed and an empty or whitespace-only value counts as unset.

- For (ii) and (iii), in `mix.exs` add the adapter next to `samen_web`: `{:samen_postmark, path: "<path to the samen tree>/samen_postmark"}`, and for a `--deploy` image `COPY samen_postmark samen_postmark` next to the other path dependencies in the Dockerfile (the generated Dockerfile has it).
  Run `mix deps.get` right after it: the adapter brings packages of its own, and the next compile stops without them.
- In `config/runtime.exs`, inside the `config_env() == :prod` block, after the endpoint secret, read the public host (a `--deploy` app already reads `PHX_HOST`: read it once and keep one source) and decide the mail state. Copy the `host` and mail blocks of a freshly generated app's `config/runtime.exs` (`mix samen.gen.app`); in outline:

  ```elixir
  config :my_app, MyAppWeb.Endpoint, url: [host: host, port: 443, scheme: "https"]
  config :samen_core, Samen.Delivery.AuthMailer, base_url: "https://" <> host

  # case (ii)
  config :samen_core, :delivery_provider, {SamenPostmark.Provider, %{server_token: token, from: from}}
  # case (iii)
  config :samen_core, :mail_declared_none, true
  ```

  `host` is the value of `PHX_HOST`, `token` of `POSTMARK_SERVER_TOKEN`, `from` of `MAIL_FROM`; raise with a message that names the variables for every other combination. Do not put them in `config/config.exs`, `config/prod.exs` or any file in version control. Leave the `adapter:` lines of `config/dev.exs` and `config/test.exs` (B12) as they are, and add `config :samen_core, Samen.Delivery.AuthMailer, async: false` to `config/test.exs` so a test reads the mail right after its request (production sends it after the answer).
- Code that calls `Samen.Delivery.AuthMailer.dispatch/2` itself (B12: an app with its own sign-up controller) passes `mods:` (a map with `:credential`, `:user`, `:invitation` and `:repo`, the mount's resources); `Samen.Identity.Confirm.resend/2` and `Samen.Identity.Reset.request/2` require `:user` in their mods, or the address cannot be resolved and nothing is sent (`{:error, :recipient_unresolved}`). A controller that answers a reset, a resend or a sign-up uniformly sends its mail with `AuthMailer.dispatch_later/3` (after the answer, by a supervised child of `samen_core`); at most 200 sends are in flight, a send past that is dropped and reported, and a mail whose send is running when the node stops is not sent (the person asks again); the reset request is wrapped in the same `safely` + `Failure` as the others. Code that handed rendered content to `Samen.Delivery.Chokepoint.send/2` in `:fallback_config` passes it as `content:` instead.
- An app that wired a provider through `config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: ..., adapter_config: ...` keeps working without any change (the test `an app that wired a provider through the per-worker config gets the same content` in `samen_core/test/delivery/chokepoint_content_test.exs`).

Find it: `rg -n 'delivery_provider|EmailWorker|AuthMailer.dispatch|Chokepoint.send|fallback_config|PHX_HOST' config lib test`

Why: without a decision no production sign-up mail is produced; with Postmark every mail reaches the address registered and the adapter mails only what was rendered; with `none` the app runs and says so, and sends nothing.
If skipped: with the config block in place and no valid mail state the production start is refused naming the variables (for example `... mail is half set: POSTMARK_SERVER_TOKEN is set but MAIL_FROM is missing ...`); without the config block no sign-up, reset or invitation mail is sent in production (the send is blocked, and the person who signed up gets no code).
Not tested: delivery to a real inbox (it needs the person's server token); the Postmark API accepted the rendered verify mail under its test token.
(CHANGELOG: "Added: a generated web app mails sign-up, notice, reset and invitation mail through Postmark in production")

### B17. The framework's signed-in pages show who is signed in and can sign out; navigation links only pages the router serves

**Not an operator step.** The agent edits the app's own sidebars, if it has any; nothing is done on the running deployment.

<!-- applies: `:samen_web` in mix.exs -->

The footer of the framework's sidebars (CRM, billing, support, marketing, notifications, files, work, flags, automation, settings, search, csv import, AI, chat, analytics) is now `Samen.UI.account_footer/1`: the signed-in person's name, role and
organisation, and a Sign out button that is a `POST` form with the CSRF token, posted to the sign-out route your router declares. The home page and the setup wizard carry the same form. Navigation asks the page's router which surfaces it serves
(`Samen.UI.mounted_surfaces/1`) and the search box shows only when `/search` is routed. **Framework pages get all of this from the dependency, with nothing to change in your app**: no `@current_org_labels` entry, no router line. The operator console shows the same footer to a person signed in to it (step B20).

What the app itself does:

- If a sidebar of your own has a user chip in its `:footer` slot (`user_initials`, `user_name`, `user_role` labels), replace it with `<.account_footer mount={@samen_mount} org_id={@org_id} initials="S" />` (`av_style` keeps your avatar colours). Your sidebar's `module_nav` call gets the
  router's answer with `mount={@samen_mount}`, and a `<:search>` slot takes `:if={surface_mounted?(mounted_surfaces(@samen_mount), :search)}`. Pass `@samen_mount`, not a mount you build yourself: only the mount `Samen.Web.Live.assign_mount/2` assigned carries the page's router and the resolved account, and a mount without them shows no groups, no search box and no sign-out form.
- A router that still passes the removed `surfaces:` or `logout_path:` labels in `@current_org_labels` compiles and runs: the labels are ignored (the navigation and the sign-out path come from the router; tested). Delete them.
- If the app mounts `samen_settings_routes(..., spine_totp: true)` through the identity spine, add `spine_sessions: true` beside it: without it the Security page's sessions section says sessions are managed by an identity provider, which is not true for an app that signs
  people in through the spine.
- Tests that render a sidebar by hand and expect the old chip text now see the person's name from the `User` row, or "Signed in" for a person who has no name on record (an invited teammate), or for a render with no resolved account.

What changes for people: the footer shows who is signed in; sign-out ends the session at once (the old cookie is refused) and a `GET /logout` still changes nothing; `/home` lists the modules the router serves.

Find it: `rg -n 'user_initials|<:footer>|module_nav|spine_totp|search_box' lib test`

Why: a person who is signed in can see who and where, and leave; and a sidebar never offers a link that ends in a 404.
If skipped: the framework pages still get the footer and the router-derived navigation from the dependency. What the app loses is limited to its OWN sidebars: they keep a static chip and no Sign out button, and a `module_nav` call that passes no `surfaces` still renders every group, including pages the router never mounted. The Security page's sessions section keeps the identity-provider text until `spine_sessions: true` is added.
(CHANGELOG: "Added: the framework's signed-in pages show who is signed in and can sign out; navigation links only pages the router serves")

### B18. Declare how long the key directory's backups are kept

**Operator part.** The person reads the retention of the deployment's backups of the key directory (A9 step 9) from the backup schedule and tells the agent the number; the agent adds the setting to the app's production config.

<!-- applies: no `DatabaseBacked` in config -->

Erasure destroys a subject's key at once: live decryption is denied from that moment. The key directory is backed up with the database, so an erased subject's key can still sit in a backup until that backup expires. The product states when an
erasure is complete with respect to those backups from one number you declare: the days the key directory's backups are kept. `Samen.Vault.backup_exposure/2` answers `:complete` once the key's `destroyed_at` plus that many days has passed,
`{:pending, expiry}` before then and `:retention_not_declared` when no number is declared. The post-shred oracle checks `backup_pitr` and `kms_attestation` read it in a production build: they pass after the retention has passed, and
otherwise report `not complete until <timestamp>` or `retention not declared`. A development or test build has no backups of its key directory and is complete at once.

```elixir
# config/runtime.exs (or config/prod.exs)
config :samen_core, :kms_key_backup_retention_days, 35
```

An erasure whose key is missing from the key store while the person's vaulted data is live is refused with `{:error, {:kms_key_missing, live_rows}}` and never recorded complete; restore the key directory (D20), restart the app, and run it again; when the key is gone for good, `mix <app>.kms.report`, then the `mix <app>.kms.accept_lost_keys --count <n> --set <digest>` line it prints records the loss and lets the erasure complete (B21).

The number is the longest time any copy of the key directory is kept, counted from when a backup finishes (add the duration of your longest backup run); 35 above is an example, not a default. A value that is not a non-negative integer counts as not declared.

Find it: `rg -n 'kms_key_backup_retention_days|backups_disabled' config lib test`

Why: an erasure is final for live data at once and is complete for every copy only when the last backup holding the key has expired; the product says which of the two is true instead of claiming both.
If skipped: the post-shred oracle checks `backup_pitr` and `kms_attestation` report "retention not declared" for every erased subject; nothing is destroyed or kept differently.
(CHANGELOG: "Changed: the key store says whether it is healthy, and when an erasure is complete with respect to its backups")

### B19. An account without a mail service, and a demo account

**Operator part.** The agent adds the three mix tasks and the `setup` alias to the app; the person runs the commands on the deployment (creating an account, setting a password) and, for a deployment that sends no mail, sets `config :samen_core, :mail_declared_none, true` (a generated app sets it with `MAIL_PROVIDER=none`, step B16).

<!-- applies: every -->

The kernel has one function that makes an account that is ready to sign in with no mail and no code (`Samen.Identity.AccountCreate`), and commands over it and over the reset path's own password change. An upgraded app gets them by adding what a freshly generated app has:

1. `lib/mix/tasks/<app>.account.create.ex`, `lib/mix/tasks/<app>.account.password.ex` and `lib/mix/tasks/<app>.demo.account.ex`: copy them from a freshly generated app (step A5; recommended), or from the golden files in `samen_core/test/fixtures/templates_golden/web/lib/mix/tasks/` with `Acme` replaced by the task module name and `acme` by `<app>`. The task module is `Mix.Tasks.<Macro.camelize of the otp_app>` (not the app module): for the app module `GenflagEA` with otp_app `genflag_ea` it is `Mix.Tasks.GenflagEa`, and `mix genflag_ea.demo.account` finds nothing under `Mix.Tasks.GenflagEA`. Each runs `Mix.Task.run("app.config")` and `Samen.Identity.AccountBoot.start!/3` (the repo and the key store only; the application's supervision tree, endpoint and job queues are not started; it refuses where the server's boot would refuse) and calls `Samen.Identity.AccountCommand` with the identity resources of the app's `<App>.Operator` mount.
2. In `mix.exs`, the `aliases/0` function: `setup: ["ecto.create", "ecto.migrate", "<app>.demo.account --setup"]`. If the app already has a `setup` alias, add `"<app>.demo.account --setup"` as the last element of its list (after the migration step), and keep the elements it has. `--setup` makes the demo command act in development only, so `mix setup` run in production or test creates nothing.
3. The pages: the sign-up and "forgot password" pages, the code page and the resend requests read `config :samen_core, :mail_declared_none` (default `false`). A deployment that sets it to `true` gets the sentence "This deployment sends no mail, so accounts and passwords are set by the administrator." on both pages, no form and no "send a new link or code" action, and `POST /signup`, `POST /reset`, `POST /verify/resend` and `POST /verify/code/resend` that create, mint and send nothing. Nothing changes while the flag is false. The team invitation form is covered too (step B22).

What the person runs, from the app's checkout (add `MIX_ENV=prod` and the production environment on a deployment). `mix <app>.account.create <email> [--name NAME] [--org ORG_NAME] [--password-stdin]` makes an owner account and prints a generated password once; with `--password-stdin` the password is the first line of standard input: pipe it in (there is no prompt). `mix <app>.account.password <email> [--password-stdin]` sets a new password for an existing account and signs every session of it out; a page that is open stays connected until it next loads. `mix <app>.demo.account` makes `demo@example.com` with a generated password; `--new-password` sets a new one. On a packaged release of a `--deploy` app the same commands are functions of `<App>.Release`, called as `bin/<app> eval '<App>.Release.account_create(["ada@example.com", "--org", "Acme"])'` (step B23). Elsewhere make accounts with the mix tasks from the app's checkout, with the same production variables and the same key directory the server uses. On an address that was not confirmed the password command confirms it and removes its second factor, as a completed reset does (the administrator who runs it vouches for the address); a confirmed account keeps its second factor.

Find it: `rg -n 'defp aliases' -A8 mix.exs`

Why: without a mail service nobody can receive the sign-up code, so a person testing the software could not sign in at all.
If skipped: `mix setup` does not create the demo account, and a deployment that sends no mail has no way to make an account or set a password.
(CHANGELOG: "Added: an account without a mail service, and a demo account")

### B20. The person who runs the deployment can sign in to the operator console

**Operator part.** The agent changes the authority function, the config and the router; the person runs `mix <app>.operator.create <email>` once on the deployment.

<!-- applies: `operator_authority|samen_operator_routes` in lib config -->

The operator authority is one function over the framework sign-in session, and one command makes the first operator. An app generated from an older template has an authority that reads only the legacy `samen_current_user` session key (which the framework sign-in clears) and refuses everyone once sign-in is enforced.

What the agent changes:

1. `config/config.exs`: `config :<app>, :operator_authority, {Samen.Web.Operator.Authz, :operator_org_member_role, [:<app>, <App>.Operator]}` (replacing `{Samen.Web.Operator.Authz, :dev_operator_role, [:<app>]}`). The key `config :<app>, :operator_org_id, "<uuid>"` must be there (a generated app has it); the authority reads it.
2. `lib/<app>_web/router.ex`: the pipeline `plug(Samen.Web.AuthGate, otp_app: :<app>, namespace: <App>.Operator)`, and in the `samen_operator_routes` labels `operator_authority: {Samen.Web.Operator.Authz, :operator_org_member_role, [:<app>, <App>.Operator]}` and `identity_namespace: <App>.Operator`. Without `identity_namespace` on the operator mount the console reads the legacy key, not the person who signed in.
3. `lib/mix/tasks/<app>.operator.create.ex`: copy it from a freshly generated app (step A5; recommended), or from the golden file `samen_core/test/fixtures/templates_golden/web/lib/mix/tasks/acme.operator.create.ex.golden` with `Acme` replaced by the task module name and `acme` by `<app>` (the task module is `Mix.Tasks.<Macro.camelize of the otp_app>`, as in step B19). It needs the account commands of step B19.

What the person runs, once, from the app's checkout (with `MIX_ENV=prod`, the production variables and the same key directory the server uses; on a `--deploy` app the key directory of Operator TODO 1 must be in place first; on a packaged release use `bin/<app> eval '<App>.Release.operator_create(["<email>"])'`, step B23): `mix <app>.operator.create <email> [--password-stdin]`. It makes the operator organisation when it does not exist (the id of `:operator_org_id`). For an address with no account it makes an account that belongs to the operator organisation and to no other and prints a generated password once (or reads the first line of standard input); the person signs in on the normal sign-in page and lands on `/operator/accounts`. For an address that already has an account it adds the membership and keeps the password and every other membership; that account's open sessions reach the console at their next request, with no new sign-in. An account whose address nobody proved (with a password or without one) is refused with one line (set its password with `mix <app>.account.password <email>`, which proves the address and retires the identities bound before it, and run the command again). A suspended membership of the operator organisation is refused and not changed. Run again for the same address, or for an owner or admin of the operator organisation, it says the address is already an operator and changes nothing. Nobody who is not an owner or admin of that organisation reaches the console, whatever their role elsewhere; removing or demoting the membership stops the next request or action, including the next event, patch or server-driven message of a page that is already open (a replay player's tick included).

Find it: `rg -n 'operator_authority|AuthGate|operator_org_id' config lib`

Why: the operator console is where the person who runs the deployment sees the accounts; with sign-in enforced they need a way in.
If skipped: nobody can open the console on the deployment (the old authority refuses everyone once sign-in is enforced; the new one refuses everyone until `mix <app>.operator.create` has run). A router that does not name `identity_namespace` on the operator mount keeps refusing a person who signed in through the framework.
(CHANGELOG: "Added: the person who runs the deployment can sign in to the operator console")

### B21. When a key is gone for good: record it, finish the erasure

**Operator part.** The agent adds the three key store mix tasks to the app (and, on a `--deploy` app, the three `<App>.Release` functions); the person runs them on the deployment only when keys are lost for good (`mix <app>.kms.report` or `bin/<app> eval '<App>.Release.kms_report([])'`, then the `kms.accept_lost_keys --count <n> --set <digest>` line it prints), and the person runs the index migration of sub-step 2 in a quiet window.

<!-- applies: no `DatabaseBacked` in config -->

An erasure whose key is missing from the key store while the person's vaulted data is live is refused (`{:error, {:kms_key_missing, live_rows}}`, B18); the first way out is to restore the key directory (D20, A9) and restart. When the key is gone for good (no backup holds it),
there is a second way out: record the loss, then run the erasure again. An upgraded app gets the commands by adding what a freshly generated web app has: `lib/mix/tasks/<app>.kms.report.ex`, `lib/mix/tasks/<app>.kms.accept_lost_keys.ex` and
`lib/mix/tasks/<app>.kms.reshred.ex`, copied from a freshly generated app (step A5; recommended) or from the golden files in `samen_core/test/fixtures/templates_golden/web/lib/mix/tasks/` with `Acme` replaced by the task module name (the camelized otp_app,
as in B19) and `acme` by `<app>`. Each runs `Mix.Task.run("app.config")` and `Samen.Identity.AccountBoot.start!/3` (the repo and the key store only; it refuses where the server's boot would refuse) and calls `Samen.Kms.Reconcile.command/4`.

1. The three task files above.
   On a `--deploy` app built as a release (which has no Mix), also `lib/<app>/release.ex` with `kms_report/1`, `kms_accept_lost_keys/1` and `kms_reshred/1` (copied as in B23 step 2): each takes the arguments of its mix task as a list of strings and runs the same `Samen.Kms.Reconcile.command/4` through `Samen.Identity.AccountBoot.run_command!/4`.
2. An index that serves the count of subjects recorded lost (`/readyz`, `mix samen.doctor --db` and the start-up log read it). A freshly generated app has it in its vault migration; an upgraded app adds a migration, with a version later than your newest, on the large `pii_vault` table without blocking writes:

```elixir
defmodule <App>.Repo.Migrations.PiiVaultKeyLostIndex do
  use Ecto.Migration
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create_if_not_exists(index(:pii_vault, [:subject_id], where: "state = 'key_lost'", name: :pii_vault_key_lost_index, concurrently: true))
  end

  def down, do: drop_if_exists(index(:pii_vault, [:subject_id], name: :pii_vault_key_lost_index, concurrently: true))
end
```

What the person runs, from the app's checkout (add `MIX_ENV=prod` and the production environment on a deployment):

    MIX_ENV=prod mix <app>.kms.report
    MIX_ENV=prod mix <app>.kms.accept_lost_keys --count <n> --set <digest>
    MIX_ENV=prod mix <app>.kms.reshred --count <n> --set <digest>

On a packaged release of a `--deploy` app, the same three commands are functions of `<App>.Release`, run as a one-off `bin/<app> eval` with the production variables of B23 set (`remote` and `rpc` print a refusal and the node keeps running):

    bin/<app> eval '<App>.Release.kms_report([])'
    bin/<app> eval '<App>.Release.kms_accept_lost_keys(["--count", "<n>", "--set", "<digest>"])'
    bin/<app> eval '<App>.Release.kms_reshred(["--count", "<n>", "--set", "<digest>"])'

The report prints the line to run in the form of the command that printed it: `mix <app>.kms.accept_lost_keys --count <n> --set <digest>` under Mix, the `bin/<app> eval '<App>.Release.kms_accept_lost_keys([...])'` line on a release. The exit codes are the mix tasks'.

`kms.report` lists the subjects whose vault rows are live while a healthy key store that is there has no key for them, by id only, with the number, the digest of the listed set and the exact `accept_lost_keys` line to run (and the `reshred` line for erased subjects whose key file came back). `kms.accept_lost_keys` and `kms.reshred` act only when `--count` and `--set` equal the number and the digest of the set they compute inside the run, under a lock (a second run at the same time changes nothing); any other number or digest, or either missing, changes nothing, prints the computed number, digest and ids and the exact line, and exits with code 1. When `accept_lost_keys` acts, those subjects' rows become `key_lost` (the ciphertext is kept and never decrypted), one audit event records the count and the ids, and an erasure of such a subject then completes with the outcome `key_lost` (never `shredded`: this system did not destroy that key, and a copy of it may exist in a backup). That holds when the app wrote new data for the subject under a new key in between (the new key is tombstoned, every row is sealed, the outcome is still `key_lost`, and the report says how many rows were under the key recorded lost) and for every later erasure of the same subject: a subject with any earlier `key_lost` report stays `key_lost`, is never `erased?`, and the oracle's key attestation keeps its named non-pass. A store that is unhealthy, unknown or not there (no `master.key` or `subjects/`, in any environment): `kms.report` prints `NOT USABLE`, lists nothing as lost and exits 0, and the two writers refuse with exit 1. `kms.reshred` shreds again the key of a subject whose erasure completed as `shredded` or `key_lost` and whose key file a restored backup brought back; a sealed row is never read and a new write for such a subject is refused while its key file is back. `mix samen.doctor --db`, `/readyz` (a body line; the status does not change; the count is read by a background refresh, so a node that has just started shows no line until its first refresh, and says `UNKNOWN` after a failed one) and the start-up log (one line, written from a background task) show how many subject keys are recorded lost. For a subject recorded lost, the report says only that a key is present now: it does not say whether it is the original or one made for new data, and nothing acts on it.

Find it: `ls lib/mix/tasks | rg 'kms'` and, on a `--deploy` app, `rg -n 'def kms_' lib/<app>/release.ex`

Why: without it an erasure whose key can never be restored stays pending forever, and the person's other data (plain columns, files, blind-index tombstones, custom bags, transcripts) is never cleared.
If skipped: nothing changes while no key is lost; when one is, the erasure of that subject stays refused and there is no command to record the loss.
(CHANGELOG: "Added: record a lost key store key for good, and finish an erasure whose key is gone")

### B22. A teammate joins by a mailed invitation, or by a server command when there is no mail

**Operator part.** The agent adds the task file and the three identity resources to the app's own invitation calls; the person runs `mix <app>.member.add` on a deployment that sends no mail, and on no other.

<!-- applies: `:samen_web` in mix.exs -->

An invitation proves the address it was mailed to: the account goes to the person who holds the mailbox. An upgraded app changes:

1. `lib/mix/tasks/<app>.member.add.ex`: copy it from a freshly generated app (step A5; recommended), or from the golden file `samen_core/test/fixtures/templates_golden/web/lib/mix/tasks/acme.member.add.ex.golden` with `Acme` replaced by the task module name and `acme` by `<app>` (the task module is `Mix.Tasks.<Macro.camelize of the otp_app>`, as in step B19). It needs the account commands of step B19.
2. Code of your own that calls `Samen.Identity.Invite.accept/3` (a custom accept page or controller, a test helper): its `mods` map must also hold `auth_token`, `user_identity` and `session` (the `<App>.Operator` resources of the same names). An accept for an address whose account was never confirmed needs them, as the reset does; without them that accept is `{:error, :identity_mods_missing}` and writes nothing. It should also pass `on_sessions_revoked`, the call the framework uses: `Map.put(mods, :on_sessions_revoked, &Samen.Web.Auth.SessionSockets.disconnect(conn, &1))` with the `conn` of the request; the accept of an unconfirmed account revokes that account's sessions, and this closes the LiveView sockets those sessions hold open. The framework's own pages and the generated router need no change: no route is added.
3. Code of your own that calls `Samen.Identity.Invite.create/3`: it answers one of `{:error, :mail_declared_none | :no_mail_service | :provider_refused | :already_member | :suspended_member | :already_invited | :sent_not_recorded}` besides a policy refusal, and returns `{:ok, invitation, raw_token}` only after the mail was sent. The token is for the mail: do not show it to the inviter.

What changes for the people who use the app. The accept page says which of three cases the link is in. An address with no account sets a password and gets a confirmed account. An address whose account is confirmed sees a page that names the organisation and a Join button, and joins with no password when it presses it (opening the link joins nobody, so a mail scanner that fetches it changes nothing); nothing else of the account changes. An address whose account was never confirmed (it has a password or it came from an identity provider) is asked for a NEW password: the accept replaces the old password, retires every identity bound before it and signs out every session and closes the LiveView sockets those sessions hold open, as a password reset does, and then adds the membership; the earlier password never signs in again. An invitation is pending only once its mail was sent: a row whose send was refused or failed is `send_failed`, and one whose send never answered is `sending`; neither can be accepted, and the settings list shows them with a Resend button. A resend revokes the earlier tokens of the address. The inviter is never shown the link. A send whose mail went out but could not be recorded says so (the row stays unacceptable and can be sent again). Two creates for one address in one organisation run one after the other. Each cause of an invitation that was not sent has its own message: no mail service declared, none configured, the provider refused, the rate limit (20 sends an hour per inviter, 50 per organisation, `invite_inviter` and `invite_org` in `config :samen_web, Samen.Web.RateLimit, limits: %{}`), an address that already is a member, a suspended member (an invitation never reactivates a membership: the invitation is refused at send and a token of such a person at accept), an address that already has a pending invitation. The profile an accept writes for an account that already exists lists the registered address, so auth mail reaches the person in the new organisation. Two joins of one credential into one organisation, from an accept and a server command in any mix, write one membership. A deployment that sends no mail (`:mail_declared_none`) shows no invitation form, the posted request does nothing, and the administrator adds people with the command below.

What the person runs, on a deployment that sends no mail (from the app's checkout, with `MIX_ENV=prod`, the production variables and the same key directory the server uses; on a `--deploy` app the key store of Operator TODO 1 must be in place first; its packaged release has the command as `Release.member_add/1`, step B23): `mix <app>.member.add <email> --org <slug-or-id> --role <role> [--password-stdin]`. An address with no account gets an account that belongs to that organisation and to no other, with a generated password printed once (or the first line of standard input); an address whose account is confirmed gets the membership and keeps its password, identities and other memberships; an account whose address is not confirmed is refused with one line (set its password with `mix <app>.account.password <email>`, which proves the address, and run the command again); a suspended membership is refused and not changed; an active membership is told so and nothing changes. The role is required. The command grants any role below `owner`; `--role owner` is accepted only when it is given explicitly and the organisation has no active owner (no one in the app can grant owner); the check and the write run under one lock on the organisation. The audit rows say `by=server_command`.

Find it: `rg -n 'Invite\.(create|accept|preview)' lib test`

Why: accepting an invitation proves the address it was mailed to, an invitation is pending only once its mail was sent, and a deployment that sends no mail adds a teammate with one command.
If skipped: a custom accept page that does not pass the three resources cannot accept an unconfirmed account's invitation, and a deployment that sends no mail has no way to add a person to an organisation.
(CHANGELOG: "Changed: a teammate joins by a mailed invitation, or by a server command when there is no mail")

### B23. The first operator and the first account on a packaged release

**Operator part.** The agent changes `config/runtime.exs` and `lib/<app>/release.ex`; the person sets `SAMEN_KMS_KEY_DIR`, creates the key once and runs one `bin/<app> eval` command for the operator and one for each account.

<!-- applies: `DATABASE_URL` in config/runtime.exs -->

A `--deploy` app built as a release (`MIX_ENV=prod mix release`) has no Mix, so the mix tasks of B19 and B20 cannot run there. The release carries the same commands as functions of `<App>.Release`, and its key store is the file-backed one whose directory `SAMEN_KMS_KEY_DIR` names.

What the agent changes:

1. `config/runtime.exs`: only while it still selects `Samen.Kms.AwsKmsDynamo` (an app that selects any other adapter keeps it, and skips this item; if it selects `Samen.Kms.FileBacked` already, it has what the item gives): in the `--deploy` part, delete the reads of `SAMEN_KMS_KEY_ID` and `SAMEN_KMS_REGION`, the `config :samen_core, Samen.Kms.AwsKmsDynamo, ...` block and the `aws_kms_dynamo_enabled` line, and put `config :samen_core, :kms_adapter, Samen.Kms.FileBacked` in their place. Nothing else reads the removed variables.
2. `lib/<app>/release.ex`: copy it from a freshly generated `--deploy` app (step A5; recommended), or from the golden file `samen_core/test/fixtures/templates_golden/web_api_deploy/lib/acme/release.ex.golden` with `Acme` replaced by the app module and `acme` by `<app>`. It adds `account_create/1`, `account_password/1`, `demo_account/1`, `operator_create/1`, `member_add/1` and `account_connect/1` (step B27) next to `migrate/0`, and `kms_report/1`, `kms_accept_lost_keys/1` and `kms_reshred/1` (the key store commands of B21, run through the same boot and with the same refusal). Each takes the arguments of its mix task as a list of strings and goes through `Samen.Identity.AccountBoot.run_command!/4`: a one-off `bin/<app> eval` starts the repo and the key store (`start!/3`; no endpoint, no job queues), runs the same `Samen.Identity.AccountCommand` function as the task, and ends the VM with the command's exit code when it is not 0; called any other way (`remote`, `rpc`) it prints a refusal and raises, and the node keeps running.
3. `docs/runbooks/deploy.md`: copy it from a freshly generated app.

What the person runs, on the packaged release, with the production variables of the runbook set (`DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST`, the mail setting and `SAMEN_KMS_KEY_DIR` naming a directory owned by the user the app runs as, mode `0700`; `eval` evaluates `config/runtime.exs`, so all of them are needed), and the `:aud_event_app_role` of the runbook's Operator TODO 3 set in `config/prod.exs` before `mix release` builds the release (it is compile-time config; the first migration needs it). For a new deployment with no vaulted data, once:

(`<key_dir>` is the directory `SAMEN_KMS_KEY_DIR` names)

<!-- drill:kms-container:new-release begin -->

    bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!("<key_dir>")'
    bin/<app> eval '<App>.Release.migrate'

<!-- drill:kms-container:new-release end -->

An app that already stores vaulted data copies its existing key directory in instead (step A9). Then:

<!-- drill:kms-container:accounts begin -->

    bin/<app> eval '<App>.Release.operator_create(["ada@example.com"])'
    bin/<app> eval '<App>.Release.account_create(["grace@example.com", "--org", "Acme"])'

<!-- drill:kms-container:accounts end -->

When a key is gone for good, the key store commands of B21 run from the same binary: `bin/<app> eval '<App>.Release.kms_report([])'`, then the `kms_accept_lost_keys` line it prints.

A new password for an account, and the demo account (a normal owner account: remove it or change its password before real use): `bin/<app> eval '<App>.Release.account_password(["grace@example.com"])'` and `bin/<app> eval '<App>.Release.demo_account([])'`. Each prints a generated password once to standard output; the person signs in on the normal sign-in page. Run again for the same address, `operator_create` says the address is already an operator (exit code 0) and `account_create` says the address already has an account (exit code 1); nothing is written either time. With `SAMEN_KMS_KEY_DIR` unset or unusable a command exits non-zero, names the variable and writes nothing. The password of `account_create` and `operator_create` can be given on standard input: `printf '%s\n' "$PASSWORD" | bin/<app> eval '<App>.Release.account_create(["grace@example.com", "--password-stdin"])'`.

Find it: `rg -n 'FileBacked|AwsKmsDynamo' config/runtime.exs` and `rg -n 'def (account_create|account_password|demo_account|operator_create|member_add|account_connect)' lib/<app>/release.ex`

Why: a person who deploys the packaged release makes the first operator and the first account with one `bin/<app> eval` command each, without Mix and without mail, on the file-backed key store.
If skipped: the release keeps the key store its `config/runtime.exs` selects, and has no account command.
(CHANGELOG: "Added: the first operator and the first account on a packaged release")

### B24. The database and its key store belong together

**Operator part.** The agent adds the migration, the `kms.bind` task and (on a `--deploy` app) `Release.kms_bind/1`; the person applies the migration with the others, restarts the app and, on a deployment that already holds vaulted data, runs `mix <app>.kms.bind` (the dry run) and then the line it prints, once, after recording any lost key (`kms.report`, `kms.accept_lost_keys`).

<!-- applies: every -->

The database records the identity of the key store it was bound to. On a bound database a key directory that is a valid store of ANOTHER database (a fresh `create_master_key` directory, staging's directory, a laptop checkout) is refused by name before it can do harm; a database that is not bound yet compares nothing until `kms.bind` binds it (a database whose vault holds no row is bound by its first key). The identity is an HMAC of a fixed label under `master.key` (hex): it is not computable without the key and reveals nothing of it. It is kept in one row of `kms_store_binding`.

What the agent changes:

1. `priv/repo/migrations/<version>_kms_store_binding.exs`, with a version later than your newest (a freshly generated app has it as `20260705010250_kms_store_binding.exs`):

```elixir
defmodule <App>.Repo.Migrations.KmsStoreBinding do
  use Ecto.Migration

  def up do
    create table(:kms_store_binding, primary_key: false) do
      add(:id, :integer, null: false, primary_key: true)
      add(:store_id, :string, null: false)
      add(:bound_at, :utc_datetime_usec, null: false)
    end

    create(constraint(:kms_store_binding, :kms_store_binding_one_row, check: "id = 1"))
  end

  def down, do: drop(table(:kms_store_binding))
end
```

2. `lib/mix/tasks/<app>.kms.bind.ex`, and the `binding: :report` option in the `Samen.Identity.AccountBoot.start!/3` call of `kms.report`, `kms.accept_lost_keys` and `kms.reshred`: copy the four from a freshly generated app (step A5; recommended) or from the golden files in `samen_core/test/fixtures/templates_golden/web/lib/mix/tasks/` with `Acme` replaced by the task module name and `acme` by `<app>`.
3. On a `--deploy` app, `lib/<app>/release.ex` gets `kms_bind/1` (copy it from the golden file of step B23) and `docs/runbooks/deploy.md` its new section (copy it from a freshly generated app).

How it behaves once the migration ran and the app restarted:

- A database with no vault row is bound by its first key (the first sign-up), to the store that made the key, provided the store holds `sys:bidx` when a blind-index value exists (otherwise the first key is refused and `kms.bind` is the way). The row is written in the transaction of the write that makes the key when there is one (an action's transaction); the key file itself is not transactional, so a first write that rolls back leaves a key in the store and no row, and the next first write binds to the same store.
- Every key the framework makes for a bound database is made in the store the database is bound to: the vault's subject keys, the blind-index key (`sys:bidx`) and the fleet keys ask the binding first. A mismatch returns `{:error, :key_store_mismatch}` and makes no key (a binding that cannot be read returns `{:error, :unavailable}`, and so does a production build with no `:vault_repo`). A node that has read a mismatch also writes nothing under a key it already holds: vault writes, the audit chain's subject payloads, fleet handles and erasures return `{:error, :key_store_mismatch}`. The node reads the binding at its start and again every 60 seconds while the state can still change, with or without a probe: a binding made after the start is learned within one TTL, and until then these writes consult the earlier state. An adapter that has no identity (`Samen.Kms.AwsKmsDynamo`, `Samen.Kms.InMemory`) has no binding, and a database that holds vault rows and is not bound yet is not compared: for those a key is made as before.
- Where a mismatch is refused: key creation and the key store commands (`kms.report` says `NOT USABLE` and lists nothing as lost; `kms.accept_lost_keys`, `kms.reshred` and `kms.bind` refuse) refuse in every environment. The production start refusal runs in `Samen.Schema.Status.checked`, the pipe of step C11, which the generated `application.ex` calls after its supervision tree has started; it stops that tree and raises, naming the first 8 hex digits of both identifiers and the remedy. The account commands refuse in production. Outside production a start warns, names the key directory in use and says that the way to start over is to reset the development database (`mix ecto.drop`, then `mix setup`). A database that cannot be read at start stops the start too.
- The remedy for a mismatch is to point `SAMEN_KMS_KEY_DIR` at the directory this database was bound to, or restore that directory from its backup. No command binds a database to a key store that does not hold its keys. Moving the keys to the managed key store and back (steps D42 and D43) changes the row of a bound database, after it compared every key; no other command does. The `master.key` of a key directory is not rotated. A copy of the bound directory is the same store (same `master.key`, same identity): a stale copy refuses nothing, and the keys made after the copy was taken show in `kms.report` as missing, so compare with the current directory before recording a loss.
- A deployment that was running before this step has vaulted data and no row. It starts and serves as it did; `/readyz` (a body line `kms_store: NOT BOUND ...`; the status does not change; a node shows no line until its first read has finished), `mix samen.doctor --db` (the row `kms_store_binding`) and the start-up log say `key store not bound`. Until the migration ran the same places say the migration is not applied (`kms_store: NOT AVAILABLE`), and nothing is bound or compared.
- While the database is not bound, `kms.accept_lost_keys` and `kms.reshred` work as they did before this step (B21), with one added rule: the key store must show it holds this database's keys. A live subject's key must be present AND decrypt one of that subject's vault values (the vault's own decrypt path; nothing of the value is shown or kept; at most 1,000 live subjects are looked at). `kms.report` prints `keys present for X of N live subjects` before any list. When no live subject's key is present (a fresh directory, or a total loss), the report says `this key store holds no key of this database` and `kms.accept_lost_keys` refuses unless the line carries the extra consent for a total loss: `--count N --set DIGEST --store-holds-no-key`. A present key that does not decrypt is another database's key store: both commands refuse and no consent overrides it. `kms.reshred` has no total-loss form (a store that holds nothing has nothing to destroy) and, with no live subject, says to bind first.
- The order for a deployment that has lost keys: `kms.report`, then `kms.accept_lost_keys --count N --set DIGEST` (the line the report prints), then `kms.bind`. The bind needs the key of every live subject; subjects recorded lost are not live.
- A key store adapter that has no identity has no binding: every surface says `not supported`.

What the person runs, from the app's checkout (add `MIX_ENV=prod` and the production environment on a deployment) after `mix ecto.migrate`:

    MIX_ENV=prod mix <app>.kms.report
    MIX_ENV=prod mix <app>.kms.bind
    MIX_ENV=prod mix <app>.kms.bind --count <n>

On a packaged release the bind is:

<!-- drill:kms-container:bind begin -->

    bin/<app> eval '<App>.Release.kms_bind([])'
    bin/<app> eval '<App>.Release.kms_bind(["--count", "<n>"])'

<!-- drill:kms-container:bind end -->

`kms.bind` without arguments is the dry run: it attests the key of EVERY live subject and, when all are present, prints the exact line with the number of live subjects (it exits 1 and binds nothing either way; with a key missing it says how many and names the order above). With `--count` equal to that number it binds, and only when the key store is healthy, the key of every live subject is present, one live value decrypts under the store (otherwise it refuses as another database's key store) and the live subjects at the lock are the ones that were attested: the keys are attested page by page before the command takes its lock, so a large deployment holds neither a long transaction nor the lock for the scan; under the lock the ids of the live subjects are read again (no key store call) and their digest and number must equal the attested ones, else the run stops, changes nothing and says to run it again, and the binding row and its audit event (`key_store_bound`) are written in one transaction. A key destroyed between its attest and the lock is not seen. `--count 0` is refused while any subject is live. With no live subject at all, the bind also requires that the key store holds what the database already depends on: when a registered blind-index column holds a value (or the database cannot say), `sys:bidx` must be present. Run again it says the database is already bound and exits 0; for a database bound to another store it exits 1 and says there is no re-bind.

Find it: `ls lib/mix/tasks | rg 'kms.bind'` and `ls priv/repo/migrations | rg 'kms_store_binding'`

Why: a database started against another valid key directory would otherwise report every subject as lost, or make new keys in a store that does not hold the old ones.
If skipped: nothing refuses a key directory that belongs to another database, and the surfaces above say nothing about it.
(CHANGELOG: "Added: the database and its key store belong together")

### B25. The app has a record screen: `/records`

**Operator part.** The agent edits the router and the authored resource and writes the index migration in development; the person runs that migration against production data, planned with part F, as in step C5.

<!-- applies: `:samen_web` in mix.exs -->

A generated app serves `GET /records`: a table of its authored `Vertical.Record` (every public and vault-routed attribute, newest first, 25 a page), a create form with the same fields (a real `method="post"` form: it works without JavaScript, and posts to `POST /records`), and archive and restore. The organisation and the person acting come from the sign-in, never from a form value; a person below `:member` sees the table without the form. The screen serves a resource only when it is a resource of the mounted domain, has an `org_id` attribute, is organisation-scoped (an authorizer whose policy names `Samen.Policy.OrgScope`), is not framework-internal, and declares `keyset_sort: :inserted_at`; any other resource mounted there serves nothing. An upgraded app changes:

1. In the router, inside the tenant `scope "/"` that holds the other `samen_*_routes` lines, add one call with the same `@current_org_labels` map the other tenant mounts carry:
   `samen_records_routes(:records, MyApp.Vertical, resource: MyApp.Vertical.Record, repo: MyApp.Repo, labels: @current_org_labels)`.
   The router's `:browser` pipeline must hold `plug(:protect_from_forgery)` (a generated one does): the create form carries the token and the POST is refused without it.
2. In `lib/<app>/vertical.ex`, add `keyset_sort: :inserted_at` to the `use Samen.Resource` call of `MyApp.Vertical.Record`. Then run `mix samen.gen.indexes` (step C5) in development: it writes one migration that builds the `(org_id, inserted_at, id)` index. The old index stays until a follow-up migration drops it once `mix samen.verify.indexes` is green. The person runs the migration on the deployment as C5 describes.

Find it: `rg -n 'samen_records_routes|keyset_sort' lib test`

Why: a person who signs in to the app can create and read a record in it, and its secret is a vault token at rest, in clear for the person's own organisation.
If skipped: `GET /records` is a 404 and the app has no screen for its authored resource.
(CHANGELOG: "Added: a record screen for a governed, organisation-scoped resource")

### B26. Code that opens an account passes the operator person

<!-- applies: `open_account|samen_operator_write` in lib test -->

The agent edits the app's own code and tests; nothing is done on the running deployment.

The operator console lists the organisations that signed up, next to the ones the operator opened. Opening an account is audited in the transaction that writes it, and the audit row names the operator person who did it. An upgraded app changes:

1. Code of your own that calls `Identity.Org` `:open_account` (a custom operator page, an import, a test helper): its changeset context must carry `samen_operator_id`, the signed-in operator person's id, as well as `samen_operator_write: true`. A changeset with no operator id is refused. The operator console's own form needs nothing: it runs `Samen.Web.Operator.Accounts.open/4`, which passes both.
2. Code of your own that reads the operator's accounts through `Samen.Web.Operator.Reads` takes the signed-up organisations too; `Samen.Web.Operator.Reads.account_names/2` (the tenant plane's org directory) keeps the organisations the operator opened.

Find it: `rg -n 'open_account|samen_operator_write' lib test`

Why: an account opened with nobody on record is not opened, and the operator sees every organisation on the platform in one list.
If skipped: a call to `:open_account` that carries no operator id is refused with an error on `org_id`.
(CHANGELOG: "Changed: the operator's account list shows every organisation, and \"New account\" works without JavaScript and invites the owner")

### B27. An app without sign-in: mount it, and give the people it has a password

**Operator part.** The agent adds the routes and the config; the person gives each user a sign-in on the deployment, after the new release has started: a dry run, then the same line with `--apply`.

<!-- applies: `:samen_web` in mix.exs and no `samen_auth_routes` in lib or `account_connect` in lib -->

**When this applies.** Your router has no `samen_auth_routes` (`rg -n 'samen_auth_routes' lib`), as an app generated at v0.1.0. Do it before step B13.

1. In `config/config.exs`: `config :<app>, auth_required?: config_env() == :prod`.
2. In the router, above the first pipeline, the labels every tenant mount of the framework takes, and in the browser scope the pages of
   sign-in, the wizard, the landing page and the settings:

   ```elixir
   @current_org_labels %{authn: {:app_env, :<app>, :auth_required?}, identity_namespace: <App>.Operator}

   samen_session_routes(namespace: <App>.Operator, repo: <App>.Repo, labels: @current_org_labels)
   samen_auth_routes(namespace: <App>.Operator, repo: <App>.Repo, labels: %{tenant_landing: "/home"})
   samen_onboarding_routes(<App>.Operator, repo: <App>.Repo, labels: @current_org_labels)
   samen_home_routes(<App>.Operator, repo: <App>.Repo, labels: @current_org_labels)
   samen_settings_routes(:settings, <App>.Operator, repo: <App>.Repo, labels: @current_org_labels, spine_totp: true, spine_sessions: true)
   ```

   Lines you copy from the router of the reference app name `Samen.Scopes.Primitives` for notifications and flags. In an app that keeps its
   own Primitives module, those two stay `<App>.Primitives`.
3. Pass `labels: @current_org_labels` to the tenant mounts you have (step D3), and put the operator console behind the gate (step B20).

4. `lib/<app>/release.ex` needs `account_connect/1`, and the checkout `lib/mix/tasks/<app>.account.connect.ex`: copy both from a freshly
   generated app (step A5), or from the golden files that steps B22 and B23 name, in the same directories.

The person, on the deployment, once the new release runs. The users of before have no password. `account_connect` gives one to the user the
person already has, so the role, the history and the API keys stay. (`member_add` is for a person the organisation does not have yet: it makes
a new user.) For each person:

5. The dry run. It changes nothing and names the user it found, by id and role:

   ```
   bin/<app> eval '<App>.Release.account_connect(["ada@example.com", "--org", "<organisation id>"])'
   ```

   It refuses, and says why, unless exactly one user of the organisation has the address in the profile. When two have it, or when the
   profile has no address, add `"--user", "<user id>"`. A user who has a sign-in, one with no active membership and an erased one are refused.
   Then the same line with `--apply`. It prints a password once, and never the address:

   ```
   bin/<app> eval '<App>.Release.account_connect(["ada@example.com", "--org", "<organisation id>", "--apply"])'
   ```

   A person who has a user in a second organisation gets the same line with that organisation: the password stays the one they have.
6. An organisation of before has no date for its first setup, so its owner meets the setup wizard. For organisations that are in use:
   `UPDATE uoo_org SET uoo_onboarded_at = now() WHERE uoo_onboarded_at IS NULL;`

**Check.** An owner of before signs in, lands on `/home` with the name of their organisation, and `/settings/privacy` opens.

Why: a production start of this release asks people to sign in. If skipped: nobody has a way in, and the owner of an organisation is a new
user without what the old one did. (Observed in the rehearsal, `scripts/upgrade_rehearsal.sh`.)

## C. Generators and migrations

Take a backup of the database first; the CHANGELOG names point-in-time recovery as the production control for the data
migrations. Do C1 to C7 in your development database and read what each prints, then plan the production run with part F.

Ecto runs migrations in version order and refuses two files with one version. The files you copy keep their reference
versions (all `<= 20261114120000`). Give every generator below its own `--timestamp`, later than your newest migration and at
least ten seconds apart (a generator that writes two files uses `ts` and `ts+1`). The examples use `20261201100000`,
`20261201100010`, and so on.

### C1. Find the schema gap

<!-- applies: every -->

The scopes you mount gained tables and columns after v0.1.0. With your app compiling (B done), compare the new resources with
your database:

    mix samen.catalog.dump --output /tmp/new.json
    jq -r '.tables[] | .table_name as $t | .fields[] | "\($t)|\(.column_name)"' /tmp/new.json | sort > /tmp/want.txt
    psql -At -F'|' "$DATABASE_URL" -c "select table_name, column_name from information_schema.columns where table_schema='public'" | sort > /tmp/have.txt
    comm -23 /tmp/want.txt /tmp/have.txt        # in a resource, not in the database: needs a migration
    comm -13 /tmp/want.txt /tmp/have.txt | awk -F'|' 'NR==FNR{t[$1];next} $1 in t' <(cut -d'|' -f1 /tmp/want.txt | sort -u) -
                                                # in the database, no longer in a resource: a column that left

A table that is in a resource and missing from the database shows as every one of its columns. Keep the output; C2 works through it.

Why: the CHANGELOG names some of these migrations (C3); this finds the rest. If skipped: reads and writes fail with
`undefined_column` or `undefined_table`, and a column that left a resource fails gate step 2 (`catalog_parity`) with `uncatalogued column`. (Observed in the upgrade test: a generated app
with Billing, Primitives and the operator Identity, Billing and Support mounts was missing 8 tables and 56 columns.)

### C2. Write the migrations for the gap

<!-- applies: every -->

Reference migrations for every scope are in `driftwood/priv/repo/migrations/` in the samen tree. They are written for driftwood's abbrevs and some contain driftwood-only blocks. For each
gap in the C1 output:

1. Find the reference migration that adds it (the table below lists the ones a generated app with the mounts above needed).
2. Copy it into `priv/repo/migrations/` keeping its version, replace driftwood's abbrevs with yours (the scope's `abbrevs:` map in
   `lib/driftwood/*.ex` against yours, resource by resource), `Driftwood.` with `<App>.`, and delete blocks for tables you do
   not have (the CRM `Opportunity` block of the money migration, for example). An abbrev also stands inside longer names, of columns
   (`pii_doc_...`), of indexes and of constraints (`los_session_dos_credential_id_fkey`), so replace it after an underscore too and
   search the result: `rg -n '_?\bd[a-z]{2}_|_d[a-z]{2}_' priv/repo/migrations`. A constraint that keeps driftwood's name works, and step D34 then
   refuses the table and names it.
3. Skip a migration for a scope you do not mount.

| Reference migration (version and name) | What it adds | Needed when |
|---|---|---|
| `20260720010000_add_api_key_expiry_fields` | key `expires_at`, `last_used_at` | an API-key table |
| `20260721020000_install_ash_money_extension` | the `money_with_currency` type | any money column |
| `20260721030000_h1_money_migration` | Price `unit_amount` (replaces cents and currency; data copy) | Billing Price |
| `20260721040000_mount_identity_credential_auth_token` | `credential`, `auth_token`, user `credential_id` | Identity |
| `20260721050000_mount_identity_session` | `session` | Identity |
| `20260721060000_add_org_max_concurrent_sessions` | org `max_concurrent_sessions` | Identity |
| `20260721070000_harden_identity_invitation` | invitation expiry, digest, bidx columns | Identity |
| `20260721080000_mount_identity_user_identity` | `user_identity` | Identity |
| `20260722010000_add_credential_totp_fields` | credential TOTP columns | Identity |
| `20260722020000_add_org_onboarded_at` | org `onboarded_at` | Identity |
| `20260722030000_widen_session_inserted_at_usec` | session timestamp precision | Identity |
| `20260722120000_add_invoice_tax_and_hosted_links` | invoice tax and hosted links | Billing Invoice |
| `20260723091000_notification_preference_digest_cadence` | notification preference digest columns | Primitives |
| `20260729210000_billing_plan_price_archivable` | `archived_at` on Plan and Price | Billing |
| `20260729250000_primitives_scope_archivable` | `archived_at` on File, Webhook, FeatureFlag | Primitives |
| `20260729280000_support_scope_operator_archivable` | `archived_at` on Support tables | Support |
| `20260729310000_mount_identity_login_failure` | `login_failure` | Identity |
| `20260807040100_add_operator_csat_survey_token` | `csat_survey_token` | operator Support |
| `20260925110000_add_usage_event_ledger` | `usage_event` | Billing |
| `20260926100000_usage_tally_reported_quantity` | `reported_quantity` on Usage | Billing |
| `20261005100000_entitlement_usage_limit` | entitlement `metric`, `limit` | Billing |
| `20261114120000_aud_event_default_partition` | `aud_event` DEFAULT partition | always |
| `20260925100000_driver_load_rollup_subject_id_text` | rollup `subject_id` becomes text | you have rollups |
| `20261006100000_ai_agent_cached_input_bucket` | agent cached-input bucket | you run the agent loop |
| `20261009100000_samen_replay` | replay tables (see B5) | you adopt replay |
| `20261114090000_samen_ai_model_call` | model-call trace table (see C10) | you mount `Samen.AI.Domain` |
| `20261114110000_work_task_crm_ref_indexes` | Work `Task` `crm_refs` expression indexes | you mount Work |
| `20261201200000_reveal_grant_expiry_index` | partial index on unrevoked `rvg_reveal_grant` rows by `rvg_expires_at` | you use reveal grants |
| `20261201300000_reveal_chain_sweep_indexes` | `rvl_reveal_audit (rvl_grant_id)` and a partial index on revoked `rvg_reveal_grant` rows | you use reveal grants |
| `20261210100000_widen_auth_token_inserted_at_usec` | auth-token mint timestamp precision (see C12) | Identity |

Two kinds of gap have no incremental migration to copy; write the migration yourself.

- Renamed columns. The Billing provider columns changed from `<abbrev>_stripe_<thing>_id` to `<abbrev>_provider_<thing>_ref`
  (customer, plan, price, subscription, invoice; `stripe_payment_intent_id` became `provider_payment_ref`), on every Billing mount
  including the operator one. Use `ALTER TABLE ... RENAME COLUMN`, one pair per table, with a `down` that reverses it.
- A column that left a resource. Ticket `tags` moved to the Tags scope. If you have tagged tickets, mount the Tags scope and
  copy `20260729120000_add_tags_scope` and `20260729140000_migrate_operator_ticket_tags_to_tag_scope` (and the tenant twin
  `20260729130000_migrate_ticket_tags_to_tag_scope` if you mount tenant Support) so the tags are copied. If the column holds no
  tags, drop it and its catalog row (`DELETE FROM fld_field WHERE fld_table_name = '<t>' AND fld_column_name = '<c>'`). Count the
  tagged tickets first and ask before dropping any data.

Also copy the other CHANGELOG-named migrations for scopes you mount that C1 did not show (it only sees missing columns, not
changed column types).

Why: the framework resources read these shapes. If skipped: the errors in C1. (CHANGELOG: "Host action required (existing hosts and
generated apps)", items 0 and 1; "Changed" with "BREAKING (pre-1.0): CRM Opportunity + Billing Price money columns"; "Removed" with
"BREAKING (pre-1.0): the CRM `Activity` resource is removed" and "the CMS `ContentVersion` resource is retired"; observed in the
upgrade test for the rest.)

### C3. Breaking data changes: money, CRM Activity, CMS versions

<!-- applies: `Samen\.(Scopes\.)?(Crm|Billing|Cms)\b` in lib config -->

Read this before you run the migrations from C2.

- `Opportunity.value` and `Price.unit_amount` are one `money_with_currency` column, replacing the integer-cents and currency pair.
  The migration copies the data and drops the old columns in one step. Reference: `20260721020000` and `20260721030000`.
- The CRM `Activity` resource is removed; its rows are copied into the Work `Task` table and its table dropped. Reference:
  `20260727170000_add_work_scope` then `20260728120000_migrate_activity_to_task`. There is no `down`; point-in-time recovery is the
  control.
- The CMS `ContentVersion` resource is retired. CMS `Page`, `Post` and `Block` are `versioned: :snapshot`; read history from
  `<Resource>.Version`. The old ledger held development data only.

(CHANGELOG: "Changed" with "BREAKING (pre-1.0): CRM Opportunity + Billing Price money columns"; "Removed" with "BREAKING (pre-1.0):
the CRM `Activity` resource is removed" and "the CMS `ContentVersion` resource is retired")

### C4. Reveal requests

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: every -->

    mix samen.gen.reveal_requests --no-approvals --timestamp 20261201100000

An app generated at v0.1.0 has no approvals engine, so pass `--no-approvals`; if your host configures
`config :samen_core, Samen.Approvals, approval_resource: ...` leave the flag off (or pass `--approvals-prefix <abbrev>`). It
writes two migrations: the `rvq_org_id` column, then a batched backfill and an index built `CONCURRENTLY`. A request whose state
cannot be derived stays `pending` and is counted in the migration output.

Why: the new `Samen.Reveal.RevealRequest` schema selects `rvq_org_id`. If skipped: every reveal read and write fails with
`undefined_column`. Without the flag and without an engine the task stops with
`no approvals engine configured; pass --approvals-prefix <abbrev> or --no-approvals`.
(CHANGELOG: "Fixed: kernel phase D, honest reads (approvals, reveal, delivery lookups, verifier inputs, mailbox, replay)")

### C5. Tenant keyset indexes

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: every -->

    mix samen.gen.indexes --timestamp 20261201100010

It writes one `CREATE INDEX CONCURRENTLY` migration of literal `{table, columns, name}` tuples over every org-scoped resource. On
large tables run it in a quiet window: each index builds without blocking writes but reads the table once. Add
`mix samen.verify.indexes` to your gate (step 13b of the reference `ci.sh`). Run the task on a migrated development database: it
lists only the indexes that database lacks, and writes nothing when none is missing.

Why: org-scoped pages are keyset pages that need an index led by `org_id`. If skipped: `mix samen.verify.indexes` fails naming
the missing index. (CHANGELOG: "Tenant indexes (ARCH-4)")

### C6. Unique token digests

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: every -->

Run F4 first, then:

    mix samen.gen.api_key_digest_unique --timestamp 20261201100020
    mix samen.gen.csat_token_digest_unique --timestamp 20261201100030

Run the second after the CSAT table exists (C2). If a table holds a duplicate digest the migration raises, names the table and
column, and deletes nothing; fix the duplicates and run it again. A task that finds no table writes nothing.

An app generated from 2026-11 on has the unique index of the API keys from its first migration, and the task writes nothing for it. Its
name is another one there, and step D34 takes it as it is.

Why: the key lookup assumes one row per digest. If skipped: a duplicate digest makes the lookup error (a 503). If the CSAT
migration runs before its table exists it fails with `relation "<abbrev>_csat_survey_token" does not exist`.
(CHANGELOG: "Fixed: hardening batch 3 (database TLS, API-key digest uniqueness, expired API keys)"; observed in the upgrade test)

### C7. API-key scopes

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: every -->

    mix samen.gen.api_key_scopes --timestamp 20261201100040

It writes a data migration that gives each existing key with empty scopes the authority its minter role already allowed:
`{"all": ["read", "write"]}` for owner, admin and member, `{"all": ["read"]}` for viewer. A key that already has scopes, or has no
known role, is not touched. It runs in batches of 5,000 rows and is safe to run twice.

Why: a key with empty scopes now authorizes nothing. If skipped: every key minted without scopes answers 403.
(CHANGELOG: "Changed: an API key's scopes are enforced, and a key with no scopes is refused")

### C8. Migrate and re-baseline

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: every -->

    mix ecto.migrate
    MIX_ENV=test mix ecto.migrate
    mix samen.catalog.dump --output schema.dict.json

Run the comparison from C1 again; both outputs must be empty. Commit `schema.dict.json`. If your app has the default JSON:API
surface run `mix samen.verify.api_contract --version v1` and read any structural break before updating `api_contract.v1.json`.

Why: the gate compares the committed dictionary with the compiled resources. If skipped: gate step 1b fails with
`schema.dict.json is stale`.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 1)

### C9. Catalog meaning

<!-- applies: every -->

1. Copy the new `ci.sh` from the reference app (it has the new steps), or add to yours, after the `schema.dict.json` drift check,
   `echo "--- step 1c: mix samen.verify.catalog_meaning"` and `mix samen.verify.catalog_meaning`.
2. Run `mix samen.verify.catalog_meaning --init` once and commit `catalog_meaning.baseline`. If your own text has a quality
   violation (under three words, a `vt_`, a restated name) `--init` still writes the file but exits 1; fix the text and run it
   again.
3. Describe your own resources and fields (`description:` on each attribute, `resource do description ... end`,
   `pii_attribute ... description:`); the reference app's `lib/<app>/vertical.ex` and `aggregate.ex` show the shape. Then run
   `mix samen.verify.catalog_meaning --shrink` and `mix samen.catalog.dump --output schema.dict.json`, and commit. `--shrink` removes
   the baseline when no entry is left; the check is strict from then on.
4. Scripts that call `mix samen.gen.resource` must pass `--description "..."`.

Why: generated apps now run the verifier. If skipped: nothing fails until you add the step; once added without a baseline it runs
strict and lists every undescribed table.
(CHANGELOG: "Added: generators emit described resources (ADR-043 §8a, A3)"; "Added: the catalog-meaning verifier (ADR-043 §8a, A2)")

### C10. Model-call traces (hosts that mount `Samen.AI.Domain`)

<!-- applies: `Samen\.AI\.Domain` in lib config -->

Every model call now carries a trace: a `[:samen, :ai, :model_call]` telemetry span and a `samen.ai.model_call` OpenTelemetry span, with
the org, the agent name, the model, three token counts, the duration and the outcome, and never a prompt, a completion, an actor id or
a vault token. A host that mounts `Samen.AI.Domain` can also keep one row per call, written when the call is made outside a database
transaction (a call made inside one is traced by event and span, writes no row and is counted by `[:samen, :ai, :model_call, :row_skipped]`).
The rows are kernel-written and read by an admin of the org through the resource's own read action; the resource is `internal: true`, so
no MCP tool reads it. To get the rows:

1. Add the delegate migration with the reference version `20261114090000` (it is in the C2 table). The version sits before the tenant
   keyset-index migration (`20261114100000`), the way `samen_replay` does, because a keyset migration generated by C5 with this domain
   mounted builds the table's index too and needs the table to exist:

       defmodule <App>.Repo.Migrations.SamenAiModelCall do
         @moduledoc "The model-call trace table (`ai_model_call`); the DDL lives in `Samen.AI.ModelCall.Migration`."
         use Samen.Migration

         def up, do: Samen.AI.ModelCall.Migration.up(__MODULE__)
         def down, do: Samen.AI.ModelCall.Migration.down()
       end

   A database that has already run later migrations still runs it: Ecto applies any migration it has not recorded.
2. Add `config :samen_core, :samen_ai_model_call_repo, <App>.Repo` to `config/config.exs`. It is read when `samen_core` compiles and
   again at run time, so recompile (`mix deps.compile samen_core --force`) after adding it.
3. Optional: `config :samen_core, Samen.AI.Trace, retention_days: 30`. The default is 30; boot raises outside 1..365. The host's boot
   installs the retention spec wherever the repo is set, and the daily sweep deletes rows past the window.
4. Run `mix ecto.migrate`, then `mix samen.catalog.dump --output schema.dict.json` as in C8, and commit it: the four text columns
   (`agent`, `provider`, `model`, `error_kind`) are flagged by `mix samen.verify.pii_classify` until the dictionary carries them. If
   your tests make model calls with the repo set, know that the Ecto sandbox is a database transaction: a call made inside one
   (a sandboxed test, or a write tool run in your own transaction) writes no row and emits `[:samen, :ai, :model_call, :row_skipped]`.
   A test that asserts a row runs unsandboxed (`Samen.TestSandbox.auto!/1`) and deletes what it wrote; never switch the write off.

What a host gets without the migration and the repo setting: the telemetry event and the span, and no row. Nothing fails, and
`Samen.AI.Trace.store_configured?/0` returns `false`. A host that does not mount `Samen.AI.Domain` has no table and needs nothing.

Find it: `rg -n 'Samen.AI.Domain' config lib`

Why: the rows are the record of a model call a host keeps after its telemetry sink rotates. If skipped: no row is stored, and nothing
else changes. (CHANGELOG: "Added: model-call traces")

### C11. The kernel schema delegate (every generated app)

**Operator part.** The person runs sub-steps 3 to 7 against the production database (the dry run, the grant report, the review of active reveal grants, `mix ecto.migrate` and the new database role); the agent writes the migration and the boot check (sub-steps 1 and 2).

<!-- applies: every -->

**This step is required.** A generated app now gets the kernel tables the framework code reads from one migration that calls the
framework's versioned schema (ADR-055), and an app whose `start/2` ends with the boot check (sub-step 2 adds it to an app generated
before this release) **refuses to boot** (in every environment) when its database does not have them, with a message naming the
component, the version the database has and the version the code needs, `mix samen.schema.status`, `mix ecto.migrate` and this
step. The same check stops the app when the database does not answer at boot. An app generated before this release has none of `osp_operator_suspension`, `aud_chain`,
`aqb_query_ledger`, `brl_reveal_ledger`, `brc_break_glass_anchor`, `imp_impersonation_session`, `whk_event`, `dlv_email_event`,
`dlv_suppression`, `mrr_revenue_rollup` and `paf_product_event_rollup` unless you copied their migrations by hand. The delegate
creates what is missing, adopts what already matches, converges the known historical shapes, and stops, listing the
differences, where a table differs in any other way.

**1. Add the migration.** `priv/repo/migrations/<timestamp>_samen_kernel.exs`:

       defmodule <App>.Repo.Migrations.SamenKernel do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :<app>, repo: <App>.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :<app>, repo: <App>.Repo)
       end

Timestamp: any version later than your newest migration, and not one that exists in another environment's
`schema_migrations`; if a teammate or another branch also adds one, use a fresh timestamp (the generator's own file uses
`20260705120000`, which is only right for an app generated from scratch). Do not set `@disable_ddl_transaction true`: the version
stamp must commit with the DDL, and the delegate refuses otherwise. The `down` carries no consent flag: see "Rolling back" below.

**2. Add the boot check to `lib/<app>/application.ex`.** An app generated after this release already ends `start/2` this way; an app
generated before it does not, and without the line it starts against a database that lacks the kernel schema. End `start/2` with:

       Supervisor.start_link(children, opts)
       |> Samen.Schema.Status.checked(<App>.Repo, Application.get_env(:<app>, :start_repo?, true))

(`children` is whatever list your `start/2` passes to `Supervisor.start_link/2`; a web app passes `repo_children ++ web_children`.)
`checked/3` stops the supervisor it is given and raises `Samen.Schema.NotReady` when the database is not at the version this release
needs; with `start_repo?` false it checks nothing.

Find it: `rg -n 'Supervisor.start_link' lib/<app>/application.ex`

**3. Run the dry run first, against the database you are about to migrate.**

       mix samen.schema.status

On a release without Mix, from the new release and with its environment:

       bin/<app> eval 'Application.load(:<app>); Ecto.Migrator.with_repo(<App>.Repo, fn repo -> Samen.Schema.Status.dry_run(repo) |> Samen.Schema.Status.format() |> Enum.each(&IO.puts/1) end)'

It describes the database as it is now. In a release that carries the migrations of C2 to C7 too, it says REFUSE for Primitives and Identity
until those have run, because it compares tables that they complete. Read its answer on a copy of the database, after `<App>.Release.migrate`
ran there (step D36); on the deployment run it again after the migration.

It reads the catalog and changes nothing. One line per group of tables, then the grants, then a verdict. Read each line:

| line | meaning | what to do |
|---|---|---|
| `absent -> will create` | the app has none of this group's tables | nothing; the migration creates them (and writes their catalog rows) |
| `matches the framework definition -> will adopt` | the tables exist and equal the framework's | nothing; they are left alone and recorded as yours |
| `known variant <name> -> will converge` | a historical shape the framework knows (the samen_core test host's Ecto-DSL `aqb_query_ledger`; an `aud_chain` built before TRUNCATE was guarded) | read the listed changes; the migration applies them in its own transaction, keeps every row, re-checks the result against the definition and only then stamps |
| `differs ... -> will refuse` | not a known shape; every difference is listed (`<table> column <name>: expected ..., found ...`, `<table> trigger <name> differs:` with the changed lines of its function, `<table> grants: ...`) | change YOUR table to the framework definition (an `ALTER TABLE`, or a trigger or function restored to the framework's body) and run the dry run again; nothing is changed or stamped until it says the migration would succeed. A group of which only some tables exist is refused the same way, naming the absent ones |

The command exits non-zero when the migration would refuse.

**4. Name the app's database role before you build the release, and read the grant report.** Put
`config :<app>, :aud_event_app_role, "<role>"` into `config/prod.exs`: it is read when the release is built, and a release that finds its
database by `DATABASE_URL` has no `:username` to use instead. Without it the migration of this step stops on the deployment, after the ones
before it have run. The audit chain's `REVOKE UPDATE, DELETE, TRUNCATE` names your app's database role: from
`config :<app>, :aud_event_app_role, "<role>"` when set (production sets it), else the repo's configured `:username`; with
neither the migration stops. Only that role's privileges are compared with the framework's, and only for holding too many (UPDATE,
DELETE or TRUNCATE on `aud_chain` refuses). The owner of the tables (the role that runs migrations) and every other grantee (a
reporting role, PUBLIC) never refuse adoption; they are listed. If the report says the app role **owns** the table (directly or by
membership in the owning role) or **is a superuser**, the migration still succeeds, but the REVOKE cannot bind that role (an owner
can grant itself the privileges back, a superuser needs none, and an owner or superuser can remove the triggers). Only a role that
is neither the owner nor a superuser is bound by the REVOKE and cannot remove the triggers. The app logs this once at boot at
warning level, and `mix samen.doctor --db` and `mix samen.schema.status` print it; no HTTP response carries it. Sub-step 7 closes it,
after the migration.

**5. Review active reveal grants before you migrate.** A reveal checks the operator-suspension table and denies when it cannot
read it. Once the migration has created that table, reveal grants that are already approved, unexpired and not revoked take effect.
List them and revoke the ones you do not want live:

       select rvg_requestor_id, rvg_subject_id, rvg_expires_at from rvg_reveal_grant
        where rvg_revoked_at is null and rvg_expires_at > now();

**6. Migrate.** `mix ecto.migrate` (your release's migrate command). What happens on the first run: each group's tables are
created or adopted as the dry run said, the version `samen | 1` is stamped in the same transaction (a failure leaves nothing
changed and nothing stamped), and **the audit chain starts from that point**: `aud_chain` begins empty, so events written before
this migration have no chain entry. Check: `select sch_component, sch_version, sch_groups from samen_schema_version` returns
`samen | 1 | {"audit_chain": "created", ...}` (which groups were created and which adopted).

**7. Run the app as a role the REVOKE binds (after the migration).** Do this only after sub-step 6 has succeeded: the delegate's
`REVOKE UPDATE, DELETE, TRUNCATE ON aud_chain` named the role that `:aud_event_app_role` (or the repo's `:username`) held when the
migration ran, so the new role gets its own REVOKE below, and the app must not be pointed at the new role before the tables and
the grants exist. Run these as the owner:

       CREATE ROLE app_user LOGIN PASSWORD '...';
       GRANT USAGE ON SCHEMA public TO app_user;
       GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO app_user;
       GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app_user;
       REVOKE UPDATE, DELETE, TRUNCATE ON aud_chain FROM app_user;
       ALTER DEFAULT PRIVILEGES FOR ROLE <owner> IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_user;
       ALTER DEFAULT PRIVILEGES FOR ROLE <owner> IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO app_user;

then set `config :<app>, :aud_event_app_role, "app_user"`, point `DATABASE_URL` at `app_user`, and keep the migration connection
(`release_command`) on the owner. Check: `mix samen.doctor --db` prints no `append_only_role` row.

**Rolling back.** `mix ecto.rollback` of the delegate drops only the table groups the migration CREATED (`sch_groups`); a table it
adopted, with its rows, stays, and your own older migrations roll back as before. A created table that holds rows is refused
unless the rollback runs with `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` in its environment (the error names it); set it for that one command
only (`SAMEN_SCHEMA_ALLOW_DATA_LOSS=1 mix ecto.rollback`), never exported in a shell profile, an image or a pipeline. The variable is
the only consent, never the migration file, and the rollback logs the tables it dropped with rows. A non-empty `aud_chain` is never dropped: restore a backup instead.

Find the gap: `psql "$DATABASE_URL" -c "\dt aud_chain osp_operator_suspension"`.

Why: without the suspension table every reveal is denied (the check fails closed); without `aud_chain` an audited write returns
`{:error, :audit_chain_unavailable}` and `Samen.AuditChain.verify_chain/2` raises; the two rollups feed the operator revenue and
analytics panes. If skipped: those operations fail as described, and an app that ends `start/2` with the boot check refuses to boot. (CHANGELOG: "Changed (breaking): one framework-owned, versioned kernel
schema (ADR-055)")

### C12. Auth-token timestamp precision (Identity)

**Operator part.** The agent writes and tests the migration in development; the person runs it against production data, planned with part F.

<!-- applies: `Samen\.(Scopes\.)?Identity\b` in lib config -->

`Identity.AuthToken.inserted_at` is now `:utc_datetime_usec`, so that a new confirmation code or link ends the ones minted before it in a strict order (the mint instant, then the id) and requests made in one second no longer tie (step B14).
Copy the reference migration `20261210100000_widen_auth_token_inserted_at_usec` from `driftwood/priv/repo/migrations/` (see the table in C2), replacing driftwood's abbrev `dot` with the one your Identity mount gives `AuthToken`
(`<abbrev>_auth_token`, column `<abbrev>_inserted_at`), and `Driftwood.` with `<App>.`. It alters the column type to `timestamp(6)` (`modify ... :utc_datetime_usec`); existing values keep
their second precision (`.000000`). An app generated after this change has the column at microsecond precision from the start. Run it with the other C migrations (C8).

Find it: `rg -n 'auth_token' priv/repo/migrations`

Why: with whole-second mint times two requests in one second cannot be told apart in the order, and the older of two codes could survive. If skipped: the application writes microsecond values into a second-precision column (rounded), and the order within one second is not strict.
(CHANGELOG: "Changed: a new person confirms the email by a six-digit code before the first sign-in")

## D. Code changes

### D1. Mount `Samen.Web.SecureHeaders`

<!-- applies: `pipeline :browser` in lib -->

Add `plug(Samen.Web.SecureHeaders)` to the `:browser` pipeline of your router.

Find it: `rg -n 'pipeline :browser' lib`

Why: security headers and a conservative CSP (`frame-ancestors 'self'`). If skipped: those headers are not sent.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 2)

### D2. Pass the layout on your own `live_session`s

<!-- applies: `live_session` in lib -->

Add `layout: {Samen.Web.Layouts, :app}` to every `live_session` you wrote yourself. The framework route macros already do.

Find it: `rg -n 'live_session' lib`

Why: the flash group and connection banner render once, from the layout. If skipped: those pages lose them.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 3)

### D3. Give mounts an identity namespace and keep tenant pages behind the gate

<!-- applies: `samen_\w+_routes` in lib -->

Set the `:identity_namespace` label (the module that holds your Identity scope; `<App>.Operator` in a generated app) on every
mount whose pages act as the signed-in person: Billing, Notifications, Operator, CRM, CSV, files, Support, Marketing, Chat. The
reference app's `router.ex` shows it. Mount `ContactsLive`, `CompaniesLive` and `ProfileLive` only in a `live_session` that
carries `{Samen.Web.TenantAuthz, :require_tenant}`; the `samen_*_routes` macros do this. A mount with no resolvable `otp_app`
used to count as disarmed; set the `:otp_app` label on it.

Find it: `rg -n 'samen_.*_routes|samen_module_routes|labels:' lib`

Why: the person's role is read from `<namespace>.User` and its membership. If skipped: on an armed host every signed-in user sees
the unavailable state (or a 503) and the failure is logged on each request; a socket the tenant gate never ran on is refused.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", upgrade notes 2 and 3; "Reads that lie, phase 2 (WP6)", host action;
`docs/guides/generators.md`)

### D4. Let your own browser auth gate accept the framework session

<!-- applies: `samen_current_user` in lib -->

If you copied `DriftwoodWeb.Auth` or `PawChartWeb.Auth`, add the clause that treats a live `samen_session_token` session as
authenticated. A new framework sign-in now drops the legacy `samen_current_user` key, and logout clears both.

Find it: `rg -n 'samen_current_user|samen_session_token' lib`

Why: the framework login writes only `samen_session_token`. If skipped: every framework login redirects to `/login`.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", the entry "Fixed: an armed host redirected every framework login to `/login`")

### D5. Re-generate or hand-apply the API-key plug

<!-- applies: `token_digest` in lib -->

Compare `lib/<app>_web/api/key_auth_plug.ex` with the reference app and apply the differences (for an unmodified generated plug,
copy the reference file). The lookup becomes `Samen.Scope.ApiKey.active_query(<App>.Operator.ApiKey, digest, now)` (it filters
revoked and expired keys), the selected fields include `org_id`, the role comes from `Samen.Scope.ApiKey.acting_role/1` then
`effective_role/2`, and a failed key or membership read answers 503 through `Samen.Web.Api.KeyCheckUnavailable`. Keep the
`# authz-scope:` marker on the read. Any custom key check should use the same functions. A key resource with no `:expires_at`
column defines `def samen_key_expiryless?, do: true`.

Find it: `rg -n 'token_digest|revoked_at|ApiKey' lib`

Why: the role cap and the active-membership check exist only in the new plug. If skipped: an old plug that did not filter expiry
keeps authenticating expired keys, and keys of removed or demoted minters keep their old rank.
(CHANGELOG: "Security: identity authorization (evaluation 2026-11-13, findings 1, 5, 7, 10, 13, 16)"; "Security: identity authorization, round 2 ...";
"Security: identity authorization, round 3 (second read-only review ...)"; "Fixed: hardening batch 3 ...")

### D6. Code that writes API keys

<!-- applies: `ApiKey` in lib test priv -->

- `ApiKey :create` needs `minter_role` and a `membership_id` that is the actor's own active membership; `minter_role` cannot be
  above that membership's current role.
- `ApiKey :update` accepts `expires_at` only and can only shorten it. To widen a key, mint a new one. Revoke with `:revoke`, not
  by setting `revoked_at`.
- `ApiKey :mark_used` is system-only: stamp `last_used_at` from the key check with `authorize?: false`.
- Minting with an empty scope map is refused (`{:error, :no_scopes}`). A scope key is `"all"`, `"<family>"` or `"<family>.<type>"`
  and its value a list of `"read"` and `"write"`. A script or test that creates a key with `%{}` scopes needs `%{"all" => ["read"]}`
  or its family.
- A resource of your own with `extensions: [AshJsonApi.Resource]` needs `authorizers: [Ash.Policy.Authorizer]`.
- A key acts with the lower of its scopes and its role.

Find it: `rg -n 'revoked_at|mark_used|minter_role|scopes|AshJsonApi.Resource|last_used_at' lib test priv`

Why: see each line. If skipped: `:create` or `:update` returns a forbidden or no-such-input error, keys answer 403, and a JSON:API
resource without an authorizer stops compiling.
(CHANGELOG: "Changed: an API key's scopes are enforced, and a key with no scopes is refused"; "Security: identity authorization, round 2 ...",
"Upgrade notes (everything in this security series, for a host or a generated app)"; "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)")

### D7. Readiness endpoint

<!-- applies: `readyz` in lib -->

Replace a hand-written `/readyz` body with `{status, body} = Samen.Web.Readiness.report(repo: <App>.Repo)` and
`send_resp(conn, status, body)`.

Find it: `rg -n 'readyz|Readiness' lib`

Why: the report adds the `partitions:` and `single_node:` advisory lines when they have something to say. If skipped: those lines
are missing. (CHANGELOG: "Host action required (existing hosts and generated apps)", items 0 and 8)

### D8. Seed tasks

<!-- applies: `@requirements` in lib/mix -->

Boot seed tasks with `Samen.SeedBoot.start!(:<app>, <App>Web.Endpoint)` as the first line of `run/1`, and delete
`@requirements ["app.start"]`.

Find it: `rg -n '@requirements' lib/mix`

Why: otherwise the task starts the HTTP listener. If skipped: `mix <app>.seed` dies with `:eaddrinuse` while the dev server runs.
(CHANGELOG: "Host action required (existing hosts and generated apps)", item 9)

### D9. Organisation pinning

<!-- applies: every -->

An authorized update cannot change `org_id`, and an actor's create must carry the actor's own `org_id`.

- An update that sends `org_id: <the same org>` as input fails with `org_id cannot be changed`: drop the input.
- An update that writes a foreign key on a record whose `org_id` is not loaded is refused. Load it with `Ash.load!(record, :org_id)`.
- `Samen.OrgIdPinnedGuard.walk/3`: a guard test that passes `repos:` keeps working; list actions that set `org_id` in a
  `before_action` in `hook_set:` with a reason and a named test.

Find it: `rg -n 'org_id' lib test | rg -i 'update|input|params'`

Why: before, any authorized update could move a row into another organisation. If skipped: the errors above. Code running with
`authorize?: false` is not affected.
(CHANGELOG: "Security: authorization and erasure, round 4"; "Fixed: flakes and guards round 5 ...")

### D10. Identity writes

<!-- applies: every -->

- `Membership :create` refuses a second row for the same `org_id` and `user_id`; change the existing row's role or status.
- `Membership :update` accepts `role` and `status` only; `User :update` and `Role :update` no longer accept `org_id`.
- A membership write must out-rank both the stored role and the one being set, so an admin cannot update, suspend or destroy an
  owner's or a peer admin's membership and an owner cannot touch another owner's.
- `Org :create` accepts `name` and `slug` only; `Org :update` accepts `name`, `slug` and `max_concurrent_sessions` and needs an
  admin; `Org :destroy` needs an owner. Seeds set `plan`, `org_id` and `onboarded_at` with `force_change_attribute` under
  `authorize?: false`. A slug equal to another org's slug or id is refused (`slug is already taken`).
- `Org :open_account` needs `context: %{samen_operator_write: true}`, set only after your own operator-role check.
- `Invitation :update` takes no input; `:create` accepts `org_id`, `role` and `email` only (use `Samen.Identity.Invite.create/3`);
  `:destroy` needs an admin; `:revoke` needs a pending row.
- `Samen.Web.Onboarding.select_plan/4` needs an owner and is closed once `onboarded_at` is set.
- `Samen.Web.Settings.Profile.update/4` returns `{:error, :forbidden}` unless the scope's actor is the user being edited; build the
  scope with `Samen.Web.Settings.Reads.user_scope/3`.
- `Samen.Scopes.Identity.Blueprint.define_user` takes the membership module; `use Samen.Scopes.Identity` passes it.
- A membership whose `status` is not `"active"` confers no role and no org access. A host seam that lists orgs from its own
  membership table must filter on `status == "active"`.

Find it: `rg -n 'Membership|Invitation|Org\b|:open_account|select_plan|define_user' lib test priv`

Why: the old rules let an admin raise a role, rewrite an org id or demote an owner. If skipped: the errors named above.
(CHANGELOG: "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)";
"Security: identity authorization, round 3 (second read-only review ...)"; "Security: authorization and erasure, round 4";
"Security: identity authorization (evaluation 2026-11-13, findings 1, 5, 7, 10, 13, 16)")

### D11. Actions now refused to a tenant actor

<!-- applies: `Samen\.(Scopes\.)?(Outreach|Automation|Mailbox)\b|due_scan|advance_due|:requeue` in lib test -->

These are system actions. Run them with `authorize?: false`, or let the scheduler trigger them.

- Outreach `Enrollment :advance_due`, `:due_scan`, `:system_advance`; `StepSend :queue`, `:mark`, `:requeue`.
- Automation `Workflow :scan_due`, `:dispatch_due`, `:operator_kill`, `:operator_rearm`; `Reminder :due_scan`, `:fire`;
  `Escalation :due_scan`, `:advance_step`, `:open`, `:refresh`, `:resolve`, `:cancel`; the run log `:create` and `:update`.
- AI agent `Run :due_scan`, `:resume_due`, `:expire_due` and every other agent `Run` write.
- Mailbox `Connection` and `MailMessage` create, update and destroy.
- `File :promote`.
- `Analytics.ProductEvent :append`: call `Samen.Analytics.track/1`.
- `Notification` create: use `Samen.Notifications.Engine`.
- `Samen.Automation.Health.kill` and `rearm` take the org id second: `kill(operator, org_id, workflow_id, opts)`.

Find it: `rg -n 'due_scan|advance_due|system_advance|operator_kill|operator_rearm|:requeue|:append|Health\.(kill|rearm)|Mailbox' lib test`

Why: each was open to every actor. If skipped: a forbidden error, or for `Health.kill/3` a function-clause error.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", the entries on Outreach and Mailbox, on the Automation and AI-agent system
actions, and "Fixed: an admin's direct `Analytics.ProductEvent :append` ..."; "Host action required ...", item 4)

### D12. Workflows and agent runs act with the owner's real role

<!-- applies: `ActiveMember|approver_membership|Samen\.AI\.Agent|Samen\.(Scopes\.)?Automation\b` in config lib -->

Say where your memberships are: `config :samen_core, Samen.Identity.ActiveMember, membership: <App>.Operator.Membership` (a resource
module, or `{Module, :function}` of arity 2). 0.9.0 also reads the earlier spelling, `Samen.AI.Agent, approver_membership:`;
1.0.0 does not. A workflow and an agent run now act with the role their owner holds now. An owner who is a
viewer cannot make member-only writes, and an owner with no active membership in the org stops the run with `owner_unavailable`.
People who start agent runs need an active membership. Do F5.

Find it: `rg -n 'ActiveMember|approver_membership|Samen.AI.Agent|Automation' config lib`

Why: before, a run used an unchecked role. If skipped: an unwired host retries a workflow run and ends it as an internal error, and
an agent run stops with `owner_unavailable`.
(CHANGELOG: "Fixed: the Automation engine's guards, owner role, schedule scan, escalation advance and webhook delivery ids")

### D13. Roles that moved

<!-- applies: every -->

Check every place your own code or UI writes these. The role is the lowest that may now do it. Reads stay open to every active
member. A viewer is a viewer everywhere: it used to act as a member on the CRM, Support, Billing, Marketing and Work pages, CSV
export, file bytes and the profile page.

| Write | Role |
|---|---|
| CRM Person create, update, destroy, archive, restore | member |
| Work task and project create, archive, status | member |
| Outreach `Enrollment :enroll`, `:pause`, `:resume`, `:stop` | member |
| Support ticket, conversation and status writes; reply; author or edit a KB article | member |
| Create a billing customer | member |
| Upload a file; start a chat conversation; post a chat message | member |
| Publish a KB article | admin |
| Subscription, plan, price, invoice and entitlement writes; subscribe; open the payment portal | admin |
| Campaign and segment writes; send a campaign to a segment | admin |
| Automation builder writes; feature-flag writes | admin |
| Mint or revoke an API key; invite or revoke an invitation; decide a reveal request | admin |
| Onboarding wizard writes; load sample data; flip the chat identity disclosure | admin |
| `Org :update`; `Invitation :destroy`; create a `User` row | admin |
| Another user's profile, anyone's `status`, destroy a user | admin, strictly above the target's highest role |
| Destroy a notification addressed to the organisation | admin |
| `Org :destroy`; choose the plan in onboarding | owner |
| Operator console "New account" | `:operator_admin` or `:operator_support` |

A tenant page opened on the operator plane is read-only; an operator impersonates to act in a tenant.

Find it: `rg -n 'role: :member|role: :admin|:viewer|write_scope|admin_scope|system_scope' lib`

Why: the old pages acted as a fixed member. If skipped: a forbidden error where a member acted before.
(CHANGELOG: "Fixed: authorization and honesty round 5 ..."; "Changed: loading sample data is an admin's and runs as the person";
"Changed: the settings pages and the onboarding wizard act as the signed-in person"; "Changed: the automation builder acts as the
signed-in person; every write is an admin's"; "Changed: the file upload and preview pages act as the signed-in person"; "Changed: the
chat inbox and room act as the signed-in person"; "Changed: the feature-flags settings page and the calendar export act as the
signed-in person"; "Changed: a tenant page on the operator plane is read-only")

### D14. Pages and helpers that took an org id now take a scope

<!-- applies: `SampleData|FirstRun|write_scope|publish_article|Impersonation\.gate|Mount\.scope|Plane\.scope` in lib -->

- `Samen.Web.SampleData.load(mount, org_id, scope)` and `Samen.Web.FirstRun.first_run?(mount, org_id, scope)` take the acting scope
  as a third argument; `load` refuses below admin.
- `Samen.Web.TenantActor.write_scope/3` raises `ArgumentError` on an armed tenant mount for anything that is not a `%Samen.Scope{}`,
  and answers a read-only scope on the operator plane. Pass the page's own acting scope.
- `Billing.Reads`, `Marketing.Reads` and `Support.KbReads` `write_scope/3` answer a read-only scope on an operator mount.
- `Samen.Web.Support.KbReads.publish_article/3` also takes a `%Samen.Scope{}`; a member's publish is refused.
- If you copied `DriftwoodWeb.BrokerLive` (`dispatch_decision/2`, `create_load/2`, `update_load/3`, `delete_load/2`) or
  `PawChartWeb.ClinicReads` (`create_owner/2`, `update_owner/3`, `create_pet/2`, `update_pet/3`): they take the acting scope, and
  `broker_scope/1` and `tenant_scope/1` are gone.
- `Samen.Web.Operator.Impersonation.gate/3` and `gate_socket/3` can answer `:unavailable`: render a retryable error.
- Re-generate `--live` screens (`mix samen.gen.resource ... --live`) to get the role check before every event; an already
  generated screen keeps the old behaviour.

Find it: `rg -n 'SampleData|FirstRun|write_scope|publish_article|Impersonation\.gate|Mount\.scope|Plane\.scope' lib`

Why: the old arities acted as a fixed member. If skipped: function-clause errors at the call.
(CHANGELOG: "Changed: loading sample data is an admin's and runs as the person"; "Fixed: authorization and honesty round 5 ...";
"Fixed: a form built before a demotion or an organisation switch is never submitted with the authority it was built with";
"Changed: no write helper hands an admin role to the operator plane"; "Reads that lie, phase 2 (WP6)";
"Fixed: the broker console acts as the signed-in person"; "Fixed: the clinic page acts as the signed-in person")

### D15. Files

<!-- applies: `Samen\.(Scopes\.)?(Primitives|Files)\b` in lib config -->

`File :create` and `:update` no longer take `status` or `archived_at`; `:update` takes `filename` and `metadata`. Promote with
`Samen.Files.promote/3`, rewrite content through `Samen.Files.upload/3`, archive and restore with the `:archive` and `:restore`
actions. Uploaded bytes are served with `X-Content-Type-Options: nosniff`, as an attachment under a sandboxing CSP unless the type
is png, jpeg, gif, webp, pdf or plain text.

Find it: `rg -n 'status: :active|archived_at|content_type|size_bytes|uploaded_by_id' lib test`

Why: a member could un-quarantine a file or serve it as HTML. If skipped: a no-such-input error.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", the entries "Fixed: a member could un-quarantine a File." and
"Fixed: the file-bytes and CSV-export routes answered 503 \"no mount\" on every host.")

### D16. Notifications

<!-- applies: `Notification` in lib test -->

A user reads and marks read only their own notifications (and the rows addressed to the organisation, for a member or above). Only
`Samen.Notifications.Engine` creates them. An update takes `read_at` and `status` (`:read` only). A user writes only their own
`NotificationPreference`. The `:recipient_id` and `:current_user_id` mount labels and the `?recipient=` and `?user=` parameters
work only on a disarmed (dev) host: sign users in through the framework login. A chat participant who should be mentioned needs
`principal_id` (the per-org user id).

Find it: `rg -n 'Notification|recipient_id|current_user_id|principal_id' lib test`

Why: any member could read and write every recipient's rows. If skipped: empty inboxes for people the old labels named, and
forbidden errors on writes.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", the entry "Fixed: notifications were readable and writable across recipients.")

### D17. Smaller write rules

<!-- applies: every -->

- `Tags.Tagging` must name a real, unarchived row of the same organisation, on every path including `authorize?: false`.
- `Primitives.SearchIndex` refuses a vault-routed field and a `resource_name` that is not a loaded Ash resource.
- `Calendar.Event` refuses `ends_at` before `starts_at` (equal is allowed, no end is allowed). An existing event can still be edited
  in other fields.
- `Samen.Web.SavedViews.Params.serialize/4` refuses filter-box text when a filter field is vault-routed.
- A `"vt_..."` string written to a vault field is plaintext and is encrypted. Only an internal `%Masked{}` bound to the record, vault
  and field means "already vaulted". An upsert-create on a PII resource is refused, and so is a PII write with no open
  transaction. `Samen.Vault.materialize/2` is removed: resolve through `Samen.Api.PiiResolution`.
- `Samen.Webhook.deliver/4` with `:multi` returns `{:ok, count, multi}`: run the returned multi. Without `:endpoints` it reads the
  org's unarchived endpoints from `:webhook_endpoint_module`; with neither configured it returns `{:error, :not_configured}`.
- `Samen.QueryBudget.over_threshold?/2` raises on an unreadable ledger. `Samen.Marketing.Consent.state/3` is deprecated and gone in 1.0.0: use
  `state_result/3`.
- Erasure checks blind-index coverage before it destroys a key (an unregistered `_bidx` column returns
  `{:error, {:blind_index_uncovered, ...}}`); `Samen.Erasure.pending/1` lists unfinished erasures; a subject export never decrypts
  secret-class vaults and names what they hold (step D26).

Find it: `rg -n 'Tagging|SearchIndex|Calendar.Event|SavedViews|vt_|materialize|Webhook.deliver|over_threshold|Consent.state|Erasure|Dsar' lib test priv`

Why: each closed a way to write across tenants or skip a check. If skipped: the error described.
(CHANGELOG: "Fixed: authorization and honesty round 5 ..."; "Security: vault tokens are bound to the record that holds them (High)";
"Kernel review fixes (samen_core, samen_web, demo, driftwood, pawchart)"; "Kernel honest reads (samen_core)";
"Security: authorization and erasure, round 4"; "Fixed: an erasure that failed after the key shred is resumable (AI derived context is withdrawn on the retry)")

### D18. Mount `/api/help` and the error hints

<!-- applies: `AshJsonApi\.Router` in lib -->

A host with a JSON:API adds two lines. In the API endpoint (`lib/<app>_web/api/endpoint.ex`), as the FIRST plug:

    plug(Samen.Api.Help.ErrorHints, router: <App>Web.Api.Router)

and in the router, beside the `/api/v1` forward (a Phoenix router; in a `Plug.Router` write `forward("/api/help", to: Samen.Api.Help.Endpoint, router: ..., key_auth: ...)`):

    forward("/api/help", Samen.Api.Help.Endpoint,
      router: <App>Web.Api.Router,
      key_auth: <App>Web.Api.KeyAuthPlug
    )

`key_auth` is the same key plug the API endpoint runs, and it must put the actor with its `:api_key` map on the conn (the demo, driftwood and
generated plugs do): an actor without the key map is answered `401`. `/api/help` then describes, for the key that asks, the resources, actions, fields and
relations it can use (JSON, or HTML on `Accept: text/html`). Each action carries `scope`, a scope map you can mint a key with
(`{"crm.contact": ["read"]}`), `also_granted_by` (the wider scope names that grant it) and `conditional` (allowed for some records only).
Each API error carries `meta._hint` and `links.about`. A generated app already has both.
Nothing else changes: no migration, no config. `plug` becomes a dependency of `samen_core` (your app already locks it).

Find it: `rg -n 'forward\(|Api.Router|Api.KeyAuthPlug' lib`

Why: without the mount the description is not served and errors carry no hint; with it a key learns its own authority and nothing it cannot use.
If skipped: `/api/help` answers 404 from your router and errors are the plain AshJsonApi bodies; nothing else breaks.
(CHANGELOG: "Added: `/api/help`, what a key can do, and hints on API errors")

### D19. A vault-routed field is never a sort or filter key

<!-- applies: `pii_attribute|pii_\w+[ (]` in lib -->

Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter keys. Every
`pii_attribute` is now `sortable?: false` and `filterable?: false`, set where the attribute is built, so Ash refuses it wherever a sort or a
filter is made. What changes for your app:

- A request that names a vault-routed field as a sort key (`?sort=<field>`) answers `400` with `code: "invalid_sort"` and
  `source.parameter: "sort"`. The answer is fixed text that names neither the field nor the value. A field stored in clear is unchanged.
- In host code, `Ash.Query.sort/2`, `sort_input/2`, `distinct/2`, `Ash.Query.filter/2`, `filter_input/2` and a relationship-path sort or filter
  that name a vault-routed attribute return an error (`invalid_filter` is the name `filter_input` errors carry when
  they are shown through JSON:API). Sort and filter on a field stored in clear instead.
- An expression sort written in host code (`Ash.Sort.expr_sort/2`) is the host's own: Ash checks the sorts a request supplies and
  the fields a sort names. Write expression sorts over fields stored in clear; a vault-routed field holds an opaque token, so it carries
  no order.
- API list filters are declared explicitly, per resource. A resource exposed over JSON:API declares `derive_filter?(false)` in its
  `json_api` block (one that leaves the default does not compile; the Identity mount, the generated app and the reference verticals declare
  it), and `?filter[...]` is then not applied (step D23 makes the answer a 400 instead of the unfiltered list). A host that offers a filter on a field stored in clear declares it
  as an argument of a read action and a route for that action, for example `read :by_name do argument :name, :string; filter expr(name == ^arg(:name)) end`
  with `index :by_name, route: "/by_name"`, and clients call `/by_name?name=...`. No filter is offered on a vault-routed field.
- `ListLive` `sortable:` and `filter_fields:` lists, and `keyset_sort:` options, name fields stored in clear.
- A public aggregate (`first`, `list`, `max`, ...) whose `field` or `filter:` names a vault-routed field on its destination, and a public
  expression calculation that references a vault-routed attribute, declare `sortable? false` and `filterable? false` too. The walk follows
  chains: a calculation over another calculation or aggregate (public or not), an aggregate over a calculation of its destination, an inline
  aggregate `first(contacts, field: :dob, query: [filter: ...])` (its field and filter are read against the destination), to any depth;
  calculations that refer to each other end the walk. Two checks run:
  - at build time, a chain that stays inside the resource (a calculation over calculations over its OWN vault-routed attribute,
    `Samen.Transformers.VaultDerivedUnsortable`) stops the compile with a `Spark.Error.DslError`;
  - after the resources compile, a chain that crosses a relationship (an aggregate over a destination's field or calculation, `owner.dob`, an
    inline aggregate, and anything reached through them) is reported by `Samen.Verifiers.VaultDerivedUnsortable` (a compile warning, which
    `--warnings-as-errors` makes a failed build) and fails `mix samen.verify.vault_declared_parity`, which is the check that stops a build
    that does not use that flag. Resources that point at each other are fine. An aggregate with no field (`count`, `exists`) derives from none
    (its `filter:` is still read).
- A resource exposed over JSON:API declares its `show_fields` in its `json_api` block (AshJsonApi serves every public field of a resource that
  does not, so one without them does not compile), and the `custom` field bag is not one of them: it is not served by the API and is not a
  sort key there.
- Every JSON:API resource carries a read preparation, `Samen.Api.CursorGuard`. The pagination cursors of a page hold only values stored in
  clear: a page whose cursor holds a masked value, or a vault-token-shaped string at a derived position (a calculation or an aggregate),
  answers `400` `page_refused` (to host code, `Samen.Api.PageRefused`). A string stored in a clear attribute or a primary key is an
  ordinary value, whatever its shape.
- The JSON:API shapes of these answers (`Samen.Api.QueryErrors`) are compiled with `samen_core` whenever `ash_json_api` is among your app's
  dependencies, as it is for any app with a JSON:API (`samen_core` lists it, and `phoenix`, as optional dependencies, so Mix compiles yours
  first). `mix samen.verify.api_contract` fails for a host whose answers are not these; if it does, check that `{:ash_json_api, ...}` is in your
  `deps` and run `mix deps.compile samen_core --force`.

Find it: list your vault-routed fields with `rg -n 'pii_attribute' lib`, then search for each name beside the calls above, for example
`rg -n '(sort|filter|distinct|sortable|filter_fields|keyset_sort).*(<field name>)' lib test`; and `rg -n 'json_api do' lib test` for resources
that need `derive_filter?(false)`. Then run the suite: a failing test names the vault-routed attribute it sorted or filtered on.

Why: lists are ordered and filtered by values stored in clear, and a vault-routed field is kept out of them as it is kept out of an
embedding or a search index. If skipped: the request answers `400` as above, a derived aggregate or calculation fails the compile, and
a JSON:API resource without `derive_filter?(false)` fails to compile with a message naming the option.
(CHANGELOG: "Changed: a vault-routed field is never a sort or filter key")

### D20. A missing vault subject key or the blind-index key is refused, never replaced

**Operator part.** The person restores the key directory the data was written with and restarts the app when a write answers `key_missing`; the agent handles the new error answers in the app's own code.

<!-- applies: every -->

Step A9 describes the directory and its backup.

A subject with active rows in the vault table never gets a new key, and the blind-index key is created only where no registered
blind-index column holds a value. These answers reach your code:

- `Samen.Vault.store_field/5`, `store_fields/4` and `ensure_subject_key/2` return `{:error, :key_missing}` when the key store holds no key
  for a subject that has active rows in `pii_vault` (the key directory was lost, moved without being copied, or restored from an older
  copy). They return `{:error, :shredded}` for an erased subject, and `{:error, :unavailable}` (or the key store's own error) when the key
  store or the vault cannot be read; none of these creates a key. A write through an Ash action fails with the action's usual error, whose
  message names the reason (`vault store failed: :key_missing`); nothing is stored. A new subject still gets a key.
- `Samen.Auth.BlindIndex.compute/1` returns `{:error, :key_missing}` when the reserved blind-index key is absent while a registered
  blind-index column (a credential's or an invitation's `email_bidx`, a token's `sent_to_bidx`) holds a value, and `{:error, :unavailable}`
  when those columns cannot be read. Registration then fails and creates no account; `Samen.Identity.SignIn.authenticate/3` keeps its
  generic `{:error, :invalid_credentials}`. Each registered column is read on its own resource's write repo.
- `{:error, :blind_index_columns_unknown}` is a production build's answer for an absent blind-index key when it cannot tell whether a value
  exists: the app's list of domains registers no blind-index column (the domains do not reach the identity resources), or a registered
  column's resource has no repo. The fix is configuration, not a key restore. A release reads the list from `config :samen_core,
  :host_domains` (`Samen.HostDomains`); a Mix run reads the app's own `config :<app>, ash_domains: [...]`. Development and test create the key
  in that case. A new production deployment whose list names the identity domain and whose tables are empty creates the key on its first
  registration. The check runs only while the key is absent: with the key present `compute/1` makes no query.

The vault layer reports every refusal other than `:shredded` through `Samen.Observability.Failure` (`write=vault_subject_key`, with its
`cause=`), naming the resource and the record (`resource=`, `record=`, the canonical id) when the write came through a resource, and never a
field value. When the key store itself could not be read it reports that read as well, so one write can leave two lines. The blind-index
reports (`write=blind_index_key`) name no record. `Samen.Vault.vault_state/2` answers `:live`, `:erased`, `:lost` or `:none` for a subject
from one query served by the `subject_id` indexes of `pii_vault`; the `key_lost` row state is written only by `mix <app>.kms.accept_lost_keys` (B21).

What a person does when a write answers `key_missing`: restore the key directory the data was written with (A9 for a deployment, A10 for a
development machine) and restart the app (a restored directory or master key is another one for the running node until it restarts); the report names the record. Keep the key directory in the same backup as the database. When the key is gone for good and no backup holds it: `mix <app>.kms.report`, then the `mix <app>.kms.accept_lost_keys --count <n> --set <digest>` line it prints (B21). What a person does when a
sign-in or registration answers `blind_index_columns_unknown`: correct the app's list of domains (above).

Find it: `rg -n 'store_field|store_fields|ensure_subject_key|BlindIndex.compute' lib test`. Any code of yours that matches `{:error, _}` from
these and retries by creating a key must stop doing so; show the person the error. On a copy or replica of the production database,
`SELECT subject_id, count(*) FROM pii_vault WHERE state = 'active' GROUP BY subject_id` lists the subjects whose rows need a key; the check
that each has `subjects/<subject_id>.dek` in the key directory is made on the host that holds the directory.

Why: every encrypted row and every stored blind index was made under the key that is absent, and a different key cannot open or match them;
the product refuses the write and, for a vault write, names the record so the directory can be restored. If skipped: those writes, sign-ins and registrations
fail as described and the log names the cause.
(CHANGELOG: "Changed: a missing vault subject key or the blind-index key is refused, never replaced")

### D21. A module mounted on the operator plane asks for the operator role and an open session

<!-- applies: `plane: :operator` in lib -->

**When this applies.** Your router calls a framework route macro with `plane: :operator` (search it for that text). The
operator console (`samen_operator_routes`) is not such a mount and needs nothing here.

On an armed host (`auth_required?`) every page such a macro mounts now runs `Samen.Web.Operator.Authz` itself, and shows an
organisation only while the signed-in operator holds an open impersonation session for it; exports answer 403 without one. The
pages are read-only.

1. Put `operator_authority: {Module, :function, args}` in the `labels:` of each such mount, the same value your console's mount
   carries. A mount without it redirects everybody to the sign-in page.
2. Remove nothing: an `on_mount` of your own that lists `Samen.Web.Operator.Authz` is attached once.
3. If the mount sets `target_org_id:`, that organisation is the only one it shows, whatever `?org=` says.

**Check.** Signed in as an operator with an open session for an organisation, the page lists its records with `••••` in the
personal fields; after the session is closed the same address lists none.

### D22. The organisation switch names the identity mount, and contacts get the lowest role

<!-- applies: `samen_session_routes|samen_auth_routes` in lib -->

1. In your router, change `samen_session_routes()` to
   `samen_session_routes(namespace: MyApp.Operator, repo: MyApp.Repo, labels: @current_org_labels)`, with the same namespace your
   `samen_auth_routes` has and the same labels your tenant mounts carry. A switch to an organisation the person belongs to is then
   recorded as its activity (`session.signed_in`). Without the options the switch works and records nothing; a sign-in of a person
   with one organisation is recorded either way.
2. If your app's code files a contact user for a customer in the operator's organisation (a handle `acct:<organisation id>`), give its
   membership the role `:viewer`. The accounts list shows a contact with any role, and the console never admits such a row.

**Check.** After a sign-in, the person's organisation has a new `session.signed_in` event; after an operator uses "Open account",
the customer's organisation has none.

### D23. An API list refuses a filter it does not take

<!-- applies: `AshJsonApi\.Router` in lib -->

**When this applies.** Your app has a JSON:API endpoint (`rg -n 'use AshJsonApi.Router' lib`).

Without this step `?filter[...]` on a list that takes no filter is dropped and the whole list is answered with a 200. In the
endpoint module, add the plug as the last one before your API router, with that router:

```elixir
plug(Samen.Api.UnsupportedFilter, router: MyAppWeb.Api.Router)
plug(MyAppWeb.Api.Router)
```

Such a request then answers 400 `invalid_filter`. A route whose action has an argument named `filter` still receives it. Tell the
people who call your API: a client that sent a filter and got everything now gets an error. If your app was generated with
`--api`, its `test/record_api_test.exs` has a test that expects the unfiltered list: change it to expect the 400.

**Check.** `GET /api/v1/<type>?filter[name]=x` answers 400 with `"code": "invalid_filter"`, and the same address without the
parameter answers 200.

### D24. The MCP tools come from your JSON:API

**Operator part.** The person lists the keys that MCP clients use on the running deployment, gives each one scopes that cover what its client reads (a re-mint, as in F3), and tells the owners of those clients the new tool names; the agent changes the mount and the config.

<!-- applies: `samen_mcp_route|McpPlug|AI\.Mcp\.Endpoint` in lib -->

This applies to an app that mounts `samen_mcp_route` or `Samen.Web.AI.McpPlug`. An app that mounts neither may add the line of sub-step 1.
A new app generated with `--api` has the mount and the `id` of sub-step 2. An app generated earlier with `--api` has neither: to serve MCP, put the line
of sub-step 1 in `lib/<app>_web/router.ex` below the `/api/help` forward, and do sub-step 2 in `lib/<app>_web/api/key_auth_plug.ex`.

1. In your router, replace the mount. It takes the JSON:API router and the key plug your `/api/v1` uses, and stands outside a scope
   that pipes through `:browser`:

       samen_mcp_route(router: <App>Web.Api.Router, key_auth: <App>Web.Api.KeyAuthPlug)

   In a `Plug.Router` write `forward("/mcp", to: Samen.AI.Mcp.Endpoint, router: <App>Web.Api.Router, key_auth: <App>Web.Api.KeyAuthPlug)`.
   `:actor_resolver` and `:tool_opts` are refused when the router compiles. Delete the module `:actor_resolver` named, if nothing
   else uses it. An app with no JSON:API adds one first (`json_api: true` on the scopes it mounts) or removes the mount.
2. In your key plug, add `id: to_string(key_row.id)` to the `api_key` map. The rate limit and telemetry then name the key; without it
   the limit still counts each key by a digest of its credential.
3. A key needs scopes: a tool is listed and served only when the key's scopes and role allow its route over `/api/v1`. A key whose
   scopes are empty lists no tool.
4. Change the calls your MCP clients make:

   | before | now |
   |---|---|
   | `browse` with no resource | the resource `samen://help`, and `samen://help/<type>` for one type |
   | `browse(resource: "<table>")` | `<type>_index` (with `limit` and `after`), or `<type>_get` with `id` |
   | `search` | no MCP tool; a read action with a public argument that you route is a tool with that argument |
   | `drafts`, `action_proposals` | no MCP tool; write through `/api/v1`, or use the agent loop, whose writes a person approves |

   Only the fields of the type's `show_fields` are served, and a protected field is `••••` on every plane.
5. Optional config, with its defaults: `config :samen_core, Samen.AI.Mcp, calls_per_minute: 60, allowed_origins: []`. The limit is an
   integer from 1 to 10,000 for one key, and another value stops the boot. A request with an `Origin` header is answered `403` unless
   the list holds that origin exactly; a client that is not a web page sends none.
6. If the compiler does not find `Samen.AI.Mcp.Endpoint`, run `mix deps.compile samen_core --force` once.

Find it: `rg -n 'samen_mcp_route|McpPlug|actor_resolver|/mcp' lib config test`

**Check.** `tools/list` with a key scoped `{"crm": ["read"]}` names `contact_index` or your own CRM types, and the same key gets
the same types from `GET /api/help`. `mix samen.verify.tool_actor_identity` and `mix samen.verify.tool_surface` pass in the app.

Why: the MCP server now serves exactly the read half of your API for the same keys. If skipped: the router does not compile with
the old options.
(CHANGELOG: "Changed: the MCP server serves the read routes of the JSON:API as tools")

### D25. The members page, the change-password page, and a confirmation for two-factor

<!-- applies: `samen_settings_routes` in lib -->

**When this applies.** Your router calls `samen_settings_routes`. The pages come with the macro; no migration is needed.

1. If your router has a route of its own at `<settings>/members`, `<settings>/members/:id/role`, `<settings>/members/:id/remove` or
   `<settings>/security/password`, move it or remove it: the first match wins.
2. The change-password page is mounted only with `spine_sessions: true`, the option of an app whose sign-in is the framework's.
   Without it the Security page keeps saying that the identity provider manages the password.
3. A membership's `status` can now be `"removed"`. Code of yours that lists or counts memberships asks for `status == "active"`;
   code that reads every other status as "suspended" asks `Samen.Identity.Members.standing/1`, which answers `:active`,
   `:removed` or `:suspended`.
4. If you schedule a mailbox sync yourself, skip the connections of a person without an active membership: a removal keeps the
   connection row.
5. A test or a script of yours that posts to `<settings>/security/2fa`, `.../2fa/recovery_codes` or `.../2fa/disable` adds the field
   `confirmation`: a current authenticator or recovery code when two-factor is on, else the current password. The page's
   LiveView events `confirm`, `regenerate_recovery_codes` and `disable` are gone; post the form instead.

Find it: `rg -n 'settings/members|security/password|security/2fa|TotpEnrollLive' lib test` and `rg -n 'suspended|Membership' lib`

**Check.** Signed in as an owner, `/settings/members` lists the people of the organisation; signed in as a member it names nobody. On
an app with `spine_sessions: true`, `/settings/security` links to "Change your password".

### D26. A subject export names what it leaves out, and a sensitive business field can be exported

**Operator part.** The agent edits the resource and the code that reads the export; the person runs the one `UPDATE` of point 4 on the production database with the deploy that carries point 2, after the release before has stopped, only for a field that is moved.

<!-- applies: `export_subject|pii_secret` in lib -->

**When this applies.** Your app calls `Samen.Dsar.export_subject/2`, or a resource has a field routed to `:pii_secret`
(`rg -n 'export_subject|pii_secret' lib`). An app generated before this step has one on `Vertical.Record` and on every resource
from `mix samen.gen.resource`: the field named `secret`.

1. Code that reads the export:
   - `:org_id` must be the organisation that owns the record. Another one answers `{:error, :subject_not_in_org}`.
   - When the organisation cannot be told (no record with this id in the registered domains, or a record without one),
     `organization.checked` is `false` with the reason, and the tenant plane gets every value masked. To export the vaulted
     fields of a record that was deleted, use the operator plane with a reveal grant for that id.
   - `withheld` names every field in a secret-class vault and never carries its value. `not_included` names what the export does
     not hold: clear columns, custom fields, files, other records. Hand both over with the export.
   - `current` is `false` on an earlier value that is still stored. `"[unreadable]"` is a value the key store could not open now:
     fix the key store and export again.
2. `:pii_secret` is for sign-in and signing secrets. A field that holds a person's or a customer's data belongs in a personal-data
   vault, or the export only names it. To move one, change the vault in the resource, in both places:

   ```elixir
   vault(:pii_sensitive)
   pii_attribute(:secret, :string, vault: :pii_sensitive, description: "...")
   ```

   Leave `Identity.Credential` and `Primitives.Webhook` as they are.
3. The pages of step D45 offer the erasure of a record only when it has a field in a personal-data vault. A record whose only protected
   field is in `:pii_secret` opens there without it, and its export names the field. Moving the field gives both.
4. The stored values still name the old vault, and a value is read only when the vault matches. Between the deploy and this
   statement the field reads masked on every plane; nothing is lost. Run it once per moved field, with the resource's table and
   its id column in place of `abc_widget` and `abc_id`, and the field's name in place of `secret`:

   ```sql
   UPDATE pii_vault
      SET vault_name = 'pii_sensitive', label = 'pii_sensitive/secret'
    WHERE vault_name = 'pii_secret'
      AND field_name = 'secret'
      AND subject_id IN (SELECT abc_id::text FROM abc_widget);
   ```

   It changes no key, no encrypted value, no token and no row of the app's own tables, so blind indexes and erasure work as
   before. To undo it, swap the two vault names and deploy the previous resource; a way back to the release before (step D36) needs that too.

If you do not move the field, nothing breaks: it reads as before, and an export names it under `withheld`.

**Check.** `mix samen.verify.vault_token_binding` reports nothing. An export of one record on the tenant plane has
`organization.checked: true` and the moved field in `personal_data`.

### D27. An app with an agent has everything the agent runs on

**Operator part.** The agent writes the config and the migration in development and runs the verifier; the person applies the migration to the production database with the deploy.

<!-- applies: every -->

**When this applies.** Your app has an agent (`rg -n 'use Samen.AI.Agent' lib`). An app without one needs only sub-step 5.

An agent runs on `Samen.AI.Domain`, eight tables and eight repo settings. `mix samen.verify.agent_install` names what an app is missing,
and a run without them answers an error: `:not_installed` when the repo is not running or the kill table does not exist.

1. Run `MIX_ENV=test mix samen.verify.agent_install`. If it reports no violation, go to sub-step 5.
2. Add what it names to `config/config.exs`: `Samen.AI.Domain` in your `ash_domains` and in `config :samen_core, :host_domains`, and

       config :samen_core, :samen_ai_prompt_repo, <App>.Repo
       config :samen_core, :samen_ai_support_reply_draft_repo, <App>.Repo
       config :samen_core, :samen_ai_agent_run_repo, <App>.Repo
       config :samen_core, :samen_ai_agent_turn_repo, <App>.Repo
       config :samen_core, :samen_ai_agent_kill_repo, <App>.Repo
       config :samen_core, :samen_ai_agent_fold_source_repo, <App>.Repo
       config :samen_core, :samen_ai_model_call_repo, <App>.Repo
       config :samen_core, :samen_ai_eval_dataset_repo, <App>.Repo

   An agent with a write tool also needs `"ai_agent_write" => {:tenant, Samen.AI.Agent.WriteProposal}` in the `kinds:` map of
   `config :samen_core, Samen.Approvals.Registry`, and the approver setting of step D12.
3. If none of your migrations creates one of these tables, add one, with a version later than your newest:

       defmodule <App>.Repo.Migrations.SamenAi do
         use Samen.Migration

         def up, do: Samen.AI.Migration.up(__MODULE__)
         def down, do: Samen.AI.Migration.down()
       end

   If your migrations already create some of them, as separate files or with step C10, keep those and do not add this one: it creates all
   eight tables and fails on one that exists. Add a migration for each table or column the verifier names; the types are in
   `Samen.AI.Migration`.
4. Run `mix deps.compile samen_core --force` (it reads the repo settings when it compiles), `mix ecto.migrate` and
   `mix samen.catalog.dump --output schema.dict.json`, and commit the dictionary. Do the same with `MIX_ENV=test` for the test build.
   The AI tables now carry descriptions: if your `catalog_meaning.baseline` lists `ai_` entries, run
   `mix samen.verify.catalog_meaning --shrink`.
5. Add the check to your `ci.sh`, before the tests: `mix samen.verify.agent_install`. In an app without an agent it passes and says so.
6. Code that handles a refused start (`Samen.AI.Agent.run/4`, `start/4`) gets `:not_installed` as one more reason. `:killed` now means
   that the switch is on or that its table could not be read.

An app that adds its first agent with `mix samen.gen.agent` gets sub-steps 2 and 3 from the command.

Find it: `rg -n 'use Samen.AI.Agent|samen_ai_.*_repo|{:error, :killed' lib config test`

**Check.** `mix samen.verify.agent_install` prints `OK`.

Why: without the tables no run starts. If skipped: nothing that works today changes; an app whose agent never ran still does not run it.
(CHANGELOG: "Added: the first generated agent sets up what it runs on")

### D28. The gate refuses eight more wrong moves

<!-- applies: every -->

This step changes `ci.sh`, `config/config.exs`, the code the new checks name, and `priv/ci_bootstrap.exs`. It touches no running deployment.

1. Three checks you already run see more, so they can fail as soon as you update:
   - `mix samen.verify.read_scope` judges a read whose `authorize?: false` sits on the query it is built from
     (`Ash.Query.for_read(…, authorize?: false) |> Ash.read!()`). Pin it with an `org_id` or `id` filter, or write
     `# authz-scope: <why>` above it and raise `--max-sanctioned` by one. A marker now covers the first call at or below it, a
     write included: a read under a marked write needs its own.
   - `mix samen.verify.pii_classify` refuses a clear-text or date column with an identifier's name (`email`, `phone`,
     `address`, `ssn`, …) even when `schema.dict.json` holds it. Vault the column (cookbook Recipe 5) or have two people
     clear it. An app that mounts the Marketing scope needs one row, for the sender address of its templates:

     ```elixir
     # priv/ci_bootstrap.exs, after the migrations ran; use your own table and column (rg '_from_address' schema.dict.json)
     {:ok, _} =
       Samen.NonPii.register(%{
         table_name: "mtp_template",
         column_name: "mtp_from_address",
         subject_column: "mtp_org_id",
         cleared_by: "<who asks>",
         reviewed_by: "<a second person>",
         reason: "The sender address of a template: the organisation's own mailbox, not a person's."
       })
     ```
   - `mix samen.verify.catalog_parity` refuses a table that no resource declares and no framework migration lays. Make it a
     resource, drop it, or write why it stays outside: `config :samen_core, :uncatalogued_tables, %{"geo_shapes" => "why"}`.
2. Add four steps to `ci.sh`, after `samen.verify.erasure_completeness`. Leave the last one out of an app without a Phoenix router:

   ```bash
   echo "--- mix samen.verify.read_scope (writes and raw repo calls)"
   mix samen.verify.read_scope --max-sanctioned-writes 0 --max-sanctioned-raw 0

   echo "--- mix samen.verify.resources (no ungoverned resource)"
   mix samen.verify.resources

   echo "--- mix samen.verify.adapters (no adapter that only says ok)"
   mix samen.verify.adapters

   echo "--- mix samen.verify.routes (no open route without a reason)"
   mix samen.verify.routes
   ```
3. Run them. The first names each write with `authorize?: false` and each raw repo call (`Repo.all`, `Ecto.Adapters.SQL.query!`).
   Use an Ash action with the actor, or write the reason: `# authz-scope: <why>` above the call, or `# authz-scope-file: <why>`
   once at the top of a file made of such calls, like the seeds. Then set the two ceilings to the counts it reports. An app
   generated with the API has one such write, in `lib/<app>/seeds.ex`.
4. The second names each Ash resource that is not in `:ash_domains`, does not `use Samen.Resource`, has no policies, has an
   action no tenant policy narrows, or is served without the API-key scope check. Fix it; write why one
   action is open on purpose in its policy, `description "open: <why>"`; or write the reason for a whole resource in
   `config :samen_core, :ungoverned_resources, %{MyApp.Import.Row => "why"}`.
5. The third names each callback of a framework behaviour that answers a literal ok. Do the work, answer
   `{:error, :not_implemented}`, or write `# adapter-ok: <why>` above the clause.
6. The fourth names each route that is open to somebody who is not signed in. Put a gate in front of it, or list it. A generated
   app starts with these; the last line is for an app with the API:

   ```elixir
   # config/config.exs
   config :samen_core, :public_routes, %{
     "GET /" => "the signed-out page: the app's name and the sign-in links",
     "GET /healthz" => "the load balancer asks whether the process is up; it names nothing",
     "GET /readyz" => "the load balancer asks whether the app can serve; it names no tenant",
     "* /api/v1" => "the API checks the key itself (KeyAuthPlug in its endpoint); without a key it answers no rows"
   }
   ```

   A plug or an `on_mount` module of your own that checks who is asking counts once you name it in
   `config :samen_core, :route_gates, [MyAppWeb.RequirePartner]`.

Find it: `rg -n 'authorize\?: false|Repo\.(all|one|get|query|insert|update|delete)|use Ash.Resource' lib`

**Check.** `./ci.sh` passes, and every exception it prints has a reason you would defend in a review.

Why: these moves compile and work, and show nothing until one organisation reads another's rows. If skipped: the three older checks
still see more, as in sub-step 1; the new steps do not run.
(CHANGELOG: "Added: the gate refuses eight more wrong moves")

### D30. One key for the app's repo

<!-- applies: choice and `samen_core, :[a-z_]*repo\b` in config -->

**When this applies.** Every app may do this; none has to. The repo keys an app already sets stay valid, and each wins for its own
part, so an app that changes nothing compiles and runs as before.

1. Add one line to `config/config.exs`, never to `config/runtime.exs` (the framework's resources name their repo while `samen_core`
   compiles):

   ```elixir
   config :samen_core, :repo, <App>.Repo
   ```

2. You may then delete the keys that name the same repo: `:reveal_grant_repo`, `:non_pii_repo`, `:verify_repo`, `:tnt_record_repo`,
   `:impersonation_repo`, `:audit_chain_repo`, `:operator_suspension_repo`, `:query_budget_ledger_repo`, `:aud_event_repo`,
   `:webhook_repo`, `:marketing_repo`, `:support_sla_breach_repo`, `:break_glass_anchor_repo`, `:samen_ai_prompt_repo`,
   `:samen_ai_agent_turn_repo`, `:samen_ai_agent_kill_repo` and
   `:samen_ai_agent_fold_source_repo`. Look in every file under `config/`. Keep a key that names another repo.
3. Keep `:vault_repo`: the key store's binding check reads it. Keep `:samen_replay_repo`, `:samen_ai_model_call_repo`,
   `:samen_ai_support_reply_draft_repo` and `:samen_ai_agent_run_repo` if you set them: they also say that the app has installed that part, and `:repo` does not.
4. Run `mix deps.compile samen_core --force`, once per environment you build.

A build that knows no repo at all stops and prints the line of sub-step 1. That is the case for a package or a new app that
depends on `samen_core` and sets none of these keys.

Find it: `rg -n 'samen_core, :[a-z_]*repo' config`

**Check.** `mix samen.doctor` shows the plane `repo` as `ready` with your repo. A key that names another repo is listed in that row.

### D31. The names of the framework's suites

<!-- applies: every -->

**When this applies.** Every app takes this change, and none has to do anything for it. There is no migration.

A scope can become a domain of the framework, a suite. An app that already has the tables then keeps them, and a map in
`config/config.exs` names them (`docs/adr/ADR-058-framework-suites-and-names.md`). Approvals, Primitives and Identity are
suites, and an app moves to them when it wants to (steps D33 and D34). Until then:

1. Add no `adopted_from:` and no `prefixes:` to your config. The step that moves a scope gives the block.
2. If code of yours matches on the answer of `Samen.Schema.Status.check/2`, add the refusal `{:error, {:names, _}}`.
   `Samen.Schema.Status.describe/1` words it like the others.

Find it: `rg -n 'Schema.Status.check|adopted_from' lib config test`

**Check.** `mix samen.schema.status` prints what it printed before, with no line that starts with `names of`.

Why: rows and old migrations name the module that wrote them, and a wrong prefix would read another table. If skipped: nothing
changes until a scope moves.
(CHANGELOG: "Added: names for the framework's suites")

### D32. Fields of your own on a framework resource

**Operator part.** The agent declares the fields and writes the migration; for each release that adds one, the person applies the migration to the production database before the deploy, and two people sign the clearance of a clear text or date field.

<!-- applies: every -->

**When this applies.** Every app takes this change. Only steps 1 and 2 are for an app that declares no field.

1. An attribute whose name starts with `x_` no longer compiles on a `Samen.Resource`: the prefix belongs to these fields. Rename the
   attribute and keep its column (`attribute :limit, :string, source: :abc_x_limit`).
2. If code of yours matches on the answer of `Samen.Schema.Status.check/2`, add the refusal `{:error, {:operator_fields, _}}`.
   `Samen.Schema.Status.describe/1` words it like the others.
3. To add a field, declare it in `config/config.exs`, never in `config/runtime.exs`:

       config :samen_core, :operator_fields, %{
         "MyApp.Operator.Org" => [
           credit_limit: [type: :money, label: "Credit limit", not_personal: "a commercial term"],
           tax_id: [type: :text, label: "Tax number", vault: :pii_tax_id, written_by: :tenant]
         ]
       }

   Each field says `vault:` or `not_personal:` with the reason. Your code reads and writes it as `x_credit_limit`; the primary
   create and update accept it. A resource that holds sign-in data (credential, session, auth token, API key, invitation, login
   failure) takes none. Three more options, each with a safe default:

   - `written_by: :tenant` lets the organisation's own people write it, as far as the resource's policies go. Without it only the
     operator does: code of yours that writes with `authorize?: false`, or with a scope and
     `context: %{samen_operator_write: true}` after it checked the operator's own role. Any other write that sets it is refused.
   - `required: true` (only with `written_by: :tenant`) makes forms, the CSV import and API writes ask for it. A form of your own asks
     as well when it passes `context: Samen.OperatorFields.person_context()`.
   - `api: true` puts it in the JSON:API, its help, MCP and webhooks. Commit the changed API contract
     (`mix samen.verify.api_contract --version v1 --update`) with it.

   The record screen, the CSV export and the CRM's company page show every field, the vaulted ones masked per plane. On a page of
   your own, `Samen.Web.OperatorFields.more_fields/1` shows them and `inputs/1` has the inputs.
4. `mix samen.gen.operator_fields`, then `mix ecto.migrate` and `mix samen.catalog.dump`. Register the clearances it prints, signed
   by two people, where your app registers its others.
5. On the deployment, migrate first and then deploy. The running release ignores the new column; the new release does not start
   without it, and the message names the field and the column.
6. To remove a field, delete it from the config and deploy. The column stays. Dropping it is a migration of your own, after no running
   release declares the field, and it cannot be undone: the values are then only in a backup.
   Until it is dropped, `mix samen.verify.vault_declared_parity` names the column of a vaulted field; put its table and column in
   `config :my_app, :vault_declared_parity_allow_list`.

Find it: `rg -n 'attribute[ (]+:x_|pii_attribute[ (]+:x_|Schema.Status.check' lib`

**Check.** `mix samen.schema.status` prints `operator fields: 1 resource(s), every column present`, and no such line in an app that
declares none.

Why: a field declared this way is masked, exported and erased with the record, and its name never meets one the framework adds. If
skipped: an app without `x_` attributes changes nothing.
(CHANGELOG: "Added: fields of your own on a framework resource")

### D33. Approvals and Primitives in the framework

**Operator part.** The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists (duplicates, an index on a large table), and applies the migration before the new release starts.

<!-- applies: choice -->

**When this applies.** An app that wants to use the framework's Approvals or Primitives (notifications, files, search, webhooks and
feature flags) instead of its own mounts of them. You can do it at any time, and for one of the two at a time. An app that does not
do it has nothing to run: it keeps its modules, its schema stays at version 1, and it starts as before. One thing can show in such
an app: the approval's fields now have descriptions, so if its own Approvals domain is in `:host_domains`, run
`mix samen.catalog.dump` and `mix samen.verify.catalog_meaning --shrink`.

The tables, their names and their rows stay. The examples are for an app `MyApp`; leave out the suite you do not move.

1. In `config/config.exs`, replace your two domains with the framework's, in `ash_domains` and in
   `config :samen_core, :host_domains`: `Samen.Scopes.Approvals` and `Samen.Scopes.Primitives`. Your own approvals domain may be in
   neither list; add the framework's to both.
2. Say which tables they use. Take each abbrev from the `abbrevs:` of your Primitives module and from your `define_approval` call:

       config :samen_core, Samen.Scopes.Approvals, adopted_from: MyApp.Approvals, prefixes: [approval: "abc"]

       config :samen_core, Samen.Scopes.Primitives,
         adopted_from: MyApp.Primitives,
         prefixes: [
           notification: "abd", notification_preference: "abe", file: "abf",
           search_index: "abg", webhook: "abh", feature_flag: "abi"
         ]

   A resource you leave out stops the build, and the error prints the block. The map belongs in `config/config.exs`, never in
   `config/runtime.exs`.
3. Point the settings that name your modules at the framework's: `notification_module` and `preference_module` of
   `Samen.Notifications.Engine`, `approval_resource` of `Samen.Approvals`, `file_module` of `Samen.Files`, and `flag_module`.
4. Delete your two modules (`lib/my_app/approvals.ex`, `lib/my_app/primitives.ex`) and use the framework's in your code:
   `Samen.Scopes.Primitives.File` for `MyApp.Primitives.File`. Leave the router as it is: a mount that names `MyApp.Primitives`
   shows the framework's resources. Leave stored rows and old migrations as they are too.
5. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.SamenSuites do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :my_app, repo: MyApp.Repo)
       end

   Version 3 also makes a new file row quarantined unless a scan says otherwise, in the database too. An app with a migration of this
   step that says `version: 2` leaves it as it is and adds the one of step D34. Your migration of step C11 must say `version: 1`. If you move the second suite later, add one more migration like this one.
6. If you added an index, a trigger or a column to one of these tables yourself, declare it, or the migration refuses the table:

       config :samen_core, :schema_extras, %{"abf_file" => ["abf_file_by_type"]}

   A declared one is listed and left alone. A unique index, a check, and a column that must be filled and has no default stay refused,
   because a write of the framework could fail on them.
7. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate. The dump gains the approval's table when it was in no
   list before; read its columns in the diff before you commit it.
8. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status` (step C11,
   sub-step 3, has the form for a release without Mix, and says when to run it in a release that carries earlier migrations too). It
   changes nothing and exits with an error when the migration would refuse. It can list:

   - **Rows that share the columns of a unique index**: a feature flag's name in one organisation (an archived flag counts), or one
     search registration. Keep one of each and rename or remove the others yourself. The migration deletes no row.
   - **A table with more than a million rows that lacks an index.** Building it inside the migration would block writes to the
     table, so the message prints a `CREATE INDEX CONCURRENTLY` to run first, outside a transaction. An index that such a command left
     unfinished is named as INVALID: drop it and build it again. `config :samen_core, :schema_index_row_limit` is the limit.
   - **A table that differs in another way**, with the column, the index or the constraint. Nothing is moved until it is as your
     migrations made it, or the difference is declared as in point 6.

9. Then the person migrates, and starts the new release after it. The release before runs on the moved tables, so nothing has to stop.
   Writes to one table wait while its index is built. The migration waits five seconds for a lock and then fails with nothing
   changed; run it again at a quieter moment. The new release does not start before the migration has run, and says so.
10. To go back, start the release before, then `mix ecto.rollback` from the new one. Tables, rows and the built indexes stay.

Find it: `rg -n 'Scopes.Primitives|Approvals.Blueprint|MyApp.(Primitives|Approvals)' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 3`, and one line that starts with `names of` for each suite you
moved. An old row is found: open a file, a notification and the list of feature flags.

Why: a fix or a new field of these resources then reaches the app with the release, with no module of its own to compare. If
skipped: nothing changes.
(CHANGELOG: "Added: Approvals and Primitives as domains of the framework")

### D34. Identity in the framework, and the status of a new file

**Operator part.** The agent changes the config and the code and writes the migration; the person makes sure that steps C6 and C12 ran on the production database, runs the read-only dry run against it, and applies the migration before the new release starts.

<!-- applies: choice -->

**When this applies.** Two cases, and they use the same migration:

- An app that lists `Samen.Scopes.Primitives` and whose migration of step D33 says `version: 2` does point 5 only. A new file row is
  then quarantined unless a scan says otherwise, in the database too. Rows keep the status they have. The new release does not
  start before the migration has run.
- An app that wants to use the framework's Identity (organisations, users, memberships, roles, API keys, invitations, credentials,
  auth tokens, sessions, linked identities and the count of failed sign-ins) instead of its own mount does every point, at any time.

An app that does neither has nothing to run. Steps C6 and C12 come first: the migration does not add the unique digest of an API key
or the precision of an auth token's time, and refuses tables that lack them.

The tables, their names and their rows stay. People stay signed in, and API keys, passwords, invitations and memberships keep working
as they are. The examples are for an app whose own domain with Identity is `MyApp.Operator`.

1. In `config/config.exs`, add `Samen.Scopes.Identity` to `ash_domains` and to `config :samen_core, :host_domains`. Your own domain
   stays in both when it holds other scopes, such as Billing and Support; remove it when it held Identity alone.
2. Say which tables it uses. Take each abbrev from the `abbrevs:` of your `use Samen.Scopes.Identity`:

       config :samen_core, Samen.Scopes.Identity,
         adopted_from: MyApp.Operator,
         prefixes: [
           org: "aba", user: "abb", membership: "abc", role: "abd", api_key: "abe", invitation: "abf",
           credential: "abg", auth_token: "abh", session: "abi", user_identity: "abj", login_failure: "abk"
         ]

   Add `json_api: true` if your mount says `json_api: true`, and add the framework's domain to the `domains:` of your JSON:API router. A
   resource you leave out stops the build, and the error prints the block. The map belongs in `config/config.exs`, never in
   `config/runtime.exs`.
3. Remove `use Samen.Scopes.Identity` from your domain, and use the framework's modules in your own code:
   `Samen.Scopes.Identity.Session` for `MyApp.Operator.Session`. The places are the plug that reads API keys, `membership:`
   of `Samen.Identity.ActiveMember`, a page that asks who is signed in, seeds and tests. Leave the router, `Samen.Web.AuthGate`, the account
   tasks and `operator_authority` as they are: a namespace they name means the framework's modules. Leave stored rows and old
   migrations as they are too. The scopes of your API keys keep the name they have.
4. If you added an index, a trigger or a column to one of these tables yourself, declare it as in point 6 of step D33.

   The unique index of the API keys is `abe_api_key_token_digest_uidx`, or `abe_api_key_abe_token_digest_index` in an app generated from 2026-11 on.
   The migration takes either as it is.
5. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.SamenSchemaV3 do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 2, otp_app: :my_app, repo: MyApp.Repo)
       end

   In an app that skipped step D33, `down` says `version: 1`. If a migration of yours already says `version: 3` and you move
   Identity later, add one more like this one.

   If the dry run of point 7 lists columns without the NOT NULL or the default that the framework's table has, because you wrote that
   migration by hand, bring the columns to it in a migration of your own. Give it a timestamp before your first migration that says
   `version: 3`: on a new database that one moves Identity already. `pawchart/priv/repo/migrations/20261225090000_identity_columns_as_the_resource_says.exs`
   is an example; it stops at a NULL and fills none.
6. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate.
7. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status`. It
   changes nothing, exits with an error when the migration would refuse, and lists what step D33 describes in point 8. A line for
   `<api_key>_token_digest_uidx` or for the `inserted_at` of the auth tokens means that step C6 or C12 has not run there.
8. Then the person migrates, and starts the new release after it. The release before runs on the moved tables, so nothing has to stop
   and nobody is signed out. Writes to one table wait while its lookup index is built; the migration waits five seconds for a lock and
   then fails with nothing changed.
9. To go back, start the release before, then `mix ecto.rollback` from the new one. Tables, rows and the built indexes stay, and the
   status of a new file row has the former default of the database.

Find it: `rg -n 'Scopes.Identity|Operator\.(Org|User|Membership|Role|ApiKey|Invitation|Credential|AuthToken|Session|UserIdentity|LoginFailure)' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 3`, and for a moved Identity a line that starts with
`names of Samen.Scopes.Identity`. Somebody who was signed in before the deploy still is, and an API key made before it answers.

Why: a fix of sign-in, of sessions or of memberships then reaches the app with the release, with no module of its own to compare. If
skipped: nothing changes for Identity; an app that lists `Samen.Scopes.Primitives` needs the migration.
(CHANGELOG: "Added: Identity as a domain of the framework")

### D35. New apps have no module of their own for the framework's domains

<!-- applies: every -->

**When this applies.** Nothing has to change in an app that exists: it keeps the modules and the migrations it has, and steps D33 and
D34, and D81 and D82, move them when you want to. Read this when you compare your app with a newly generated one, or generate code into it.

- `mix samen.gen.app` lists `Samen.Scopes.Identity`, `Samen.Scopes.Primitives`, `Samen.Scopes.Approvals`, `Samen.Scopes.Billing` and
  `Samen.Scopes.Support` in `config/config.exs`, and its `samen_kernel` migration names the newest version. There is no `billing.ex` and no
  `operator.ex`, and no migration of the app for their tables. A headless app lists Approvals and Billing only.
- The router of a new app names the framework's domains: `Samen.Scopes.Identity` for the settings, sign-in and the operator workspace,
  `Samen.Scopes.Primitives` for notifications, files, search and flags. Your router goes on naming `MyApp.Operator` and
  `MyApp.Primitives`. In a domain your app lists, a name that the domain has no resource for means the framework's resource, when the app
  lists that suite and has no `adopted_from:` for it. Your own resource always comes first.
- The pages with which an organisation bills its own customers are not in the router of a new app. The tables are there, and
  `samen_module_routes(:billing, Samen.Scopes.Billing, repo: MyApp.Repo, labels: @current_org_labels)` mounts the pages.
- `mix samen.gen.resource`, `mix samen.gen.field` and `mix samen.gen.agent` look at your app: the tests and the config they write name
  `Samen.Scopes.Identity` when your config lists it, and `MyApp.Operator` when that module mounts Identity.

Do not copy the config or the `samen_kernel` migration of a new app over yours: without the map of steps D33, D34 and D82,
the framework's modules would look for tables with the abbrevs of a new app.

**Check.** `mix samen.schema.status` answers as it did before the upgrade.

Why: a new app gets fixes of these parts with a release. If skipped: nothing changes.
(CHANGELOG: "Changed: a new app uses the framework's Identity, Primitives and Approvals")

### D36. Rehearse on a copy, then the day of the upgrade

**Operator part.** The agent prepares the two releases and the list of commands with the app's names filled in; the person rehearses the day on a copy of the database and of the key directory, then does it on the deployment, and decides there between going on and the way back.

<!-- applies: every -->

**When this applies.** Every app that is deployed. Do it last: after every other step that applies to your app, and after groups E, F and G are green.

1. **Prepare.** Build the new release with the role of step C11 in it, and keep the release that runs now, with its environment. The new one's
   environment has, beside what the app had: `SAMEN_KMS_KEY_DIR` (A9), `DATABASE_SSL_CACERTFILE` or `DATABASE_SSL_VERIFY` (B8), the mail setting (B16)
   and `PHX_HOST`.
2. **Rehearse.** Restore a backup of the production database into a database of another name, on a server the app does not use. Copy the key directory
   beside it. Then do the whole of the next point with these two copies, with `MAIL_PROVIDER=none`, on a machine that answers no real request, and write
   down the time of each line. Open what your people use, erase a record that you do not need, and do the way back of point 5 once. The copies hold
   people's data and the keys to it: destroy both afterwards.
3. **The day**, for an app that comes from v0.1.0. The site is down from line 3 to line 9.

   | | what | step | site |
   |---|---|---|---|
   | 1 | the read-only checks; what `mix samen.schema.status` says; the first copy of the key directory, `keys-running` | F, D46, D99, A9 | up |
   | 2 | tell the people | | up |
   | 3 | stop the release before | A9 | down |
   | 4 | backup of the database | C | down |
   | 5 | the final copy of the key directory into its durable place, with owner and modes | A9 | down |
   | 6 | `bin/<app> eval '<App>.Release.migrate'`, from the new release | C8, C11, D33, D34, D46, D52, D53, D61, D62, D63, D90, D91, D92, D98, D99 | down |
   | 7 | `kms_bind`: the dry run, then the line it prints | B24 | down |
   | 8 | the `UPDATE` of a field that moved to another vault; the subscriptions that move to your own book | D26, D80 | down |
   | 9 | start the new release; `/readyz` answers 200 | | up again |
   | 10 | the first operator, and an account for each person | B23, B27 | up |
   | 11 | read an old protected value; the overdue timers; the names in plain labels; the stored workflows and sequences; the addresses that unsubscribed before | A9, D51, D47, D54, D58, D62, D98 | up |

   What decides its length is lines 4 to 6: they grow with the database and the number of keys. Everything else is a few seconds.
   For a table of more than a million rows step D99 prints lines of its own: those that build an index run in line 1, and an `ALTER TABLE` runs before line 6.
   An app that also makes Billing and Support one has a second day for it, step D82, with a release of its own.
4. **What needs the site down, and what does not.** The final copy of the key directory (A9), the migrations of group C that rename or remove a column the
   release before reads (C2, C3), moving to the managed key store or back (D42, D43), moving subscriptions to your own book (D80), making Billing and Support one (D82), and an `ALTER TABLE` of a table of more than a million rows (D99). Nothing else does: the migrations of D32, D33, D34, D46, D52,
   D53, D61, D62, D63, D90, D91, D92, D98 and D99 run beside the release before, and nobody is signed out. An app that has done group C already takes D30 to D70 and D90 to D99 in this order, with no
   moment without an answer: backup, migrate, count what is overdue (D51), start the new release, stop the one before, convert the workflows (D54).
   Two releases of one app on one host need two ports and two node names (`RELEASE_NODE` in the release's `env.sh`); on a platform that replaces
   containers they have them.
5. **The way back.** Decide it before people have worked with the new release: what they do after line 9 is not in the backup.

   - *To the release before, for an app that comes from v0.1.0:* stop the new release, keep its database under another name, restore the backup of line 4,
     and start the release before. Give it the key directory **as it is now**, copied to the place it reads, never the copy in a backup: an erasure
     made since then is a key that is gone, and an older copy would bring it back.
   - *The release before on the migrated database* starts, and `/readyz` answers 200. It reads records, API keys and notifications, and it does not read Billing,
     invitations and tickets, whose columns have other names now. Use it to look something up, not to serve people. A field that moved to another vault needs
     the reverse `UPDATE` of D26.
   - *For an app that was past group C* the release before runs on the migrated tables: prepare the workflows (`--back`, D54), start it, stop the
     new one. Nothing is restored.
   - *Forward again after a restore:* copy the current key directory to its durable place, migrate, run `kms_after_restore` with the database you kept (D40), then
     `kms_bind`, the `UPDATE` of D26, start, and make the accounts again.
6. **When it holds.** Remove the old key copies (A9 step 9), the kept database and the old release's environment when you no longer want the way back.

`scripts/upgrade_rehearsal.sh` does all of this with two old apps of its own, filled in every table. Run it to see the commands and their answers: it works on
copies and a Postgres of its own, needs the clone's history, and prints the time of each line at the end. On a development machine, with a few
rows in each table, lines 3 to 9 took 6 to 8 seconds (the migrations 1.4 to 3, the bind 1.3 to 2.6, the start 2.5), moving to the managed key
store 6, and moving back 4 to 5. Nobody was without an answer in the second app.

**Check.** After line 11: a session or a password of before works where the app had them, an API key of before answers, a person's data can be exported and
erased at `/settings/privacy`, and `mix samen.doctor --db` names nothing new.

Why: the steps above are proven one by one; the day is the only time that they run together, on your data. If skipped: the first time you
learn how long the migrations take is with the site down.
(CHANGELOG: "Added: a rehearsal of the upgrade")

### D40. After a database restore, apply the erasures made since the backup

**Operator part.** The agent adds the two commands and moves erasure specs into config where step 2 applies; the person runs `kms.after_restore` after every database restore, before the app serves people again.

<!-- applies: every -->

**When this applies.** Every app that erases people (`Samen.Erasure.shred/2`). There is nothing to run at the upgrade itself.

A restored database knows nothing of the erasures made after its backup. The vaulted fields of those people stay unreadable by
themselves, because their key was destroyed in the key directory, which is not in the database. What an erasure clears in the
database is back until the command has run: columns registered `non_pii!`, declared custom fields, the sign-in index of an
address, file records, counts derived from the person, and the erasure report.

1. Add the commands. Generate a throwaway app (`mix samen.gen.app`) and copy `lib/mix/tasks/<app>.kms.after_restore.ex` and
   `lib/mix/tasks/<app>.kms.erasure_list.ex`; for a `--deploy` app also the functions `kms_after_restore/1` and
   `kms_erasure_list/1` of `lib/<app>/release.ex` and the section "After every database restore" of `docs/runbooks/deploy.md`.
2. A server command does not start your application. If your `application.ex` sets `:file_erasure_specs`,
   `:custom_bag_erasure_specs`, `:record_bag_erasure_specs` or `:blind_index_erasure_specs` with `Application.put_env`
   (`rg -n 'erasure_specs' lib config`), move them to `config/config.exs`, or this command does not clear what they name. What
   `Samen.Erasure.install_default_specs/1` derives from your resources needs no step: the command derives it as well, and an
   entry of yours for the same resource and field wins, there and in the running app. A `hold?:` in an entry is a function of one
   argument (`&MyApp.Retention.held?/1`); the app does not start with anything else under it, and no erasure begins.
3. A key store adapter of your own answers `list_shredded_subjects/0` with the ids it holds a tombstone for. Without it the
   command reads only the second source below, and says so.
4. After a restore, with the app stopped or not reachable, the person runs, against the restored database:

   ```bash
   export SAMEN_ERASURES_DATABASE_URL='<address of the database that was in use before the restore>'
   MIX_ENV=prod mix <app>.kms.after_restore --from-database
   ```

   It changes nothing, lists the subjects by id and prints the line with `--count` and `--set` that applies them. Run that
   line. On a packaged release the calls are `bin/<app> eval '<App>.Release.kms_after_restore(["--from-database"])'` and the
   line it prints. The earlier database is only read; it is needed because the key directory does not know of an erased person
   who had no vaulted data.
5. When the earlier database cannot be read, use `--from-list FILE` with a file `kms.erasure_list --out FILE` wrote (ids,
   outcomes and times only), or `--no-other-source --reason TEXT`: people with no vaulted data are then not found, and the
   reason is in the audit log. Decide now whether to write such a list regularly and keep it away from the database.

AI summaries that cite an erased person cannot be found by person once the key is destroyed. When the restored database has any,
the command says so, and a person reviews them.

A backup from before step B24 knows no key store. After its restore, migrate, run this command first and `kms.bind` second: until the erasures are
applied, `kms.bind` counts the erased people among the keys that are missing. They are not lost keys, so do not record them as such.

**Check.** `mix <app>.kms.report` prints `subjects erased in the key store with no completed erasure in this database: 0`, and a
second run of the command with the line it prints says that there is nothing to do.

### D41. The managed key store: changing its master key

**Operator part.** The agent adds the migration and, on a `--deploy` app, the release function; the person makes the new master key, sets it in two deploys and runs the commands, and two people each keep a copy and confirm it.

<!-- applies: `DatabaseBacked` in config -->

**When this applies.** Only an app whose `config :samen_core, :kms_adapter` is `Samen.Kms.DatabaseBacked`. An app on the key directory
(`Samen.Kms.FileBacked`) changes nothing.

1. Bring the store's tables to version 2 with a new migration, and run it before the deploy:

       def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 2)
       def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 1)

   A new installation uses one migration with `version: 2` and `version: 0`.
2. On a `--deploy` app add to `lib/<app>/release.ex`, beside `kms_report/1`:

       def kms_rotation(args) when is_list(args), do: kms_command(:rotation, args)

   A newly generated `--deploy` app has it. With Mix on the server, `mix samen.kms.rotation` needs nothing.
3. Name two people who each keep a full copy of the master key, in two places that are not the database provider. Each shows it once:
   `mix samen.kms.rotation confirm k1 --keeper 1 --stored`, and the same with `--keeper 2`; the copy is read from standard input.
4. A rotation follows `docs/runbooks/secrets-rotation.md` section 5: the new key goes to both keepers, two deploys, `rotate --to k2`,
   both keepers confirm. The old one is retired one backup-retention period later, after both keepers destroyed their copy.
5. A wrapper of your own whose master keys people keep implements `unwrap_with_copy/4`. Without it no keeper is asked.

**Check.** `mix samen.kms.rotation status` prints the current master key, `copy shown on <date>` for both keepers, and no line that
starts with `to do`.

Why: a master key that only the platform holds is lost with the platform, and one that nobody can change stays leaked. If skipped:
without step 1 the app does not start (`the tables of the managed key store are not in this database`).
(CHANGELOG: "Added: the managed key store")

### D42. Move from the key directory to the managed key store

**Operator part.** The agent adds the migration, the config and, on a `--deploy` app, the release functions; the person stops the app, runs the import, destroys the key directory and closes the import.

<!-- applies: choice and `kms_adapter` in config -->

**When this applies.** Only an app on the key directory (`Samen.Kms.FileBacked`) that wants its keys in the database instead, wrapped
under a master key outside it. Staying on the key directory is supported and needs nothing. Read ADR-057 section 2 first: a backup of
the database then contains the keys in encrypted form, and an erasure reaches the backups only when they expire.

To see every file the change touches, generate a throwaway app twice outside your repository, once with `--deploy --key-store database`
and once with `--deploy` (both with `--no-compile --no-reserve-abbrevs`), and compare the two.

1. Before the day: `mix <app>.kms.report` says that the database is bound and that no key is lost (step B24; record lost keys first),
   `config :samen_core, :kms_key_backup_retention_days` is set, and the database and the key directory have a fresh backup.
2. Write the release that uses the managed store. A migration with `Samen.Kms.StoreSchema.up(__MODULE__, version: 2)` and
   `Samen.Kms.StoreSchema.down(__MODULE__, version: 0)`; `config :samen_core, :kms_adapter, Samen.Kms.DatabaseBacked` in
   `config/config.exs`, and in place of `Samen.Kms.FileBacked` where `config/runtime.exs` names it (its value wins in production);
   `mix samen.verify.kms_store` in the app's `ci.sh`; and on a `--deploy` app, unless they are there, beside `kms_report/1` in
   `lib/<app>/release.ex`:

       def kms_import(args) when is_list(args), do: kms_command(:import, args)
       def kms_export(args) when is_list(args), do: kms_command(:export, args)
       def kms_rotation(args) when is_list(args), do: kms_command(:rotation, args)

3. Make the master key (`mix samen.kms.generate_master_key`), set `SAMEN_KMS_MASTER_KEYS`, and give a full copy to each of two people
   who keep it in two places that are not the database provider (`docs/runbooks/secrets-rotation.md` section 5).
4. **Rehearse on a copy** of the database and of the directory. The command needs both at once, the volume and the database, while
   the app is stopped. How your platform gives that to a one-off command is not verified here: find out in the rehearsal.
5. Stop every instance. Run the migration, then, with `SAMEN_KMS_KEY_DIR` still set (or `--from DIR`):

   ```bash
   MIX_ENV=prod mix samen.kms.import
   ```

   It changes nothing, opens every key and prints the line with `--count` and `--set` that imports them. Run that line. On a packaged
   release the calls are `bin/<app> eval '<App>.Release.kms_import([])'` and the line it prints. One damaged file, one person without
   a key or one running instance refuses the whole import, with nothing changed.
6. Start the new release and read a protected field. Both keepers confirm their copy (`mix samen.kms.rotation status` prints the
   lines). The earlier release no longer starts: the database belongs to the managed store.
7. **The key directory still holds the keys of everybody**, those erased from now on included, so their erasure is not complete. Decide
   within 7 days. To stay: destroy the directory and its copies, take the volume and `SAMEN_KMS_KEY_DIR` away, and run
   `mix samen.kms.import close --folder-destroyed`. The backups of the directory count from then on. To go back: step D43.

**Check.** `mix samen.doctor --db` prints `kms` as ready and a row `kms_import` until the import is closed.

Why: an app on the managed store needs no volume, and its backup is the database and one master key. If skipped: nothing changes.
(CHANGELOG: "Added: the managed key store")

### D43. The way back to the key directory, and closing the import

**Operator part.** The person stops the app, runs the way back and deploys the release for the key directory; the agent changes the config.

<!-- applies: choice and `DatabaseBacked` in config -->

**When this applies.** An app that imported its keys (step D42) and has not closed the import. After `close` there is no way back.

1. Stop every instance. With the managed store still configured, `SAMEN_KMS_MASTER_KEYS` set and the key directory mounted
   writable (`--to DIR` when its path changed):

   ```bash
   MIX_ENV=prod mix samen.kms.export
   ```

   It changes nothing and prints the line to run. That line writes the keys made since the import into the directory, erases in it
   everybody erased since, reads all of it again, and only then binds the database to it. A directory that is another one, that was
   used since the import, or whose `master.key` does not open its keys is refused. A run that stops can be run again.
2. Configure `Samen.Kms.FileBacked` and `SAMEN_KMS_KEY_DIR`, deploy, start, and read a protected field.
3. **Older database backups still hold the wrapped keys.** Every backup made between the import and the way back contains the key of
   everybody who had one then, those erased later included, encrypted under the master key. The way back cannot reach them. Until
   the last of them has expired:
   - an erasure is not complete with respect to them, whatever the key directory says;
   - the check of a restored copy does not find it: the file store keeps no key in a database, so it does not ask the copy for one;
   - keep `SAMEN_KMS_MASTER_KEYS` with both keepers and out of the app, because such a backup is readable only with it. When none of
     these backups is needed any more, destroy every copy of the master key: that ends what they hold.
   Write the date on which the last one expires beside the names of the keepers.

**Check.** `mix <app>.kms.report` says that the database is bound to its key directory and lists no subject as lost.

Why: the window in which both stores hold keys is meant to be short, and it ends with a decision. If skipped: the import stays
open, `mix samen.doctor --db` says so, and the erasure of everybody erased since the import is reported as not complete.
(CHANGELOG: "Added: the managed key store")

### D44. Amazon's key service, and an app that names `Samen.Kms.AwsKmsDynamo`

**Operator part.** The agent changes the config and, when you want Amazon, adds the package; the person creates the KMS key and its role, sets the environment and runs the rotation.

<!-- applies: `AwsKms|aws_kms` in lib config test -->

**When this applies.** `rg -n 'AwsKmsDynamo|aws_kms_dynamo_enabled|copies_kept' config lib test` finds something, or you want AWS KMS to hold the master
key of the managed key store. Every other app changes nothing: two people who keep the master key stay the normal path.

1. `Samen.Kms.AwsKmsDynamo` is removed. It was never written, and a production build refused to start on it, so no deployment has keys
   in it. Name the store the app uses: `Samen.Kms.FileBacked` or `Samen.Kms.DatabaseBacked`. Delete `aws_kms_dynamo_enabled` and any
   `config :samen_core, Samen.Kms.AwsKmsDynamo` block. For `config/runtime.exs` of a `--deploy` app this is item 1 of step B23. A
   development database written while the adapter was selected has no keys: create it again.
2. A call of `Samen.Kms.Wrapper.copies_kept?/0` becomes `Samen.Kms.Wrapper.kept_by(version)`, which answers `:people` or `:service`.
3. To use Amazon, the app is on the managed key store first (step D42). Add `{:samen_kms_aws, path: "<samen>/samen_kms_aws"}` beside
   `samen_core`, and follow `samen_kms_aws/README.md` and, for the move and the way back, `docs/runbooks/secrets-rotation.md` section 5.
   **The package was not yet run against AWS.** The person runs `SAMEN_KMS_AWS_LIVE=1 mix samen.smoke.kms_aws` with the
   account's credentials before the first deploy.

**Check.** The app compiles and its tests pass. With Amazon in use, `mix samen.kms.rotation status` prints `current master key: aws1`.

Why: the managed key store does what the removed adapter was meant to do, with AWS KMS as one way to hold its master key. If skipped:
an app that names the removed module does not start in production (`cannot be loaded`) and fails at its first protected value elsewhere.
(CHANGELOG: "Added: Amazon's key service as an option for the managed key store")

### D45. The settings have pages to export and erase a person's data

**Operator part.** The agent checks the routes and the queues; before the deploy the person looks at who is an owner or an admin of each organisation, because they can erase data for good from then on, and declares how long backups are kept (step B18).

<!-- applies: `samen_settings_routes` in lib -->

**When this applies.** Your app mounts `samen_settings_routes`. A generated app does not until you add the line (step B27 has it):
`rg -n 'samen_settings_routes' lib`. Then the pages are there without another change to your code:
`/settings/privacy` (find a record), `/settings/privacy/:id` (its export and its erasure) and `/settings/privacy/erasures` (the
state of every erasure asked for).

1. The new routes start with `/privacy` under the path of your settings. If your app has a route of its own there, move it, or one of
   the two never answers: `rg -n 'settings/privacy' lib test`.
2. The erasures run in the queue `:erasure`. An app without a `queues:` list of its own has it. If yours has a list, look for it:
   `rg -n 'queues:' config`. `mix samen.verify.oban_queues` names a queue that is missing.
3. The pages list the records of the domains your app registers under `config :samen_core, :host_domains`. A kind of record appears
   when it has a name or an address in the vault; any other record with protected fields opens by its id.
4. An owner or an admin of an organisation can use the pages, each for their own organisation. An erasure takes typed words and
   cannot be undone. The person looks at who holds the two roles before the deploy.
5. "Complete" is said of an erasure when no backup can hold the key any more. That needs the declared retention of step B18; until
   it is declared the page says that the end is not known.

**Check.** Signed in as an admin, `/settings/privacy` lists people; signed in as a member it names nobody. Create a record you do not
need, download its export and erase it: `/settings/privacy/erasures` shows it as erased within a minute.

Why: exporting and erasing a person's data was a server command. If skipped: there is nothing to skip in the code, but the owners
and admins have the pages without having been told. (CHANGELOG: "Added: a person's data is exported and erased from the settings")

### D46. A campaign is sent in the background

**Operator part.** The agent writes the migration, changes the app's own calls and adds the queue; before the deploy the person runs the counting query on the running deployment, decides about repeated emails, and checks the mail provider and the rate.

<!-- applies: `Samen\.(Scopes\.)?Marketing\b` in lib config -->

**When this applies.** Your app mounts the Marketing scope: `rg -n 'use Samen.Scopes.Marketing' lib`.

1. Add a migration that calls the framework, with the name of your domain:

       defmodule MyApp.Repo.Migrations.MarketingCampaignRuns do
         use Samen.Migration

         def up, do: Samen.Marketing.Migration.add_campaign_runs(__MODULE__, MyApp.Marketing)
         def down, do: Samen.Marketing.Migration.remove_campaign_runs(MyApp.Marketing)
       end

   It adds ten columns, all empty or with a default, two indexes and the catalog rows. From then on the database holds one email per
   campaign and subscriber. It stops with a number, and changes nothing, when the stored emails already repeat a pair.
2. Before the deploy the person counts the repeated pairs on the running deployment. The names are those of your app: the table of
   `Send`, with its prefix in place of `xxx`.

       SELECT count(*) FROM (SELECT 1 FROM xxx_send WHERE xxx_campaign_id IS NOT NULL
         GROUP BY xxx_campaign_id, xxx_subscriber_id HAVING count(*) > 1) r;

   With 0 there is nothing to decide. Otherwise, after a backup, one of the rows keeps its campaign and the others lose the link to it. No
   row is deleted, and the events of the mail provider stay with their emails. This keeps the oldest:

       UPDATE xxx_send SET xxx_campaign_id = NULL WHERE xxx_id IN (SELECT xxx_id FROM (SELECT xxx_id, row_number() OVER
         (PARTITION BY xxx_campaign_id, xxx_subscriber_id ORDER BY xxx_inserted_at, xxx_id) AS n
         FROM xxx_send WHERE xxx_campaign_id IS NOT NULL) r WHERE n > 1);
3. The queue is `:campaigns`. An app without a `queues:` list of its own has it. If yours has a list, add `campaigns: 2`.
   `mix samen.verify.oban_queues` names a queue that is missing.
4. `status` and `sent_at` are no longer input of a campaign's `create` and `update`; a call that names one is refused with `No such input`.
   Find them, seeds and tests included: `rg -n 'Marketing.Campaign' lib test priv`. A new campaign is a draft without being told. To send one, call
   `Samen.Marketing.Campaigns.start(campaign, template_id, segment_id, scope: scope)` as an admin; `pause/2`, `continue/2`, `cancel/2` and `progress/2`
   stand beside it. `Samen.Web.Marketing.Reads.send_campaign_to_segment/7` is gone.
5. Sending needs a mail provider (`config :samen_core, :delivery_provider`). Without one a campaign ends as failed and says so. The person checks
   which provider the deployment has, and what it allows: 600 emails of one campaign leave in a minute unless you say otherwise.

       config :samen_core, Samen.Marketing.Campaigns, batch_size: 100, per_minute: 600
6. A release before this one does not know the states `paused` and `failed` and fails to read a campaign that has one. Start no campaign while
   both releases run; before going back to the earlier release, cancel the campaigns that are in one of the two.
7. Write the dictionary again: `mix samen.catalog.dump --output schema.dict.json`.

**Check.** On a test system with a mail provider that captures, start a campaign to a segment of two people, one of them on the suppression
list. The page shows one email sent and one refused, and the campaign as sent.

Why: the page sent to the segment while the person waited. If skipped: the app does not find the new columns, and every page with campaigns or
their emails fails. (CHANGELOG: "Added: a campaign is sent in the background")

### D47. Who writes the framework's records, and names in plain labels

**Operator part.** The agent changes the app's own calls; the person runs the counting command on the running deployment, decides, and runs it with `--apply` after a backup.

<!-- applies: `use Samen\.Scopes|:host_domains` in lib config -->

**When this applies.** Your app mounts any framework scope (`rg -n 'use Samen.Scopes' lib`). There is no migration. Your own resources
keep their own rules; one with `archivable: true` gets step 4.

1. A create, update or destroy of a framework resource needs the `:member` role at least. A person with the `:viewer` role reads, manages
   their own notifications and profile, and writes nothing else. Code of yours that wrote as a viewer, or with an actor without a role,
   passes a member's scope, or `authorize?: false` when it is the app's own work (a job, a webhook, an import).
2. These fields are no longer input of `create` and `update`; a call that names one is refused with `No such input`:

   | Resource | Field | Changes through |
   |---|---|---|
   | CMS `Page`, `Post` | `status`, `published_at` | `:publish`, `:unpublish`, `:mark_archived` (admin) |
   | Marketing `Send` | `subscriber_id`, `campaign_id`, `template_id` | `:create_checked` |
   | Marketing `Send` | `status`, `queued_at`, `sent_at`, `idempotency_key`, `provider_message_id` | the framework |
   | Support `Ticket` | `breached` | `Samen.Scopes.Support.SlaBreachWorker` |
   | SalesOps `Lead` | `converted_at`, `converted_person_id`, `converted_opportunity_id` | `:convert` |
   | every archivable one | `archived_at` | `:archive`, `:restore` |

   A lead's `status` takes every value but `:converted`, and a converted lead stays converted. The `visibility` of a published post needs
   the `:admin` role. An import or a seed that has to state such a field uses `Ash.Changeset.force_change_attributes/2` with
   `authorize?: false`. A mail provider's webhook of your own that updated a `Send` does the same.
3. No person writes these, an owner included: a `Version` row, the agent's turns, stops and folds, `Usage` and `UsageEvent`, `Approval.open`
   and `cancel` (call `Samen.Approvals`), `SupportReplyDraft.mark_sent`, a chat participant's removal. Code of yours that does the
   framework's part passes `authorize?: false`.
4. `Ash.destroy/2` on an archivable resource does what `Samen.Archival.archive/2` does: it writes a `record_archived` audit event and
   archives the parts (a ticket's conversations, a page's blocks, a task's subtasks). To remove a row for good see step D48.
5. Write the dictionary again: `mix samen.catalog.dump --output schema.dict.json`.
6. `display_name` of a contact is a plain text, so it is not masked and an erasure does not reach it. The framework writes a neutral text
   there. Stored contacts are the person's to decide. On the running deployment, with its key store, count them:

       mix samen.names.clear_copies

   It opens each name, compares, changes nothing and prints counts, never a name: labels that repeat the name, labels of erased persons, and
   rows whose key is not readable. After a backup, `mix samen.names.clear_copies --apply` replaces the counted labels by `Contact` and
   `Erased contact`. Lists sorted by that label change their order, and there is no way back other than the backup. On a release
   without Mix call `Samen.ClearNames.run([])` and then `Samen.ClearNames.run(apply: true)` in the running app.

Find it: `rg -n 'status: :published|published_at:|breached:|converted_|archived_at:|role: :viewer|display_name:' lib priv test`

**Check.** `mix test` passes, a viewer's write on a framework page answers forbidden and a member's passes, and the counting command ends with
`0 repeat the name`.

Why: a role, a state and a name each have one place that decides. If skipped: calls that name an owned field fail, and labels stored
earlier keep the name. (CHANGELOG: "Changed: who may write the framework's own records, and what a write may say")

### D48. What a record may name, and the records only the framework writes

<!-- applies: `Samen\.(Scopes|Approvals)|archivable: true|FreeTextScan|:host_domains` in lib config -->

**When this applies.** Your app mounts Docs, Work, Support, Marketing, Billing or Approvals (`rg -n 'use Samen.Scopes|Samen.Approvals' lib`), has a
resource of its own with `archivable: true`, or uses `Samen.Pii.FreeTextScan`. There is no migration, and stored rows stay as they are.

1. `subject_key` and `subject_id` of a `Doc`, `Note` and `Task` are set together and name a row of the same organisation that is not
   archived. The key is `<scope>.<resource>` of a resource of your app or of the framework (`crm.person`). A test or seed that made up an id creates the row first.
2. `owner_id` of a `Doc`, `Note`, `Task` and `Project` is the person who writes, or an active member of the organisation. The members come from
   `config :samen_core, Samen.Identity.ActiveMember, membership: ...` (step D12), else from the Identity mount
   beside the scope, else from the framework's Identity. Where none of them exists, only the person's own id is accepted.
3. No actor writes `Invoice`, `Subscription`, `Payment`, `Entitlement`, `SubscriptionEvent` or `ConsentEvent`, an owner included. A page of yours that
   lets an admin enter one calls `Samen.Billing.ManualEntry` (`create_invoice/3`, `delete_invoice/3`, `delete_subscription/3`,
   `set_entitlement/3`) with the person's scope. A job, a webhook or a seed passes `authorize?: false`. A consent event is written by
   changing the subscriber.
4. Approve and reject through `Samen.Approvals.approve/3` and `reject/3`; the actions of the resource take no actor.
5. `:destroy_permanently` of a framework resource takes no actor: archive the row and let `Samen.Retention` remove it, or pass
   `authorize?: false` where removing it is the app's own work. An app's own resource keeps its policies for that action.
6. `archived_at` is no input of your own archivable resources: use `Samen.Archival.archive/2` and `restore/2`. An import that states the
   time uses `Ash.Changeset.force_change_attributes/2`.
7. A text with `Samen.Pii.FreeTextScan` (the text of a document, a note and a suppression among them) refuses an e-mail address and a phone
   number with its country code anywhere in it. Text about a person belongs in the vault-routed field (`secure_body`). The `reason` of an
   impersonation and of a reveal request is checked the same way.
8. Drop code that filled `completed_at` of a task, `closed_at` of a ticket, or the deadline of a ticket from its service level, unless you
   want another time: a value your write gives is kept. A changed service level keeps the deadline the ticket has.
9. With `Samen.Scopes.Support.SlaBreachWorker` in the crontab and no `Samen.Automation.Escalate` configured, tickets that are open past their
   deadline are flagged at the first run after the deploy, each with an audit event and no notification.
10. A satisfaction score outside 1 to 5 and service-level minutes below 1 are refused.
11. Write the dictionary and the API document again: `mix samen.catalog.dump --output schema.dict.json` and, where the app keeps one,
    `mix samen.verify.openapi ... --update`.

Find it: `rg -n 'subject_id:|owner_id:|Invoice|Entitlement|ConsentEvent|destroy_permanently|archived_at:|completed_at:|closed_at:|sla_breach_at:' lib priv test`

**Check.** `mix test` passes; an owner's direct create of an invoice answers forbidden, and one through `Samen.Billing.ManualEntry` leaves a
`billing_manual_entry` audit event.

Why: a record names what exists in its own organisation, and what counts money, consent or a decision has one writer. If skipped: the calls
above are refused at run time. (CHANGELOG: "Changed: what a record of the framework may name, and which records only the framework writes")

### D49. The agent-health page shows what the AI calls cost

**Operator part.** The agent adds the price list and the config; the person gives the prices the provider charges and, on the running deployment, compares the shown cost with the provider's bill.

<!-- applies: `samen_operator_routes` in lib -->

**When this applies.** Your app mounts `samen_operator_routes` and makes AI calls. The section is on `/operator/agents/:org_id` without a
change to your code. Without prices it says "No price configured" and names the models; without the model-call store (step C10) it
says that the calls are not recorded.

1. Add the prices to the config. The framework ships none. One entry per provider, model and first day:

       config :samen_core, Samen.AI.Trace,
         currency: "USD",
         prices: [
           %{provider: SamenAnthropic.Provider, model: "<model id>", from: ~D[2026-01-01],
             input: 3_000_000, cached_input: 300_000, output: 15_000_000}
         ]

   A rate is a whole number: millionths of the currency per million tokens, so 3.00 per million tokens is `3_000_000`. The numbers above show
   the form only; take yours from the provider's price list or your contract. If your app already has a `config :samen_core, Samen.AI.Trace`
   (`retention_days:`), add the two keys to it.
2. `provider:` and `model:` are matched exactly against the recorded call. A provider may answer with a dated name of a model; the page
   names each model without a price, and that is the name to use.
3. When a price changes, add an entry with the new first day (UTC) and leave the old one. Changing or removing an entry changes the shown
   cost of the days it covered.
4. The map form (`prices: %{"<model id>" => %{input_per_mtok: ...}}`) still works, for every provider and day. The app does not start with a
   rate that has more than six decimals, with an entry of another shape, or with two entries for the same provider, model and day.

The page covers the last 30 days, or the retention window if that is shorter. Embedding calls report no tokens, so they are counted without a cost. Tokens written to the provider's prompt cache are part of the
input and priced as such, unless the entry has a rate for them: `cache_write: 3_750_000` (step D98).

**Check.** Open `/operator/agents/:org_id` for an organisation with AI calls: a cost per agent and per day, and no model under "No price
configured". The person compares a day with the provider's bill.

Why: the token counts were recorded and nothing said what they cost. If skipped: the page shows the calls and says that no price is configured.
(CHANGELOG: "Added: what the AI calls of an organisation cost")

### D50. Workflows: who writes them, and what is checked when one is saved

**Operator part.** The agent edits the app's own code; the person runs the read-only list of step 3 on the running deployment and passes it to the workflows' authors.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation (`rg -n 'Samen.Scopes.Automation' lib`). There is no migration.

1. Creating, changing and deleting a workflow takes the `:admin` role. The builder page asks for it as well. Code of yours that
   writes a workflow with a person's scope passes the scope of an admin or an owner. Every active member still reads workflows.
2. The same code follows the owner rule: `owner_id` is the person themselves or an active member of the organisation with a role
   no higher than theirs, and an admin does not change the actions, conditions or trigger of a workflow that belongs to an
   `:owner`. `create` accepts neither `disabled_by_operator_at` nor `disabled_reason`; `operator_kill` sets them.
3. Each action a save adds is checked by its own `validate/2`. An action already stored stays as it is, and its workflow can be
   paused and renamed. List the stored ones that a save would refuse, so their authors can repair or remove them:

       mix samen.automation.check

   It changes nothing and prints ids, the action's kind and the reason. On a release without Mix, call
   `Samen.Automation.SavedCheck.run()` in the running app. An action module of your own must accept in `validate/2` every
   configuration you want to save.
4. A user id named as the recipient of `notify`, `send_email` or `enqueue_reminder` must be an active member of the workflow's
   organisation; otherwise the action fails with `invalid_recipient`. Use `"owner"` or `"org"`, or a member's id.
5. With `run_module:` configured, each event runs a workflow's actions at most once. A run that stopped part way ends as failed
   and is not repeated. A test that performs the same job twice and expects two effects now sees one.
   `Samen.Automation.RunRecord.claim/1` (`{:ok, run}` or `{:error, reason}`) takes the place of `mark_running!/1`.

Find it: `rg -n 'Automation.*Workflow|owner_id|mark_running!|Samen.Automation.Action' lib test`

**Check.** An admin can add a notification to a workflow and a member cannot. `mix samen.automation.check` ends with the number of
workflows it checked.

### D51. Timers run by themselves, and what is overdue waits for you

**Operator part.** The person counts what is due and held before the new release starts, and releases or drops the held rows afterwards; the agent edits the config.

<!-- applies: `Samen\.(Scopes\.)?(Automation|Outreach)\b|Samen\.AI\.Domain` in lib config -->

**When this applies.** Your app starts Oban with `Samen.Jobs.install_defaults/1` and mounts Automation, Outreach or the AI domain
(`rg -n 'Samen.Scopes.(Automation|Outreach)|Samen.AI.Domain' lib config`). There is no migration of its own; do steps D52 and D53 before you count.

1. `install_defaults/1` now schedules the scans of the resources in `:host_domains`: workflow schedules, reminders, escalations,
   outreach sequences and the agent watchdogs. An entry of your own for the same scheduler stays, and no second one is added. To
   keep a scan from running, leave its domain out of the running app or pause the workflow or sequence; `plugins: false` turns all off.
2. With Automation mounted, name its resources in `config/config.exs`, so that runs are logged and the reminder and escalation
   actions can write (your own module names, and `repo:` as in the first line):

       config :samen_core, Samen.Automation, workflow_module: MyApp.Automation.Workflow, run_module: MyApp.Automation.Run, repo: MyApp.Repo
       config :samen_core, Samen.Automation.Remind, reminder_module: MyApp.Automation.Reminder, repo: MyApp.Repo
       config :samen_core, Samen.Automation.Escalate, escalation_module: MyApp.Automation.Escalation, repo: MyApp.Repo

3. The person, after the migrations and before the new release starts: count what the scans will find in the production database. The command
   starts no job and changes nothing. It reads the columns of steps D52 and D53, so it answers with an `undefined_column` error before they are there.

       mix samen.jobs.overdue

   `due` runs within a minute after the start. `held` fell due more than a day ago and waits. On a release without Mix:

       bin/my_app eval 'Application.load(:my_app); Ecto.Migrator.with_repo(MyApp.Repo, fn _ -> IO.inspect(Samen.Jobs.Overdue.report()) end)'

   Should something under `due` not run either, pause its workflow or sequence, or cancel the reminder, before the start.
4. The person, at any time afterwards: answer the held rows, by id or all rows of one resource. A released row runs at the next scan;
   a dropped one ends without doing anything (a schedule goes on with its next time).

       mix samen.jobs.overdue --resource MyApp.Automation.Reminder --release --id <id>
       mix samen.jobs.overdue --resource MyApp.Automation.Reminder --drop --all

   On a release: `Samen.Jobs.Overdue.release(MyApp.Automation.Reminder, ["<id>"])` and `drop/2` in the running app. Until they are
   answered, a warning in the log counts them once an hour.
5. `install_defaults/1` also adds `Oban.Plugins.Lifeline`: a job that has been executing for an hour counts as lost and runs again. If
   a worker of yours can run longer, list the plugin yourself with a longer `rescue_after`; yours is kept.
6. An active schedule that has no next time gets one when it is next saved, or paused and resumed. A cron expression that cannot be
   read is refused on save. Code of yours that saves a workflow must pass one that can.

Find it: `rg -n 'install_defaults|Oban.Plugins.(Cron|Lifeline)|schedule_cron|next_fire_at|Samen.Automation' lib config test`

**Check.** A reminder made for one minute from now arrives. `mix samen.jobs.overdue` prints one line for each scan, with the numbers you
expect.

### D52. Workflows get columns for steps

**Operator part.** The agent writes and tests the migration in development; the person applies it to the production database before the new release starts, and runs the read-only dry run of step 3.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation (`rg -n 'Samen.Scopes.Automation' lib`). The new release reads the two columns, so a
page with workflows fails until they are there. Workflows run as before.

1. Add one migration, with your own repo and Workflow names. It derives the table and column names from the resource:

       defmodule MyApp.Repo.Migrations.AutomationWorkflowSteps do
         use Samen.Migration

         def up, do: Samen.Automation.Migration.add_steps(__MODULE__, MyApp.Automation.Workflow)
         def down, do: Samen.Automation.Migration.remove_steps(MyApp.Automation.Workflow)
       end

2. Migrate, then write the schema dictionary again: `mix samen.catalog.dump --output schema.dict.json`. `mix samen.verify.pii_classify`
   names `steps_from_digest` while the old dictionary is in place: it is a new text column. It holds a digest, never a person's data.
3. The person, once, on the running deployment or a copy of its database:

       mix samen.automation.convert

   It counts the workflows that step D54 converts, and lists by id those that will not (more than 10 actions) and
   the actions of a kind the app does not register. It changes nothing. Their authors shorten or split the listed ones. On a release
   without Mix, call `Samen.Automation.Convert.dry_run()` in the running app.

Find it: `rg -n 'Samen.Scopes.Automation|Automation.*Workflow' lib priv/repo/migrations`

**Check.** `mix samen.automation.convert` ends without an error, and the workflow page lists the workflows.

### D53. Workflow runs get a history

**Operator part.** The agent reserves the abbrev, edits the domain and the config, and writes and tests the migration in development; the person applies it to the production database before the new release starts.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation (`rg -n 'Samen.Scopes.Automation' lib`). The scope has a fifth resource, `Transition`,
and the run has columns for its step. The new release reads them, so workflows do not run until they are there. A workflow runs its
actions as before, and the history gets a row for each move.

1. Reserve an abbrev for the new resource, in your app, and name it in your domain:

       mix samen.abbrev.reserve --owner MyApp.Automation.Transition --propose

       use Samen.Scopes.Automation,
         # as before
         abbrevs: %{workflow: "...", reminder: "...", escalation: "...", run: "...", transition: "<abc>"}

2. Name the resource beside the run log in `config/config.exs`:

       config :samen_core, Samen.Automation,
         workflow_module: MyApp.Automation.Workflow,
         run_module: MyApp.Automation.Run,
         transition_module: MyApp.Automation.Transition,
         repo: MyApp.Repo

3. Add one migration, after the one of D52:

       defmodule MyApp.Repo.Migrations.AutomationRunStates do
         use Samen.Migration

         def up, do: Samen.Automation.Migration.add_run_states(__MODULE__, MyApp.Automation.Run, MyApp.Automation.Transition)
         def down, do: Samen.Automation.Migration.remove_run_states(MyApp.Automation.Run, MyApp.Automation.Transition)
       end

   It adds columns that are empty or have a default, so the release before keeps running on them. Its four indexes on the run table
   hold no row yet; making them reads the table once and holds back writes to it for that time.

   Add a second migration for the note of a person's decision. It adds one empty column to the new table; without it no workflow runs:

       defmodule MyApp.Repo.Migrations.AutomationDecisionNote do
         use Samen.Migration

         def up, do: Samen.Automation.Migration.add_decision_note(__MODULE__, MyApp.Automation.Transition)
         def down, do: Samen.Automation.Migration.remove_decision_note(MyApp.Automation.Transition)
       end

   Then run `mix samen.gen.indexes` (step C5) in development: it writes one migration that builds the index of the run list,
   `(org_id, inserted_at, id)`. `mix samen.verify.indexes` names it as long as it is missing.

4. Migrate, then write the schema dictionary again: `mix samen.catalog.dump --output schema.dict.json`. `mix samen.verify.pii_classify`
   names the new text columns while the old dictionary is in place. They hold step keys, resource names and ids, never a person's data. The note is the exception: its column holds a vault token.
5. A run that failed now stores the error kind its action answered, for example `delivery_failed` or `escalate_failed`, where it stored
   `action_failed`. Change a report or a test of your own that counts `action_failed`. Runs that are already stored keep their value.

Find it: `rg -n 'Samen.Scopes.Automation|run_module|action_failed' lib config test`

**Check.** `mix samen.verify.catalog_parity` passes, a workflow you start ends as `succeeded` in the run log, and the table of the new
resource has a row for each move of that run.

### D54. Workflows run as steps, on a queue of their own

**Operator part.** The agent edits the queue configuration and the tests; the person converts the stored workflows after the deploy and, for a way back, runs `--back` first.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation (`rg -n 'Samen.Scopes.Automation' lib`). A workflow is run as steps by one engine. A
list of actions is one step and does what it did. Do D52 and D53 first: without `transition_module` no workflow runs, and the log
names `automation_transition_module`.

1. An app that starts Oban with `Samen.Jobs.install_defaults/1` has the new queue `automation_steps`. If you list your queues yourself,
   or turn off some of the defaults, add it: `automation_steps: 3`.
2. When an action of a list fails, the finished actions are undone in reverse order: the last one done is the first one undone. Check an
   action kind of your own whose `undo/3` relied on another order.
3. Runs are jobs of `Samen.Automation.StepWorker`. Change a test, a report or an alert of your own that names
   `Samen.Automation.RunWorker` or drains only the queue `:automation`; a test drains `:automation_steps` too. The pinned definition of
   a new run holds `steps` where it held `actions`.
4. A save of a workflow gives its `actions` or its `steps`, not both. Code of yours that writes `actions` keeps working for a workflow
   of one step, and is refused for a workflow of several.
5. The person, during and after the deploy: nothing has to be stopped. While both releases run, each starts only runs it can finish, and
   the jobs the release before left are run once.
6. The person, once only the new release runs:

       mix samen.automation.convert            # counts, and changes nothing
       mix samen.automation.convert --apply

   It stores the steps of every workflow that has none, or whose list of actions was saved later. It changes no column the release
   before reads, and it lists the workflows it leaves as they are. When it ends with an error, run it again. Workflows run the same before
   and after it. On a release without Mix, call `Samen.Automation.Convert.dry_run()` and `Samen.Automation.Convert.convert()`.
7. The person, only for a way back to the release before, while the new release still runs:

       mix samen.automation.convert --back --dry-run
       mix samen.automation.convert --back

   It pauses the active workflows that release cannot run (those of several steps) and lists them, and it parks the runs that release cannot
   read. A workflow of one step needs no change. Run it again until it says `0 job(s) of runs still to finish`: that release does not take
   those jobs. Then start the release before. When the new release is back, `--apply` takes the parked runs out again. A run that waited or was held comes back
   held, and the listed workflows stay paused until an admin activates them. On a release without Mix, call
   `Samen.Automation.Convert.back_dry_run()` and `Samen.Automation.Convert.back()`.

Find it: `rg -n 'RunWorker|queue: :automation|queues:|definition\["actions"\]' lib config test`

**Check.** `mix samen.verify.oban_queues` passes, a workflow you start ends as `succeeded` in the run log, and its history has the moves
`start` and `ok`. After step 6, `mix samen.automation.convert` says that as many workflows hold their steps already as convert.

### D55. Workflows that start or wait on a change of a record

**Operator part.** The person chooses which resources send events; the agent writes the list into the config, compiles the app again and changes the calls of step 4.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation, and a workflow of yours starts when a record is created, changed or deleted, or has to
wait for that. Without this step workflows that start by hand or on a schedule run as before, and a save refuses a step that waits for an
event. Do D54 first.

1. The person chooses the resources. Each one named adds queries to its writes, in the same transaction: one for a creation, two for a change
   or a deletion, each by an index. On a development machine a change took between 2 and 3 ms with them and less than 1 ms without. Leave out a
   resource that is written in large numbers, such as imported rows or measurements, unless a workflow needs it.
2. The agent lists them in `config/config.exs`, not in `config/runtime.exs`, because the list is read when the resources compile:

       config :samen_core, Samen.Automation,
         event_resources: [MyApp.CRM.Company, MyApp.Dispatch.Load]

   A resource of the framework is compiled with the framework: run `mix deps.compile samen_core --force`, once for each environment you build.
3. A resource of yours that names the change itself keeps it and needs no entry. Written without `on:` it sends creations and changes; for
   deletions write `change(Samen.Automation.EventCapture, on: [:create, :update, :destroy])`.
4. `Samen.Automation.trigger_manual/2` looks the record up before it starts a workflow on it. Code of yours that passes a `record_id` handles
   `{:error, :record_not_found}`, `{:error, :wrong_resource}` (the workflow is for another resource), `{:error, :workflow_not_found}` and
   `{:error, :unavailable}`. Pass `scope:` where a person starts it: the record is read as that person, and the run keeps who it was.

Find it: `rg -n 'EventCapture|event_resources|trigger_manual' lib config test`

**Check.** Save a workflow for a resource of the list with a `wait` step of the mode `event`, start it on a record and change the record: the
run's history has a move with the cause `event`.

### D56. Who reads the framework's records, and who sends

<!-- applies: `use Samen\.Scopes|:host_domains|create_checked|EmailEvent` in lib config -->

**When this applies.** Your app mounts a scope of the framework, reads its records with an actor it builds itself, or sends a campaign
(`rg -n 'use Samen.Scopes|create_checked|EmailEvent' lib`). There is no migration, and stored rows stay as they are.

1. Every actor that reads a record of the framework has a role in the organisation. `Samen.Web.TenantActor` gives a page the role of the
   person's membership. Code of yours that builds an actor from an id and an organisation puts the role of the membership in it; a job, a
   seed or a webhook of the framework's kind passes `authorize?: false` with a filter on `org_id`.
2. The messages of a mailbox, the chat, the agent runs with their turns, and the replays need at least the member role. A page of yours that
   shows one of them calls `Samen.Web.TenantActor.assign_actor(socket, org_id, needs: :member)` and renders `actor_refused` for the state
   `:below_role`. Give a viewer who works with these pages the member role.
3. A reveal action needs at least the member role and the grant it needed.
4. Send through `Samen.Scopes.Marketing.Sends.create(send, scope, attrs)` where a person sends. `Send` and `EmailEvent` take no actor: your
   mail adapter and your worker write them with `authorize?: false`.
5. A member's change of the title, slug, body or excerpt of a published page or post is refused: publish and correct as an admin, or
   unpublish first.
6. `Samen.AI.Prompt.new_version/3` takes the scope of an admin. A seed of prompts uses one.
7. `owner_id` of a calendar event is the person who writes, or an active member of the organisation, as in step D48.
8. The tables of the fleet (`App`, `Credential`, `EnrollmentToken`, `Report`, `Directive`, `Assignment`) answer the operator, the fleet's administrator
   and the heartbeat only. A page of a tenant that showed one reads it in the operator area.
9. Write the dictionary and the API document again: `mix samen.catalog.dump --output schema.dict.json` and, where the app keeps one,
   `mix samen.verify.openapi ... --update`.

Find it: `rg -n 'actor: %\{|role: nil|create_checked|EmailEvent|new_version|MailMessage|Agent.Run' lib priv test`

**Check.** `mix test` passes; a viewer who opens the mailbox reads that the page needs the member role, and a member reads the messages.

Why: a role in the organisation is what lets a person read its records. If skipped: the calls above are refused at run time. (CHANGELOG:
"Changed: who may read the framework's own records")

### D57. Workflows in an app that has none

**Operator part.** The agent runs the generator and tests the migration in development; the person decides whether the app gets workflows and applies the migration to the production database before the new release starts.

<!-- applies: choice and `:samen_web` in mix.exs -->

**When this applies.** Your app has the web layer and does not mount Automation, and you want workflows. Without this step nothing
changes. An app that mounts Automation has them: its steps are D50 to D55, and D92 moves them into the framework.

1. Commit your work, then run `mix samen.gen.scope --workflows` in the app. It puts the framework's domain `Samen.Scopes.Automation`
   in the config, and writes one migration, one line in the router and `test/workflows_test.exs`. The app gets no module of its own for them.
2. When the command names something it does not find, it has written nothing. An app of v0.1.0 needs the labels `@current_org_labels` in its
   router, Identity in one of its domains and the framework's tables (step D33); the message says which is missing.
3. Read the config it wrote. `event_resources` holds `<App>.Vertical.Record` when the app has that resource. What a resource costs there, and how to
   choose, is in D55.
4. Run `mix ecto.migrate`, then `mix samen.catalog.dump --output schema.dict.json`, and commit the dictionary with the rest.
5. An `application.ex` that does not call `Samen.Jobs.install_defaults/1` needs the queues of D54 and the scans of the new resources by hand.

To take them out again before anybody made a workflow, roll the migration back and remove what step 1 wrote. What the rollback
does with the tables depends on the version its `down` names; step D93 says it.

Find it: `rg -n 'Samen.Scopes.Automation|samen_automation_routes' config lib`

**Check.** `mix test test/workflows_test.exs` passes: a workflow runs to its decision, and the decision takes it to its end. An admin who
is signed in finds "Automation" in the navigation.

### D58. An escalation in a workflow is a wait and a notice

**Operator part.** The agent reviews code that builds workflows; the person reads the list the dry run prints, converts, and tells the authors what changes.

<!-- applies: `Samen\.(Scopes\.)?Automation\b` in lib config -->

**When this applies.** Your app mounts Automation and a workflow has an `escalate` action. Do D54 first. There is no migration. Escalations of support
deadlines, dunning and chat are not touched.

1. The person, on the running deployment:

       mix samen.automation.convert            # changes nothing

   A line that begins with `escalation` names a workflow with one, by id, and says what happens to it. Most become the other actions, a wait and a
   notice. Until step 2 they work as before.
2. The person, after telling the authors: `mix samen.automation.convert --apply`. It is the command of step D54; run it again if you ran it before. On a
   release without Mix, call `Samen.Automation.Convert.dry_run()` and `Samen.Automation.Convert.convert()`.

   What changes for the authors: while a run waits for a record, another start for the same record is skipped, with the other actions of
   the workflow. Before, it ran those actions again and moved the deadline. A workflow that must act at every change is split in two: one that acts, and one that waits
   and tells. A run without a record, such as one of a schedule, waits and tells for each start.
3. A workflow whose line says that its escalation stays goes on to other steps beside it. An admin opens it in the editor and replaces the action by a step that
   waits and one that notifies.
4. Cases that are open are finished by the scan of the escalations, so leave it running. A record with an open case can be told of twice, once by the case and
   once by a new run.
5. Code of yours that saves a list of `actions` with `escalate` needs no change. Code that saves `steps` gets a refusal for it; write a `wait` step and a `notify`
   action. A test that looks for the text "Automation … fired for …" of a notification reads the workflow's name and the step's title now.

A way back to the release before is that of D54: it still finds the escalation in the list of actions. Runs that wait at that moment are parked and tell nobody
until this release is back.

Find it: `rg -n '"escalate"|:escalate|fired for' lib test priv`

**Check.** `mix samen.automation.convert` prints no line that begins with `escalation`, and the page of a run that waits shows its time.

### D60. Marketing emails: a link to unsubscribe, verified senders, one way to send

**Operator part.** The agent mounts the route, writes the config and changes the calls and tests; the person has the senders verified with the mail provider and says which organization uses which, lets the queue run empty before the new release starts, and opens a link on the running deployment.

<!-- applies: `Samen\.(Scopes\.)?Marketing\b` in lib config -->

**When this applies.** Your app mounts the Marketing scope: `rg -n 'use Samen.Scopes.Marketing' lib`. Do D46 first.

1. Mount the page that the link in an email opens, in a scope of your router without a pipeline: a mail program posts there without a session.

       scope "/" do
         samen_unsubscribe_routes(MyApp.Marketing)
       end

   Name its path in `config/config.exs`, with the prefix of the scope if it has one:

       config :samen_core, Samen.Marketing.Unsubscribe, paths: %{MyApp.Marketing => "/unsubscribe"}

   The address before it is the one of the sign-in emails, `config :samen_core, Samen.Delivery.AuthMailer, base_url: "https://" <> host` (B16).
   It has to be `https`. Without the path or the address no marketing email leaves, and a campaign says so.
2. The mail provider has to put headers into an email. `samen_postmark`, `samen_resend` and `samen_ses` do. An adapter of your own sends
   `config[:headers]`, a list of `{name, value}`, and `config[:from]` when it is there, and says so:

       def capabilities, do: [:headers]

3. A template with a `from_address` is sent from that address when it is the provider's own `from`, or when you list it for the organization:

       config :samen_core, Samen.Delivery.Senders,
         verified: %{"<org id>" => ["news@acme.example", "@letters.acme.example"]}

   An entry is an address or a domain with `@` before it. The person lists only what the mail provider has verified and what belongs to that
   organization; the addresses in use: `SELECT DISTINCT xxx_org_id, xxx_from_address FROM xxx_template` with the names of your `Template` table.
   With any other address a campaign stops and says so. A template without one uses the provider's.
4. A template may say where the link stands: `{{unsubscribe_url}}` in its text or HTML. Without it the link is added at the end.
5. `Samen.Scopes.Marketing.SendWorker` sends a row that exists, once, and needs the name of the Marketing domain in its job. Code of yours that makes
   such a job calls `SendWorker.queue(send, org_id)` in the transaction that creates the row; code that calls
   `Samen.Web.Marketing.Reads.enqueue_send/3` has nothing to change and handles one more answer, `{:error, :not_queued}`. The settings
   `:marketing_send_module` and `:marketing_repo` are not read any more. A test that runs the worker expects `{:cancel, reason}` for an email that is
   refused or failed: it is not tried again, because an error may have been an accepted email.
   Find them: `rg -n 'SendWorker|marketing_send_module|marketing_repo' lib config test`
6. Before the new release starts, the person stops new single emails and lets the queue run empty. This counts what is left:

       SELECT count(*) FROM oban_jobs WHERE worker = 'Samen.Scopes.Marketing.SendWorker' AND state NOT IN ('completed', 'cancelled', 'discarded');

   A job of the earlier release that is still there is cancelled and sends nothing; its row stays queued.
   Before going back to the earlier release, do the same: stop new single emails and go back when the count is 0. The earlier release sends whatever
   job it finds and does not look at the row, so a job that is left could send its email again.

**Check.** The person sends a campaign to an address of their own and opens the link in the email: the page asks, and nothing has changed yet. The
button unsubscribes: the subscriber is `unsubscribed` and on the suppression list, and a second campaign counts the person as refused.

Why: people stop these emails with one click, in the email or in their mail program, and mail providers ask bulk senders for it (RFC 8058). If
skipped: campaigns stop with the reason that the page to unsubscribe is not set up. (CHANGELOG: "Added: a marketing email has a link to unsubscribe")

### D61. Emails of a sequence: sent at most once, to a contact, with a link to unsubscribe

**Operator part.** The agent writes the migration, names the contacts, mounts the route and changes the calls and tests; the person applies the migration to the production database before the new release starts, and afterwards decides about the enrollments that wait.

<!-- applies: `Samen\.(Scopes\.)?Outreach\b` in lib config -->

**When this applies.** Your app mounts the Outreach scope: `rg -n 'use Samen.Scopes.Outreach' lib`. Do steps 2 and 3 of D60 as well: they are about the mail provider and hold for these emails too.

1. Name the resource of the people the emails go to, the CRM's `Person`, in the module that mounts the scope:

       use Samen.Scopes.Outreach,
         contact: MyApp.Crm.Person,
         ...

   The email goes to the first address in its field `emails` at the moment of sending. An adapter of your own that looked the address up by itself
   gets it from `config[:resolve_recipient]`, as for every other email.
2. Add two columns and an index to the emails of the sequences:

       defmodule MyApp.Repo.Migrations.SequenceEmailClaim do
         use Samen.Migration

         def up, do: Samen.Sequences.Migration.add_claim(__MODULE__, MyApp.Outreach)
         def down, do: Samen.Sequences.Migration.remove_claim(MyApp.Outreach)
       end

   It changes no stored row, and the earlier release runs on with the columns there. The person applies it before the new release starts.
3. Mount the page to unsubscribe for this scope too, under a path of its own, in a scope of your router without a pipeline, and name the path:

       samen_unsubscribe_routes(MyApp.Outreach, path: "/unsubscribe/contact")

       config :samen_core, Samen.Marketing.Unsubscribe,
         paths: %{MyApp.Marketing => "/unsubscribe", MyApp.Outreach => "/unsubscribe/contact"}

4. Of `config :samen_core, Samen.Sequences.SendWorker` keep `step_send_resource` for the jobs of the earlier release, and `adapter` with `adapter_config`
   when the app has no `:delivery_provider`. `sequence_resource` and `enrollment_resource` are not read any more.
5. The action `:mark` of `StepSend` is gone; only the worker says how an email ended. An email that failed is not tried again. Code of yours that read
   `status == :failed` as "will be retried" reads it as "not known whether it arrived". There is one more state, `:handed_to_provider`.
   Find them: `rg -n 'StepSend|Sequences\.(SendWorker|resolve_outcome|reload)' lib config test`
6. After the deploy, an enrollment whose current email the earlier release had marked as failed waits for a decision when it comes up. The person
   opens `/crm/sequences` and chooses for each one that "Needs a decision": go on without the email, or send it again.

A way back: leave the two columns in place. The earlier release does not send an email that was being sent at that moment; after the next deploy of this
release it waits for a decision.

**Check.** The person enrolls a contact with an address of their own into a sequence with two steps. The email arrives once and has a link; the button on its
page ends the enrollment, and the second email does not come.

Why: a contact gets each email once, can stop them with one click, and an email nobody can account for is shown instead of repeated. If skipped:
no email of a sequence leaves: without `contact:` or the page every step is blocked, with the reason on `/crm/sequences`; without the migration the
new release cannot read its emails. (CHANGELOG: "Changed: an email of a sequence is sent at most once")

### D62. Sequences become workflows

**Operator part.** The agent writes the migration, adds the queue and changes the calls and tests; the person applies the migration to the production database before the new release starts, and converts the sequences when no server runs the earlier release any more.

<!-- applies: `Samen\.(Scopes\.)?Outreach\b` in lib config -->

**When this applies.** Your app mounts the Outreach scope: `rg -n 'use Samen.Scopes.Outreach' lib`. An app without it skips the whole step, also when it has workflows. Do D61 first. Steps 3 to 5 need the Automation
scope (D57) as well; without it the sequences go on as they are, and only steps 1 and 2 are needed.

1. Add the columns that let an email belong to a run of a workflow, and a sequence name its workflow:

       defmodule MyApp.Repo.Migrations.SequenceRuns do
         use Samen.Migration

         def up, do: Samen.Sequences.Migration.add_runs(__MODULE__, MyApp.Outreach)
         def down, do: Samen.Sequences.Migration.remove_runs(MyApp.Outreach)
       end

   It changes no stored row, and the earlier release runs on with the columns there. The person applies it before the new release starts. The way down is
   refused by the database once a run has an email.
2. `:resume` takes a paused enrollment only. Code of yours that resumed a stopped one enrolls the contact again instead:
   `rg -n ':resume' lib test`. `StepSend.enrollment_id` can be empty now, for an email of a run.
3. An app that starts Oban with `Samen.Jobs.install_defaults/1` has the new queue `automation_emails`. If you list your queues yourself, or turn off some of the
   defaults, add it: `automation_emails: 3`. A test that drains `:automation_steps` drains `:automation_emails` too, when its workflows send emails.
   The module that mounts Outreach has to be among `config :samen_core, :host_domains`, and `config :samen_core, Samen.Identity.ActiveMember` has to name your membership
   resource: the owner of each workflow is looked up there.
4. **Operator step.** When every server runs the new release, look at what the command would do, and then let it:

       mix samen.sequences.convert --domain MyApp.Outreach
       mix samen.sequences.convert --domain MyApp.Outreach --apply

   On a release without Mix call `Samen.Sequences.Convert.dry_run/1` and `apply/1`. Each sequence is one line: what becomes of it, how many enrollments are open, and the owner of its workflow, the
   longest-standing active owner of the organization. One that stays as it is has its reason there; the command can be run again. The workflow of a sequence is open to members, as the
   sequence was. Enrollments are not converted.
5. The last line counts the enrollments that are open. The sequence finishes them, and those contacts can be enrolled in the workflow when it has. Run the command again from
   time to time until it says 0: 1.0.0 has no engine for enrollments, and its migration does not start
   before (steps A1 and D59 of [from-v0.9.0.md](from-v0.9.0.md)).

A way back: leave the columns in place, and pause every workflow that sends emails before the earlier release starts (`/automation`). Their runs are held; the earlier release
sends nothing for them. Start the workflows again when the new release is back, and each run goes on where it stood. Without the pause nothing is sent either, but the earlier release logs an error for
each run that comes due, a contact enrolled in the workflow meanwhile gets no run, and the runs go on later. Do not enroll contacts in a converted sequence on the earlier
release: it does not know the workflow, and the sequence would send them its own emails.

**Check.** The person enrolls a contact with an address of their own in a converted sequence, on `/crm/sequences`. The email arrives once, and the page of the run says "Delivered".

Why: what a sequence can do is what every workflow can do, on one page and with one history. If skipped: without the migration the new release cannot read its sequences or their
emails; without the queue a run with an email never starts; without the conversion the sequences go on as before. (CHANGELOG: "Added: a workflow sends emails and waits for a reply, and sequences become workflows")

### D63. Datasets for evals of AI features

**Operator part.** The agent writes the migration, and the evals the person wants; the person applies the migration to the production database with the deploy, and starts and pays for every live run.

<!-- applies: `Samen\.AI\.Domain` in config lib -->

**When this applies.** Your app mounts `Samen.AI.Domain`: `rg -n 'Samen.AI.Domain' config`. An app without it has nothing to do; `mix samen.ai.eval` with a dataset in a file needs no table.

1. `Samen.AI.Domain` has an eighth table, `ai_eval_dataset`. Unless you added `Samen.AI.Migration` in this upgrade, which creates it, add:

       defmodule <App>.Repo.Migrations.SamenAiEvalDataset do
         use Samen.Migration

         def up, do: Samen.AI.EvalDataset.Migration.up(__MODULE__)
         def down, do: Samen.AI.EvalDataset.Migration.down()
       end

2. If your `config/config.exs` names a repo for each part instead of `config :samen_core, :repo` (step D30), add
   `config :samen_core, :samen_ai_eval_dataset_repo, <App>.Repo`.
3. Run `mix deps.compile samen_core --force`, `mix ecto.migrate` and `mix samen.catalog.dump --output schema.dict.json`, and commit the dictionary.
4. Optional: write a dataset for an AI feature and add `mix samen.ai.eval <file>` to your CI. "Is the feature still good enough" in `docs/guides/ai-quickstart.md` shows how.

   The person starts this part. The answers CI reads come from a live run, which costs money and needs the provider's key. First look at what it may cost, and then start it:

       mix samen.ai.eval priv/ai_evals/<name>.json --live
       mix samen.ai.eval priv/ai_evals/<name>.json --live --max-cost 0.50 --record

The migration changes no other table, and the release before runs on with the table there.

**Check.** `mix samen.verify.agent_install` reports nothing, in an app with an agent.

Why: a changed prompt or model can make answers worse without a test failing. If skipped: reading or writing a stored dataset fails with an error of the database, and
`mix samen.verify.agent_install` names the table; everything else runs on. (CHANGELOG: "Added: evals of an app's AI features")

### D64. Your own records ask for a role, and a closed conversation takes no messages

<!-- applies: `use Samen\.Resource|Samen\.(Scopes\.)?Chat\b` in lib config -->

**When this applies.** Your app has a table of its own (`rg -n 'use Samen.Resource' lib`), or mounts Chat (`rg -n 'use Samen.Scopes.Chat' lib`). There is no migration.

1. Run `mix samen.verify.resources`. Lines that contain `role —` name the actions of your own tables that somebody below a viewer may read with, or somebody below a member may
   write or reveal with. They are printed only; the step stays green.
2. Put the role first in the policies it names. A generated resource had one policy for all four types; make two of it:

   ```elixir
   policy action_type(:read) do
     forbid_unless({Samen.Policy.RoleAtLeast, role: :viewer})
     authorize_if(Samen.Policy.OrgScope)
   end

   policy action_type([:create, :update, :destroy]) do
     forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
     authorize_if(Samen.Policy.OrgScope)
   end

   policy action(:reveal_note) do
     forbid_unless({Samen.Policy.RoleAtLeast, role: :member})
     authorize_if(actor_present())
   end
   ```

   Ask for `:admin` where your page does. An action that is open to a lower role on purpose says why: `samen do open_writes(rate: "a viewer rates an article") end`, or
   `open_reads(...)` for a read or a generic action.
3. Every actor your code builds itself has a role now, as in step D56: a job, a test or a seed that passes only an `org_id` is refused. The key of an API carries its role already.
4. When nothing is printed any more, change the line in `ci.sh` to `mix samen.verify.resources --role-floors`. From then on the step fails on such an action.
5. Chat: a message in a conversation with the status `:closed` is refused, with the sentence "This conversation is closed, so it takes no new messages. Reopen it first." If your code closes
   conversations, a member opens one again with the button "Reopen" on its page.

Find it: `rg -n 'Samen.Policy.OrgScope|actor: %\{org_id' lib test`

**Check.** `mix samen.verify.resources --role-floors` ends with `OK`, and `mix test` passes.

Why: a role in the organisation is what lets a person read or change its records, for your tables as for the framework's. If skipped: your tables keep the policies they have, and the
step prints what it found. (CHANGELOG: "Changed: an app's own records ask for a role, and a closed conversation takes no messages")

### D65. A sequence takes contacts while it is active, and closing a conversation is recorded

**Operator part.** The agent changes the code and the tests; the person looks at the sequences that are in use and sets their status before the new release starts.

<!-- applies: `Samen\.(Scopes\.)?(Outreach|Chat)\b` in lib config -->

**When this applies.** Your app mounts the Outreach scope (`rg -n 'use Samen.Scopes.Outreach' lib`): steps 1 to 3. Or it mounts Chat (`rg -n 'use Samen.Scopes.Chat' lib`): step 4. There is no
migration.

1. A contact is enrolled in a sequence with the status `:active` only. A new sequence is a `:draft`, so code, seeds and tests of yours that create one and enroll contacts in it pass
   `status: :active`: `rg -n ':enroll|Outreach.Sequence' lib test priv`. `:enroll` answers for the others with an error on `sequence_id`, a sentence you can show.
2. A sequence with the status `:archived` sends no more emails. Its enrollments become `:paused` with the reason `:manual` when their next email is due, and `/crm/sequences` shows them as "Paused
   (sequence archived)" at once. `:resume` and `:send_again` are refused until the sequence is active again; then a person resumes each enrollment. The enrollments of a draft go on.
3. **Operator step.** Before the new release starts, list the sequences that are not active and still have open enrollments, and decide for each one. One whose emails should go on becomes
   active; an archived one that stays so stops:

       select s.<seq>_id, s.<seq>_name, s.<seq>_status, count(*)
       from <seq>_sequence s join <enr>_enrollment e on e.<enr>_sequence_id = s.<seq>_id
       where s.<seq>_status <> 'active' and s.<seq>_workflow_id is null and e.<enr>_status in ('active', 'blocked')
       group by 1, 2, 3;

   `<seq>` and `<enr>` are the abbreviations of the two tables; `priv/abbrev_registry.json` has them.
4. The page of a conversation has the buttons "Close" and "Reopen" for members. Each change of the status, also by code of yours, writes `conversation_closed` or `conversation_reopened` to the
   audit chain in the same transaction, so the database needs the audit tables, as it does for archiving a record.

A way back: nothing is stored that the earlier release does not know. It enrolls contacts whatever the status says, and leaves the paused enrollments paused.

**Check.** On `/crm/sequences` the form offers the active sequences and no others.

Why: who gets the emails of a sequence follows what its status says. If skipped: enrolling in a draft or an archived sequence is refused, and the enrollments of an archived one stop at their next
email. (CHANGELOG: "Changed: a sequence takes contacts while it is active, and a conversation is closed on its page")

### D70. The framework describes more of its tables

<!-- applies: `Samen\.(Scopes|Replay)|:host_domains|versioned:` in lib config -->

**When this applies.** Your app has a `schema.dict.json` and mounts Primitives, Tags, Views, Locations, Calendar, Analytics, Billing, Support,
Marketing, SalesOps, CMS, Docs, Work, Automation, Chat, Mailbox or Outreach, records replays, or has a versioned resource. Those tables and the rows of a custom object, their fields and relationships now carry descriptions, synonyms and units. No column, migration or behaviour changes; only committed files do.

1. Write the dictionary again: `mix samen.catalog.dump --output schema.dict.json`. Until then the gate answers `schema.dict.json is stale`.
2. If you have a `catalog_meaning.baseline`, run `mix samen.verify.catalog_meaning --shrink`. It takes out the entries that are described
   now; until then the gate names each of them. When no entry is left it removes the file: commit that too. From then on every table and field
   needs a description, and the file does not come back. A file that is there with `# ceiling: 0` goes the same way. Entries that are left are tables of
   your own: keep the file until they are described.
3. Run `mix samen.verify.catalog_meaning`. A table of your own keeps its names: a framework synonym that is one of them is left out of the
   dictionary by itself. A synonym you wrote has one owner in an app, so the gate names it when it is the name of another table, or when
   a field of yours uses a word the framework has for a table (`supplier` for a vendor). Change your own word.
4. If you commit `openapi.v1.json` and it shows one of these tables, run `mix samen.verify.openapi` with its `--update`. An app with the API that has no such file
   makes it once, because the `ci.sh` of a new app compares it:
   `mix samen.verify.openapi --router <App>Web.Api.Router --version v1 --update`. Commit the files.

Find it: `rg -n 'Samen.Scopes.(Primitives|Tags|Views|Locations|Calendar|Analytics|Billing|Support|Marketing|SalesOps|Cms|Docs|Work|Automation|Chat|Mailbox|Outreach)|Samen.Replay|versioned:' lib`

**Check.** `mix samen.verify.catalog_meaning` ends with `OK`, and the dictionary check of `ci.sh` passes.

### D80. What an organisation pays you stands in your own book

**Operator part.** The agent wires the checkout, changes the app's access checks and adds the release function; the person stops the app, reads the dry run on the production database and runs it with `--apply`.

<!-- applies: `billing_checkout_mirror|AshCheckoutMirror|Billing\.Platform` in lib config -->

**When this applies.** Your app sells plans to its organisations, and `config :samen_core, :billing_checkout_mirror` names
`Samen.Billing.AshCheckoutMirror`, or did once. That module writes the subscription among the organisation's own billing rows, beside what the
organisation sells its customers. `Samen.Billing.PlatformMirror` writes it to the operator's book, where the operator console counts it. An
app that never sold a plan does point 2 only.

1. Wire both slots to the operator's book, and write your plans there (`Samen.Billing.Platform.sync_plans/2`):

   ```elixir
   platform = %{namespace: <App>.Operator, repo: <App>.Repo, otp_app: :<app>}
   config :samen_core, :billing_checkout_mirror, {Samen.Billing.PlatformMirror, platform}
   config :samen_core, :billing_mirror, {Samen.Billing.PlatformMirror, platform}
   ```

2. `Samen.Scopes.Billing.Entitlement`, the module with `entitled?/4` and `entitled_direct?/4`, is `Samen.Billing.Entitlements` now, with the same functions.
   It answers for a subscription an organisation has in its own book. Where your app asks whether an organisation may use a feature it
   bought **from you**, ask `Samen.Billing.Platform.entitled?(platform, org_id, :feature)`. A usage limit it bought from you is
   `Samen.Billing.Quota.within_limit?(org_id, metric, quantity, platform: platform, usage_event: <App>.Billing.UsageEvent)`; capture that usage
   without a `subscription_id`. What was captured with the subscription of the organisation's own book goes along for the running period when it moves (point 4). Code that reads `custom["tenant_org_id"]` of the operator's customers calls `Samen.Billing.Platform.tenant_of/1`.
3. On an app with `lib/<app>/release.ex`, add a function for the command:

   ```elixir
   def platform_rows(args) when is_list(args) do
     platform = %{namespace: <App>.Operator, repo: <App>.Repo, otp_app: :<app>}
     server_command(args, fn args, _mods, io -> Samen.Billing.PlatformRows.command(platform, <App>.Billing, args, io.out) end)
   end
   ```

   `server_command/2` is the private function `account_create/1` of that file uses.
4. Stop the app, take a backup, and list the subscriptions. This changes nothing:

   ```
   mix samen.billing.platform_rows --operator <App>.Operator --billing <App>.Billing
   bin/<app> eval '<App>.Release.platform_rows([])'
   ```

   Then run it again with `--apply --count <the number it printed>` (`["--apply", "--count", "2"]` in the release), and start the new release.
   - *in both books*: your book keeps its own state, and the organisation's row stops counting.
   - *the organisation's only*: your book gets the subscription with the same state and period.
   - *cannot move* says why. Without a plan of yours at the provider's price, write the plan first (point 1), or name one with
     `--subscription <id>=<plan>`.
   - *not known* is what an organisation sells its own customers, unless you know better.

An organisation may use afterwards what it could before, with the same end or a later one. A subscription the provider calls unpaid gives no access
in your book. A feature that is not in your plan ends with the provider's next event, unless you add it to the plan. The organisation's own
row stays, inactive and without the provider's reference, because earlier usage and invoices refer to it; the usage events of the running period count for the subscription in your book. Each move has an audit event, `billing_platform_row`.

Find it: `rg -n 'AshCheckoutMirror|Scopes.Billing.Entitlement|entitled|tenant_org_id' lib config test`

**Check.** The dry run says `no subscription to move`, and the operator console shows each paying organisation with its plan.

If skipped: the operator console does not count what is in the organisations' books, and the organisation sees your bill among its own sales.

### D81. Billing and Support in the framework, once

**Operator part.** The agent changes the config, the code and the raw SQL that names the operator's tables, and writes the migration; the person decides whether the app does this step, and applies the migration in step D82.

<!-- applies: choice and `Samen\.(Scopes\.)?(Billing|Support)\b` in lib config -->

**When this applies.** Your app mounts Billing or Support (`rg -n 'use Samen.Scopes.(Billing|Support)' lib`) and you want the framework's own in place of your mounts.
Your mounts go on working, so you can do this at any time, or not at all. An app with an operator has them twice, for its organisations and for its own company. Here each becomes one
set of tables: the rows of your company are those of the operator organisation. Do both together, or one now and the other later; an app without Support leaves out what is said of it. It needs step D34 first, and the app stopped for step D82. When step D80 applies to your app, finish it in a release before this one.

The examples are for `MyApp.Billing`, `MyApp.Support` and `MyApp.Operator`. An app with one mount of a scope leaves out `merged_from:` and `merged_prefixes:` for it. A generated app has Support in
`MyApp.Operator` alone: `adopted_from: MyApp.Operator`, with the abbrevs its `support:` list has there.

1. In `config/config.exs`, put `Samen.Scopes.Billing` in the place of `MyApp.Billing`, and `Samen.Scopes.Support` in the place of `MyApp.Support`, in `ash_domains` and in
   `config :samen_core, :host_domains`. `MyApp.Operator` leaves both when nothing is mounted in it any more.
2. Say which tables it uses. Take each abbrev from the `abbrevs:` of your two mounts:

       config :samen_core, Samen.Scopes.Billing,
         adopted_from: MyApp.Billing,
         prefixes: [
           customer: "aba", subscription: "abb", plan: "abc", price: "abd", invoice: "abe",
           payment: "abf", usage: "abg", entitlement: "abh", subscription_event: "abi", usage_event: "abj"
         ],
         merged_from: MyApp.Operator,
         merged_prefixes: [
           customer: "aca", subscription: "acb", plan: "acc", price: "acd", invoice: "ace",
           payment: "acf", usage: "acg", entitlement: "ach", subscription_event: "aci", usage_event: "acj"
         ]

       config :samen_core, Samen.Scopes.Support,
         adopted_from: MyApp.Support,
         prefixes: [
           ticket: "ada", conversation: "adb", message: "adc", agent: "add",
           sla: "ade", macro: "adf", csat: "adg", csat_survey_token: "adh"
         ],
         merged_from: MyApp.Operator,
         merged_prefixes: [
           ticket: "aea", conversation: "aeb", message: "aec", agent: "aed",
           sla: "aee", macro: "aef", csat: "aeg", csat_survey_token: "aeh"
         ]

   `config :my_app, operator_org_id:` has to name the operator organisation in the build that migrates: it says whose rows the second set holds.
3. Delete `lib/my_app/billing.ex` and `lib/my_app/support.ex`, and remove the two `use` from `MyApp.Operator`; a module that then holds nothing goes as well. Your own code names the framework's modules:
   `Samen.Scopes.Billing.Customer` for `MyApp.Billing.Customer` and for `MyApp.Operator.Customer`, `Samen.Scopes.Support.Ticket` for both tickets. The places are the wiring of checkout and mirror,
   the maps `tags_scope_resources` and `operator_plane` of the config, a page of your own, seeds and tests.
   Leave the router, `namespace:` of the platform map of step D80, stored rows and old migrations as they are: a namespace they name means the framework's modules.
4. Which organisation a customer of yours stands for is a column of its own, `account_org_id`. The migration moves `custom["tenant_org_id"]` into it and takes the definition of that
   custom field away. Read it with `Samen.Billing.Platform.tenant_of/1`. A seed that creates such a customer uses
   `Samen.Billing.Platform.stand_for(Samen.Scopes.Billing.Customer, org_id, attrs) |> Ash.create!()`.
   For Support: the scan of the deadlines, `Samen.Scopes.Support.SlaBreachWorker`, finds the one table by itself, for all organisations and your own desk. Keep one entry for it in the
   crontab, without `args` that name a ticket abbrev, and remove `config :samen_core, :support_sla_ticket_abbrev`.
5. SQL of your own that reads one of the operator's tables reads the organisations' table now and says whose rows it wants. When your app registers `:revenue_rollup` in
   `config :samen_core, :rollups`, that is one of them: the rebuild gets `WHERE <subscription_event>_org_id = '<operator_org_id>'`. The other direction needs a look too: SQL that reads all rows of an
   organisations' table finds yours there as well.
6. If you added an index, a trigger or a column to one of these tables, declare it as in point 6 of step D33. A column on an operator's table needs one of the same name and type on the
   other.
7. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.BillingAndSupportSuites do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 5, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 3, otp_app: :my_app, repo: MyApp.Repo)
       end

   Version 4 is Billing and version 5 is Support. An app that does Billing first gives `version: 4`, and has a second migration for Support, from 5 back to 4.
   With step D90 in the same migration, `up` says `version: 6`, with step D91 `version: 7`, and with step D92 `version: 8`. An app that did one of these three before says its version in `up` and `version: 3` in
   `down`; its way back is then to roll back all of these migrations and to start the release from before the first of them. After step D98 `up` says
   `version: 9`; its way back is to roll back this migration and that of step D98, to run `migrate` of the release before, which does step D98 again, and to start it.
   After step D99 `up` says `version: 10`, and its way back is the same with the migration of step D99 too.
8. `mix samen.schema.status`, `mix ecto.migrate`, `mix ecto.rollback`, `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate. When the first lists columns without the
   NOT NULL or the default that the framework's table has, bring them to it in a migration of your own before this one, as
   `pawchart/priv/repo/migrations/20261228100000_billing_columns_as_the_resource_says.exs` does for Billing and `20261229100000_support_columns_as_the_resource_says.exs` for Support. They stop at a NULL and fill none.
   A generated app needs a small one in any case, for both sets. The time of a subscription change is kept to the microsecond, and an app made with v0.1.0 has no unique index on
   the provider's reference of a subscription yet:

       defmodule MyApp.Repo.Migrations.BillingAsTheFrameworkHasIt do
         use Ecto.Migration

         # subscription and subscription_event of each of your two maps
         @sets [{"abb", "abi"}, {"acb", "aci"}]

         def up do
           for {subscription, event} <- @sets do
             execute("ALTER TABLE #{event}_subscription_event ALTER COLUMN #{event}_occurred_at TYPE timestamp")
             create_if_not_exists unique_index("#{subscription}_subscription", ["#{subscription}_provider_subscription_ref"], name: "#{subscription}_subscription_provider_ref_index")
           end
         end

         # the framework's Billing and your former mounts both read the tables like this
         def down, do: :ok
       end

   Give such a migration to production in a release before the one with this step: it changes nothing for the code that runs, and the dry run of step D82 compares the tables as they are.
   When it stops because a reference is there twice, two rows stand for one subscription at the provider: keep the one your provider shows, and run it again.

Find it: `rg -n 'Scopes.(Billing|Support)|(Billing|Support|Operator)\.(Customer|Subscription|Plan|Price|Invoice|Payment|Usage|Entitlement|SubscriptionEvent|UsageEvent|Ticket|Conversation|Message|Agent|Sla|Macro|Csat|CsatSurveyToken)|tenant_org_id|_subscription_event|support_sla' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 5`, or a later one after steps D90 to D92, and a line that starts with `names of` for each of the two. The operator console shows your accounts with their plans and your desk
with its tickets, and an organisation's pages show its own customers and tickets only.

Why: a fix of Billing or Support then reaches the app with the release, and a report or a rule about them is written once. If skipped: nothing changes.
(CHANGELOG: "Added: Billing as a domain of the framework, and once in an app" and "Added: Support as a domain of the framework, and once in an app")

### D82. The day Billing and Support become one

**Operator part.** The person runs the read-only dry run against the production database, settles what it lists, stops the app, takes a backup, applies the migration and starts the new release.

<!-- applies: choice and `Samen\.(Scopes\.)?(Billing|Support)\b` in lib config -->

**When this applies.** You did step D81. The migration of its point 8, when your app has one, is in production already.

1. While the site is up, run from the new release against the production database: `mix samen.schema.status`, or without Mix
   `bin/<app> eval 'Ecto.Migrator.with_repo(<App>.Repo, fn repo -> Samen.Schema.Status.dry_run(repo) |> Samen.Schema.Status.format() |> Enum.each(&IO.puts/1) end)'`. It changes nothing, says for each table how many rows move and what of your
   own goes with it, and exits with an error when the migration would refuse:
   - *a row of another organisation in the operator's set*: it belongs to the organisations' set, or to nobody. Decide for each, with a backup.
   - *a row of the operator organisation in the organisations' set*: somebody entered it on that organisation's own billing page. Remove it, or give it to the organisation it is of.
   - *a value both sets have where the table allows one*, such as a provider's reference: a subscription that stands in both books. Step D80 settles it, from a release that does not have step D81 yet. For Support it is a ticket
     made from the same chat in both desks, or a link of a survey that is in both tables: remove the one that is wrong.
2. Stop the app, every server of it. The release before reads the tables that go, so it must not run during the migration or after it.
3. Take a backup of the database.
4. `bin/<app> eval '<App>.Release.migrate'` from the new release. It is one transaction: it moves everything, or stops with the reason and has changed nothing. One million rows of the operator
   beside half a million customers of organisations took 24 seconds on a development machine; an ordinary operator's book takes less than a second.
5. Start the new release.

**The way back.** Stop the new release, run `mix ecto.rollback` from it, or without Mix `bin/<app> eval 'Ecto.Migrator.with_repo(<App>.Repo, &Ecto.Migrator.run(&1, :down, step: 1))'`, and start the release before. The operator's tables are there again, with every row of the operator organisation,
those written since included. This took 18 seconds for the million rows. A tag that somebody put on a ticket of your desk after the day is filed under the organisations' key, `support.ticket`: the row stays, and the
release before does not show it.

Find it: `rg -n 'merged_from' config`

**Check.** The operator console shows the same number of paying accounts, the same revenue and the same number of open tickets as before the day.

If skipped: a release with step D81 in it does not start on a database without the migration, and says so.

### D83. What the scopes of API keys open

**Operator step.** The person runs this read-only command against the production database after step D82, and decides which clients get a new key.

<!-- applies: choice and `KeyAuthPlug` in lib -->

**When this applies.** You did step D82, and your app gives API keys to clients (`<app>/lib/<app>_web/api/key_auth_plug.ex` is there).

A scope names a domain in small letters, `billing` or `operator`, or one resource of it, `billing.customer`. A suite you had once keeps the name of your former domain. Billing and Support, where you had them
twice, go by the name of the organisations' domain, `billing` and `support`. A key that says `operator` keeps its scope, and opens what is published under `operator` still: the framework's
Identity, when it came from that module and your API publishes it, and the resources your own module has there.

1. Run `mix samen.api_keys.reach`, or `bin/<app> eval 'Samen.Scope.ApiKeyReach.command(<App>.Repo)'`. It lists each live key with a scope that names the second of two former domains, or that opens nothing, by its
   id and its organisation, and says for every scope what it opens now. It changes nothing.
2. For a client that needs something else, make a new key with the scope it needs on the organisation's API-key page, give it to the client, and revoke the old one. A key that opens nothing can be revoked.

Billing and Support have no routes in the API of a generated app, so in most apps the list is about keys that opened nothing there before either.

Find it: `rg -n 'json_api|AshJsonApi' lib`

**Check.** The command says `Nothing to do`, or you know the client of every key it lists.

If skipped: nothing changes. A client whose key opens nothing gets the answer it got before.

### D85. Your app keeps its abbrevs in a file of its own

<!-- applies: no `:abbrev_registry` in config -->

**When this applies.** Every app. The database changes only for a table with a prefix of the framework. Do it as step A4, before the first compile.

An app used to reserve its abbrevs in the framework's own `samen_core/priv/abbrev_registry.json`, and to carry them over at each upgrade.
Now they are in `priv/abbrev_registry.json` of the app. Two apps may use the same abbrev.

1. In the new tree's `samen_core`, take your rows out of the file they were reserved in:

       mix samen.abbrev.extract --from <old samen tree>/samen_core/priv/abbrev_registry.json --owner <App> --app-dir <your app>

   It prints how many rows it wrote. Give `--owner` again for modules your app has under another name, such as one you added to your copy
   of the framework. Is the new tree your old checkout updated in place, then its file is the one to read. The command only reads it.
2. In `config/config.exs`:

       config :samen_core, :abbrev_registry, Path.expand("../priv/abbrev_registry.json", __DIR__)

3. An app whose `Dockerfile` compiles `samen_core` before it copies the app's source copies `priv/abbrev_registry.json` before that as
   well. The `Dockerfile` of the generator copies the source first. The file is read while the app is built, not while it runs.
4. Commit both files. Never edit the registry by hand: `mix samen.abbrev.reserve --owner <App>.Shop.Order --propose`, run in the app, or
   with `--app-dir` in `samen_core` while the app does not compile. The generators write into it too.

The command refuses, and writes nothing, when one of your abbrevs is a prefix of the framework's own tables; it names both owners, and no
flag allows it. That table gets another abbrev: see "A table with a prefix of the framework" below. An abbrev that starts with `q` stays
yours if a table has it, and no new one can: those are kept for tables of later releases.

A suite of the framework whose default abbrev your app has for another table gets another name, before its table exists. The compile
error has the command and the line for the config, for example:

    mix samen.abbrev.reserve --owner Samen.Scopes.Identity.Org --propose
    config :samen_core, Samen.Scopes.Identity, prefixes: [org: "<the abbrev it printed>"]

**Check.** `mix samen.verify.prefixes`, which your gate runs, compares the file with the tables of the database. A table that no resource
declares, such as a rollup of your own, has no row yet: the message has the command that reserves it.

Find it: `rg -n 'abbrev_registry' config Dockerfile`

If skipped: the build reads the framework's file and says so, and from version 1.0 on it stops.

#### A table with a prefix of the framework

Only when the command refused. The example is `MyApp.Reports.VisitCount` with the table `era_visit_count`: `era` is the framework's.

1. Find every clash. The command lists them all, one line for each. Leave each one out, and the rest is written:

       mix samen.abbrev.extract --from <old samen tree>/samen_core/priv/abbrev_registry.json --owner MyApp --app-dir <your app> --leave-out era

2. Do point 2 above (the config line), then reserve another abbrev. It prints the one it took, here `avc`:

       mix samen.abbrev.reserve --owner MyApp.Reports.VisitCount --propose --app-dir <your app>

3. Give it to the resource: `abbrev: "avc"`, and `table "avc_visit_count"`. The attributes keep their names. Then find what names the
   table or a column as text, such as the SQL that fills a rollup, a report or a trigger function, and change it too:
   `rg -n '\bera_|pii_era_' lib priv config test`. Leave the migrations that ran as they are.
4. Add this migration, after the ones you have. It renames the table, its columns, constraints and indexes, and moves the rows of the
   catalog. It copies no data, and vault tokens stay valid.

   ```elixir
   defmodule MyApp.Repo.Migrations.GiveVisitCountItsOwnAbbrev do
     use Samen.Migration

     def up, do: rename_abbrev("era", "avc", "visit_count")
     def down, do: rename_abbrev("avc", "era", "visit_count")

     defp rename_abbrev(old, new, name) do
       execute("""
       DO $$
       DECLARE
         new_table regclass;
         item text;
       BEGIN
         ALTER TABLE #{old}_#{name} RENAME TO #{new}_#{name};
         new_table := '#{new}_#{name}'::regclass;

         FOR item IN SELECT attname FROM pg_attribute
                     WHERE attrelid = new_table AND attnum > 0 AND NOT attisdropped AND attname ~ '^(pii_)?#{old}_' LOOP
           EXECUTE format('ALTER TABLE %s RENAME COLUMN %I TO %I', new_table, item, regexp_replace(item, '^(pii_)?#{old}_', '\\1#{new}_'));
         END LOOP;

         FOR item IN SELECT conname FROM pg_constraint WHERE conrelid = new_table AND conname ~ '^#{old}_' LOOP
           EXECUTE format('ALTER TABLE %s RENAME CONSTRAINT %I TO %I', new_table, item, regexp_replace(item, '^#{old}_', '#{new}_'));
         END LOOP;

         FOR item IN SELECT c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                     WHERE i.indrelid = new_table AND c.relname ~ '^#{old}_' LOOP
           EXECUTE format('ALTER INDEX %I RENAME TO %I', item, regexp_replace(item, '^#{old}_', '#{new}_'));
         END LOOP;

         UPDATE tam_table SET tam_table_name = '#{new}_#{name}' WHERE tam_table_name = '#{old}_#{name}';
         UPDATE fld_field SET fld_table_name = '#{new}_#{name}',
           fld_column_name = regexp_replace(fld_column_name, '^(pii_)?#{old}_', '\\1#{new}_') WHERE fld_table_name = '#{old}_#{name}';

         IF to_regclass('tnt_field') IS NOT NULL THEN
           UPDATE tnt_field SET tnt_table_name = '#{new}_#{name}' WHERE tnt_table_name = '#{old}_#{name}';
         END IF;
       END $$
       """)
     end
   end
   ```

5. Run `mix ecto.migrate`, write the dictionary again (`mix samen.catalog.dump --output schema.dict.json`) and commit it with the
   registry. `mix samen.verify.prefixes` and your gate then pass.

The release before cannot read the renamed table. The migration runs with the others while the site is down, and a way back to that
release starts with `down` of this one.

### D86. Samen by its git tag

<!-- applies: choice and `samen_\w+, path:` in mix.exs -->

**When this applies.** From `v0.9.0`, the first release with a tag that an app can take, on. It is for an app that holds a copy of Samen or names a checkout beside it, and it is
your choice: an app may stay on the path. Do it after D85, with the app green on the tree of that release.

An app takes Samen by the tag of a release. `mix.lock` records the commit, and the next upgrade is another tag and its guide.

1. Find what your app added to its copy of Samen or changed there. In a checkout of Samen with its whole history:

       scripts/vendor_report <the directory of your app that holds samen_core>

   It compares every file with the texts Samen ever had, names the release your copy is closest to, and writes nothing.
2. Settle the list. **Until it is empty the app stays on the path**, with D85 done.

   - *Added:* move the file into the app, under a namespace of the app's own (`<App>.…`, never `Samen.…`): a later release may define a module of that name. Step A3, "An app that holds a changed copy of
     Samen", has a table of what goes where.
   - *Changed:* take them one by one. A newer Samen does it already: drop yours. It belongs into Samen: propose it there, and wait for the release that has it. Only your app needs it: use the
     option, callback or config key that is there for it, or ask for one.
   - *Removed:* the tag brings the file back. Make sure the app does without your change.
   - `samen_core/priv/abbrev_registry.json` is listed as changed when your names were in it. Step D85 took them out; nothing else to do.

3. In `mix.exs`, name the tag for each package of Samen the app has, and nothing by `path:`:

   ```elixir
   {:samen_core, git: "https://github.com/ckluis/samen.git", tag: "v0.9.0", subdir: "samen_core", override: true},
   {:samen_web, git: "https://github.com/ckluis/samen.git", tag: "v0.9.0", subdir: "samen_web"},
   {:samen_postmark, git: "https://github.com/ckluis/samen.git", tag: "v0.9.0", subdir: "samen_postmark"},
   ```

   All of them have the same tag. `override: true` stands on `samen_core` only: the other packages name it by path, and it says that they all use this one.
4. Run `mix deps.get`, commit `mix.lock`, and delete the copy. What in the app names a path of the copy, such as a script or a link in a document, now finds Samen in
   `deps/samen_core/`, which holds the whole repository: `rg -n '<directory of the copy>' . --glob '!deps'`.

An app with a `Dockerfile` does step D87 with it.

**Check.** `rg -n 'path:' mix.exs` finds no package of Samen, `rg -n '"samen_' mix.lock` shows one commit, and your gate is green.

Find it: `rg -n 'samen_\w+, path:' mix.exs`

If skipped: nothing changes. You go on updating the copy or the checkout by hand.

### D87. The image is built from the app alone

**Operator step.** The person builds the image, on a machine with git access to the repository of Samen, deploys it and signs in; the way back is the image before.

<!-- applies: choice and `COPY` in Dockerfile -->

**When this applies.** You did step D86, and the app has a `Dockerfile`.

The image was built from the directory that held the app and Samen. Now it is built from the app, and the build fetches Samen by its tag.

1. The files come with D86. Generate an app with the generator of the release (`mix samen.gen.app … --deploy --tag v0.9.0 --no-compile`), and take its `Dockerfile` and `.dockerignore`. Keep the
   lines you changed in yours.
2. Build where git reaches the repository of Samen: `docker build .` in the directory of the app, or `fly deploy` there, without `--dockerfile` and without a directory above it.
3. Deploy as you always do. The migrations, the environment and the database are the same.
4. Sign in, and open a page that shows a protected value.

The way back is to deploy the image before. Nothing is restored.

**Check.** The image builds on a machine that has no checkout of Samen, and `bin/<app> eval 'Application.load(:samen_core); IO.puts(Application.spec(:samen_core, :vsn))'` in it prints the version of the tag.

Find it: `rg -n 'COPY samen_' Dockerfile`

If skipped: the build stops at `COPY samen_core`, because there is no such directory any more. The release that runs goes on.

### D90. Tasks, events, documents, tags, locations, analytics and saved views in the framework

**Operator part.** The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.

<!-- applies: choice and `Samen\.Scopes\.(Work|Calendar|Docs|Tags|Locations|Analytics|Views)\b` in lib config -->

**When this applies.** An app that wants to use the framework's Work, Calendar, Docs, Tags, Locations, Analytics or Views instead of its
own mount, at any time, one of them or all together. An app that keeps its mounts has nothing to do.

The tables, their names and their rows stay. A tag stays on its record, a task keeps its project and its subtasks, and a text that refers to a
task (`work.task`) still finds it. The example is for an app whose own domains are `MyApp.Work` and `MyApp.Tags`.

1. In `config/config.exs`, put the framework's domain in the place of yours, in `ash_domains` and in `config :samen_core, :host_domains`:
   `Samen.Scopes.Work` for `MyApp.Work`. Then say which tables it uses. Take each abbrev from the `abbrevs:` of your `use`; a mount
   without `abbrevs:` has the ones in the last column.

       config :samen_core, Samen.Scopes.Work, adopted_from: MyApp.Work, prefixes: [project: "abp", task: "abt"]
       config :samen_core, Samen.Scopes.Tags, adopted_from: MyApp.Tags, prefixes: [tag: "abg", tagging: "abh"]

   | domain | names to give | without `abbrevs:` |
   |---|---|---|
   | `Samen.Scopes.Work` | `project`, `task` | `wpj`, `wtk` |
   | `Samen.Scopes.Calendar` | `event` | always given |
   | `Samen.Scopes.Docs` | `doc`, `note` | always given |
   | `Samen.Scopes.Tags` | `tag`, `tagging` | always given |
   | `Samen.Scopes.Locations` | `location` | always given |
   | `Samen.Scopes.Analytics` | `product_event` | `pae` |
   | `Samen.Scopes.Views` | `saved_view` | always given |

   One you leave out stops the build, and the error prints the block. The map belongs in `config/config.exs`, never in `config/runtime.exs`.
2. Remove your own module with its `use Samen.Scopes.Work`, and use the framework's modules in your own code: `Samen.Scopes.Work.Task` for
   `MyApp.Work.Task`. An app that lists the suite and still has its own module does not start, and names the module. Leave the router, stored
   rows and old migrations as they are: a namespace they name means the framework's modules. The lines `Samen.Analytics, product_event_resource:`
   and `:tags_scope_resources` may stay as they are too.
3. If you added an index, a trigger or a column to one of these tables yourself, declare it as in point 6 of step D33.
4. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.RecordSuites do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 6, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 5, otp_app: :my_app, repo: MyApp.Repo)
       end

   `down` says the version your last such migration has: 3 when Billing and Support are still your own mounts. If you move another of the
   suites later, add one more migration like this one, with `version: 6` in both. If you want steps D81 and D82, do them first.
5. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate.
6. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status`. It changes
   nothing, exits with an error when the migration would refuse, and lists what step D33 describes in point 8. The migration builds missing lookup
   indexes, on the organisation of each table and on what a task says about a person or a company. It builds no unique index: when the one that keeps a
   tag's name, a tag on a record or a saved view's name unique is missing, it refuses, and your own migration adds it first.
7. Then the person migrates, and starts the new release after it. The release before runs on the moved tables, so nothing has to stop. To go
   back, start the release before, then `mix ecto.rollback` from the new one. Tables, rows and the built indexes stay.

The page of a task shows the fields you add to it (step D32), and the forms for a new task and a new project ask for those your customers fill in.

Find it: `rg -n 'Scopes\.(Work|Calendar|Docs|Tags|Locations|Analytics|Views)' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 6`, and one line that starts with `names of` for each suite you moved. Open a
task made before the move, with its subtasks and its tags.

Why: a fix or a new field of these resources then reaches the app with the release, with no module of its own to compare. If
skipped: nothing changes.
(CHANGELOG: "Added: Work, Calendar, Docs, Tags, Locations, Analytics and Views as domains of the framework")

### D91. Contacts and deals, vendors and leads, campaigns, sequences and mailboxes in the framework

**Operator part.** The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.

<!-- applies: choice and `Samen\.Scopes\.(Crm|SalesOps|Marketing|Outreach|Mailbox)\b` in lib config -->

**When this applies.** An app that wants to use the framework's Crm, SalesOps, Marketing, Outreach or Mailbox instead of its own mount, at
any time, one of them or all together. SalesOps and Outreach refer to contacts: move Crm with them, or before. An app that keeps its mounts has
nothing to do.

The tables, their names and their rows stay, protected fields among them. A campaign that is being sent goes on, an unsubscribe link in an email
sent before keeps working, and so does a workflow about contacts. The example is for an app whose own domains are `MyApp.Crm` and `MyApp.Marketing`.

1. In `config/config.exs`, put the framework's domain in the place of yours, in `ash_domains` and in `config :samen_core, :host_domains`:
   `Samen.Scopes.Crm` for `MyApp.Crm`. Then say which tables it uses. Take each abbrev from the `abbrevs:` of your `use`; a mount
   without `abbrevs:` has the ones in the last column, in the order of the second.

       config :samen_core, Samen.Scopes.Crm,
         adopted_from: MyApp.Crm,
         prefixes: [company: "aba", person: "abb", pipeline: "abc", opportunity: "abd", attachment: "abe"]

   | domain | names to give | without `abbrevs:` |
   |---|---|---|
   | `Samen.Scopes.Crm` | `company`, `person`, `pipeline`, `opportunity`, `attachment` | `cmp`, `per`, `pip`, `opp`, `att` |
   | `Samen.Scopes.SalesOps` | `vendor`, `lead` | always given |
   | `Samen.Scopes.Marketing` | `campaign`, `segment`, `subscriber`, `template`, `send`, `email_event`, `suppression`, `consent_event` | `mca`, `msg`, `msu`, `mtp`, `msn`, `mee`, `msp`, `mce` |
   | `Samen.Scopes.Outreach` | `sequence`, `enrollment`, `step_send` | always given |
   | `Samen.Scopes.Mailbox` | `connection`, `mail_message` | always given |

   One you leave out stops the build, and the error prints the block. A mount with `json_api: true` gets `json_api: true` in its map too, and the
   API's router lists `Samen.Scopes.Crm`. The map belongs in `config/config.exs`, never in `config/runtime.exs`.
2. Remove your own modules with their `use Samen.Scopes.Crm`, and use the framework's modules in your own code: `Samen.Scopes.Crm.Person` for
   `MyApp.Crm.Person`. An app that lists the suite and still has its own module does not start, and names the module. Leave the router, stored
   rows and old migrations as they are: a namespace they name means the framework's modules. The `paths:` of `Samen.Marketing.Unsubscribe`
   and the `event_resources` of your workflows may stay as they are too.
3. An app that uses the fields of step D32 on one of these resources changes the key in `config :samen_core, :operator_fields` to the framework's
   module, `"Samen.Scopes.Crm.Company"`. The columns stay.
4. If you added an index, a trigger or a column to one of these tables yourself, declare it as in point 6 of step D33.
5. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.SalesSuites do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 7, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 6, otp_app: :my_app, repo: MyApp.Repo)
       end

   `down` says the version your last such migration has. If you move another of the suites later, add one more migration like this one, with
   `version: 7` in both. If you want steps D81 and D82, do them first. Its tables
   must be as the migrations of this guide leave them: an app with campaigns has done step D46 before, one with sequences steps D61 and D62.
6. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate.
7. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status`. It changes
   nothing, exits with an error when the migration would refuse, and lists what step D33 describes in point 8. The migration builds missing lookup
   indexes on the organisation of each table. It builds no unique index: when one that keeps a send, an email address or a mailbox message
   from being stored twice is missing, it refuses, and your own migration adds it first.
8. Then the person migrates, and starts the new release after it. The release before runs on the moved tables, so nothing has to stop, and
   each of the two sends what the other has queued. To go back, start the release before, then `mix ecto.rollback` from the new one. Tables, rows
   and the built indexes stay.

The pages of a contact and of a campaign show the fields you add to them (step D32), and the forms for a contact, a campaign and a segment
ask for those your customers fill in.

Find it: `rg -n 'Scopes\.(Crm|SalesOps|Marketing|Outreach|Mailbox)' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 7`, and one line that starts with `names of` for each suite you moved. Open a
contact and a campaign made before the move, and an unsubscribe link of an old email.

Why: a fix or a new field of these resources then reaches the app with the release, with no module of its own to compare. If
skipped: nothing changes.
(CHANGELOG: "Added: Crm, SalesOps, Marketing, Outreach and Mailbox as domains of the framework")

### D92. Workflows, conversations and content in the framework

**Operator part.** The agent changes the config and the code and writes the migration; the person runs the read-only dry run against the production database, settles what it lists, and applies the migration before the new release starts.

<!-- applies: choice and `Samen\.Scopes\.(Automation|Chat|Cms)\b` in lib config -->

**When this applies.** An app that wants to use the framework's Automation, Chat or Cms instead of its own mount, at any time, one of
them or all together. An app that keeps its mounts has nothing to do.

The tables, their names and their rows stay, protected fields among them. A run that waits goes on, a schedule keeps its next time, a reminder comes
once, and a page keeps its history. The example is for an app whose own domains are `MyApp.Automation` and `MyApp.Cms`.

1. In `config/config.exs`, put the framework's domain in the place of yours, in `ash_domains` and in `config :samen_core, :host_domains`:
   `Samen.Scopes.Automation` for `MyApp.Automation`. Then say which tables it uses. Take each abbrev from the `abbrevs:` of your `use`; a mount
   without `abbrevs:` has the ones in the last column, in the order of the second.

       config :samen_core, Samen.Scopes.Automation,
         adopted_from: MyApp.Automation,
         prefixes: [workflow: "aba", reminder: "abb", escalation: "abc", run: "abd", transition: "abe"]

   | domain | names to give | without `abbrevs:` |
   |---|---|---|
   | `Samen.Scopes.Automation` | `workflow`, `reminder`, `escalation`, `run`, `transition` | `awf`, `arm`, `aes`, `sar`, `atr` |
   | `Samen.Scopes.Chat` | `chat_thread`, `chat_participant`, `chat_message`, `chat_disclosure_setting` | `cth`, `chp`, `cmg`, `cds` |
   | `Samen.Scopes.Cms` | `page`, `post`, `block`, `media`, `navigation`, `seo_meta` | `cpg`, `cpt`, `cbl`, `cmd`, `cnv`, `csm` |
   | the same | `page_version`, `post_version`, `block_version` | always from the registry |

   The names of Chat are longer here than in your `use`: `thread` there is `chat_thread` here. The three histories of Cms have no place in a `use`. Their
   abbrevs are in the registry of your app, `priv/abbrev_registry.json`, beside `MyApp.Cms.Page.Version`, `MyApp.Cms.Post.Version` and
   `MyApp.Cms.Block.Version`. A name you leave out stops the build, and the error prints the block. The map belongs in `config/config.exs`,
   never in `config/runtime.exs`.
2. Remove your own modules with their `use Samen.Scopes.Automation`, and use the framework's modules in your own code:
   `Samen.Scopes.Automation.Workflow` for `MyApp.Automation.Workflow`. An app that lists the suite and still has its own module does not start,
   and names the module. Leave the router, stored rows and old migrations as they are: a namespace they name means the framework's modules. The lines
   `workflow_module:`, `run_module:`, `transition_module:`, `reminder_module:` and `escalation_module:` may stay, or go: the engine finds the
   resources of a listed suite by itself. A crontab of your own keeps the names of the scans it has.
3. An app that uses the fields of step D32 on one of these resources changes the key in `config :samen_core, :operator_fields` to the framework's
   module, `"Samen.Scopes.Automation.Workflow"`. The columns stay. A run takes no field in the vault: the engine writes it with an upsert.
4. If you added an index, a trigger or a column to one of these tables yourself, declare it as in point 6 of step D33.
5. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.WorkflowSuites do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 8, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 7, otp_app: :my_app, repo: MyApp.Repo)
       end

   `down` says the version your last such migration has. If you move another of the suites later, add one more migration like this one, with
   `version: 8` in both. If you want steps D81 and D82, do them first. Its tables must be as the migrations of this guide leave them: an app
   with workflows has done steps D52 and D53 before.
6. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate.
7. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status`. It changes
   nothing, exits with an error when the migration would refuse, and lists what step D33 describes in point 8. The migration builds missing lookup
   indexes. It builds no unique index: when one that keeps an event from starting a workflow twice is missing, it refuses, and your
   own migration adds it first. It refuses too when the history of the runs lacks the trigger that keeps a move from being changed.
8. Then the person migrates, and starts the new release after it. The release before runs on the moved tables, so nothing has to stop, and
   each of the two does the scans and the steps the other has queued. To go back, start the release before, then `mix ecto.rollback` from the new
   one. Tables, rows and the built indexes stay.

The editor of a workflow, the page of a run, the page of a conversation and an article of the knowledge base show the fields you add to them
(step D32), and the editor and the forms for a conversation and an article ask for those your customers fill in.

Find it: `rg -n 'Scopes\.(Automation|Chat|Cms)' lib config test`

**Check.** `mix samen.schema.status` prints `installed at version 8`, and one line that starts with `names of` for each suite you moved. Open a
workflow with its runs and a conversation made before the move, and let one scheduled workflow come due.

Why: a fix or a new field of these resources then reaches the app with the release, with no module of its own to compare. If
skipped: nothing changes.
(CHANGELOG: "Added: Automation, Chat and Cms as domains of the framework")

### D93. A suite in an app that has none of it

<!-- applies: choice -->

**When this applies.** An app that wants one of the framework's suites it has never mounted, such as Chat, Cms or Tags. For Automation use step D57,
whose command writes all of this. An app that has its own mount uses the step that moves it: D33, D34, D81, D82, D90, D91 or D92.

1. In `config/config.exs`, add the framework's domain to `ash_domains` and to `config :samen_core, :host_domains`. It needs no `adopted_from:`,
   no `prefixes:`, no module and no line in the abbrev registry: the tables get the framework's own names. SalesOps and Outreach need
   `Samen.Scopes.Crm` in both lists too.
2. Add a migration with the newest timestamp of the directory, as in point 5 of step D92, with `version: 8` in `up`. In `down` write the version your
   last such migration has: 8 when that one says 8 already. It creates the tables of the suites that are new in the lists.
3. Add the pages to the router, where the suite has some: `samen_chat_routes(:chat, Samen.Scopes.Chat, ...)`. The documentation of each macro in
   `Samen.Web.Router` says what else it wants; Chat wants `Samen.Web.Chat.Presence` in the supervision tree.
4. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate. The migration goes to production like every other, before the new release starts.

To take the suite out again, roll the migration back and remove the lines. A `down` that names a version before 8 drops the tables while they are empty
and refuses once one holds a row. A `down` that names 8, in an app that was at 8 before, drops nothing: the tables stay as they are, with their rows and
their entries in the catalog, and the suite finds them when you list it again.

Find it: `rg -n 'Samen\.Scopes\.' config lib`

**Check.** `mix samen.schema.status` prints `installed at version 8` and one line that starts with `names of` for the suite.

Why: such a suite has no module of its own to keep up with a release. If skipped: nothing changes.
(CHANGELOG: "Added: Automation, Chat and Cms as domains of the framework")

### D94. Four fields nothing fills are no longer public

<!-- applies: `\b(online_at|subscriber_count|idempotency_key|custom):` in lib priv test -->

**When this applies.** Your code, a seed or a test passes one of these fields to an action of the framework, or a client of your API reads one:

| Resource | Field | Instead |
|---|---|---|
| Chat participant | `online_at` | nothing: `Samen.Web.Chat.Presence` says who is online |
| the email of a sequence (`StepSend`) | `custom` | nothing: the framework never read it |
| the email of a campaign (Marketing `Send`) | `idempotency_key` | nothing: the row itself keeps an email from going out twice |
| Marketing `Segment` | `subscriber_count` | the page counts the subscribers when it is read |

A line the search finds may be about something else: `idempotency_key` of a usage event stays as it is, and so does a field of your own with one of these names.

1. Take the field out of the call. An action that gets one answers `No such input`.
2. Tell the clients of your API: the four fields are no longer in its answers. Write the committed description again: `mix samen.verify.openapi --router MyAppWeb.Api.Router --version v1 --update`.
3. `mix samen.catalog.dump`, then your tests and your gate.

The columns stay, with what is in them. There is nothing to migrate.

Find it: `rg -n '\b(online_at|subscriber_count|idempotency_key|custom):' lib priv test`

**Check.** Your tests pass, and `mix samen.verify.openapi` finds no difference.

Why: nothing filled these fields, so a page, a client or a model that reads them learns something that is not so. If skipped: a call that passes one is refused.
(CHANGELOG: "Changed: a field nothing fills is not offered"; "Changed: what a service level and a segment show is measured")

### D95. The API answers 404 for a suite you switch off

<!-- applies: `AshJsonApi\.Router` in lib -->

**When this applies.** Your app has an API endpoint of its own (`lib/my_app_web/api/endpoint.ex`). Do it whether or not a suite is off: while everything is
on the line does nothing. A new app generated with `--api` has the plug.

1. In the endpoint, put the plug between the one that reads the key and the ones that look at the query:

   ```elixir
   plug(MyAppWeb.Api.KeyAuthPlug)
   plug(Samen.Api.SuiteGate, router: MyAppWeb.Api.Router)
   ```

2. Write the committed description again when a suite is off: `mix samen.verify.openapi --router MyAppWeb.Api.Router --version v1 --update`. The routes of that suite leave the file.
3. A page of your own that is about a suite follows its switch when you say so: `on_mount {Samen.Web.SuiteGate, :crm}` in its `live_session`, or
   `plug Samen.Web.SuiteGate, :crm` for a controller. The framework's pages, menus, files and search follow it by themselves.

Which suites are off is one line, `config :samen_core, Samen.Suites, off: [:chat]`, and `mix samen.suites --plan off chat` says before what stops.
If skipped: a request for a suite that is off is refused with 403 instead. (CHANGELOG: "Added: a suite can be switched off")

### D96. Switch a suite off, and on again

**Operator step.** The person decides which suites the app does not use, reads the plan against the production database, changes the config line, restarts the app, and releases what was held once a suite is on again.

<!-- applies: choice and `Samen\.Scopes\.` in lib config -->

**When this applies.** Your app lists a suite in `config :samen_core, :host_domains` that nobody uses. It is a choice: without it every listed suite is on, as before. A suite your
app still mounts in a module of its own has no switch. Do steps D95 and D97 first.

1. Read what stops: `mix samen.suites --plan off chat`, for each suite, against the production database. It changes nothing. In a release without Mix:
   `bin/my_app eval` or a remote console with `Samen.Suites.Plan.off(:chat, MyApp.Repo) |> Samen.Suites.Plan.lines() |> Enum.each(&IO.puts/1)`.
2. Write the line and restart: `config :samen_core, Samen.Suites, off: [:chat]`, in `config/config.exs` or `config/runtime.exs`. The app does not start with a line it cannot follow, and says what to write.
3. The tables and rows stay, and so do export, erasure and retention. Nothing is deleted.

An app that is generated now starts with `off: [:billing]`. Yours has Billing on until you write the line, so do not copy that line from a generated app when your organisations bill their own customers.

To switch it on again, take the suite out of the line and restart. Nothing that was missed goes out by itself:

- Runs of workflows that had something to do while Automation was off are held. On the page of the workflow's runs an admin presses "Let held runs go on". An event that happened meanwhile starts no workflow afterwards.
- A campaign that stopped goes on when a person presses Continue. A single marketing email that ended with `suite_off` is sent again by hand.
- What a scan finds more than a day late is held: `mix samen.jobs.overdue` lists it, and step D51 says how to answer.

If skipped: nothing changes. (CHANGELOG: "Added: a suite can be switched off")

### D97. Your own pages, jobs and tools follow a suite

<!-- applies: every -->

**When this applies.** Every app. The framework's pages, jobs, workflow actions and tools ask by themselves whether their suite is on. Yours do when you say which suite they are of.

1. Add the check to your gate (`ci.sh`), after `mix samen.verify.tool_surface`: `mix samen.verify.suite_gates`. It names a page of a suite that you mount without a gate, an API without the plug of step D95, and
   a suite id that does not exist.
2. Find what of yours works with a suite: `rg -n 'Samen\.Scopes\.(Billing|Support|Crm|Marketing|Automation|Chat|Cms|Work|Outreach|Mailbox)' lib`.
   - A page: `on_mount: [{Samen.Web.SuiteGate, :crm}, …]`, first in its `live_session`; a controller: `plug Samen.Web.SuiteGate, :crm`; a link to it: `:if={Samen.Suites.on?(:crm)}`.
   - A job: ask `Samen.Suites.on?(:crm)` when it starts, and leave the row as it is when the answer is no.
   - An action for workflows, or a tool of an agent: `def suite, do: :crm`. While the suite is off nobody is offered it, and a step that has it fails with `suite_off`. Without `suite/0` it is always there.
3. A call with `authorize?: false` meets no policy, so it goes on while the suite is off. That is right for a deletion or an export. Where it sends, bills or shows something, ask first.

If skipped: your code goes on with a suite that is off. Its authorized calls are refused, and a page of yours shows that refusal and not 404. (CHANGELOG: "Added: a suite can be switched off")

### D98. Version 9 of the schema: addresses that are written to no more, and tokens written to the prompt cache

**Operator part.** The agent writes the migration; the person applies it before the new release starts and, in an app with Marketing or Outreach, runs the backfill once in the running app.

<!-- applies: `Samen\.Scopes\.(Marketing|Outreach)\b|Samen\.AI\.Domain\b` in lib config -->

**When this applies.** An app with Marketing or Outreach, in a mount of its own or the framework's, or with `Samen.AI.Domain` in its lists of domains. Such an app does not start before the migration
ran, and says so. An app with the AI domain alone does points 1, 2 and 6.

Somebody who unsubscribes means the address. The same address can stand on another record: a second subscriber, or a contact who is a subscriber too. From this release on,
an address that unsubscribed, that complained, or that the mail provider calls permanently wrong gets no email of a campaign, a sequence or a workflow in that
organization, whichever record holds it. The table keeps no address: a row holds a fingerprint made with a key of your key store.

1. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.StoppedAddresses do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 9, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 8, otp_app: :my_app, repo: MyApp.Repo)
       end

   `down` says the version your last such migration has. One migration may do this step together with D90 to D93: `up` then says `version: 9`. A migration that moves or adds
   a suite later says `version: 9` in both.
2. `mix ecto.migrate`, `mix samen.catalog.dump`, then your tests and your gate. A test that sends an email to an address after another record with it unsubscribed now sees the reason
   `suppression_list`.
3. An app with a mail provider of its own (`Samen.Delivery.Provider`) sets `bounce: :hard` in the `Samen.Delivery.ProviderEvent` of a bounce that is permanent, and `:soft` in that of another.
   Without it a bounce stops only the record, as before. The adapters for Postmark, Resend and Amazon SES do it.
4. A form of yours that asks for a new permission, and has it confirmed from that address, calls `Samen.Delivery.StoppedAddress.opted_in(MyApp.Repo, org_id, address)`. An import, an edit
   or a new record does not lift it.
5. **On the deployment, the person** migrates, starts the new release, and runs once in the running app (`rpc` needs a release with a node name, see the rules at the top of this guide):

       bin/my_app rpc 'IO.inspect(Samen.Delivery.StoppedAddress.backfill())'

   It stops the addresses of everybody who unsubscribed or complained before, and answers how many persons it read. Running it again changes nothing. `unfinished` counts those whose address could not be
   read; a job tries them again, and the operator's page Deliverability shows how many are left of each organization.

6. The table of model calls gets a column for how many of the input tokens were written to the provider's prompt cache. If your provider has a price of its own for them, add
   `cache_write:` to the entry of step D49, in the same unit as the others. A call from before the column stays empty and is priced as input, as it was; the page says how many such calls it has.

When a person is erased, their fingerprints go too. If another record of the organization holds the same address, that record may be written to again. Say so in your privacy notice if it matters to you.

The way back drops an empty list and keeps one that has entries. It drops the column with its counts.

Find it: `rg -n 'Scopes\.(Marketing|Outreach)|Delivery\.ProviderEvent' lib config`

**Check.** `mix samen.schema.status` prints `installed at version 9`, or 10 after step D99. Open the link to unsubscribe of an email you sent to a subscriber, and send to a second record with the same address: the email ends as `suppressed`.

Why: an address that was unsubscribed under one record is otherwise written to under the other, and a token written to the cache has a price of its own. If skipped: an app with one of the
scopes or the AI domain does not start.
(CHANGELOG: "Added: an address that unsubscribed gets no more emails, whichever record holds it"; "Added: tokens written to the prompt cache are priced at their own rate")

### D99. Much data: indexes, and columns that hold large amounts

**Operator part.** The agent writes the migration and changes the calls named below; the person reads the dry run against the production database, prepares the large tables first when it names some, and applies the migration before the new release starts.

<!-- applies: `Samen\.Scopes\.(Crm|Billing|Support|Marketing|Analytics|Automation)\b|_cents\b` in lib config priv -->

**When this applies.** Your app lists one of the framework's Crm, Billing, Support, Marketing, Analytics or Automation in `ash_domains`. It does not start before this migration ran: the
message names the version. An app that has its own modules for all six copies the indexes it wants from the table below, and does points 4 and 5. Point 5 is for every app that keeps
money in cents in a table of its own.

1. Add a migration with the newest timestamp of the directory:

       defmodule MyApp.Repo.Migrations.MuchData do
         use Ecto.Migration

         def up, do: Samen.Schema.up(__MODULE__, version: 10, otp_app: :my_app, repo: MyApp.Repo)
         def down, do: Samen.Schema.down(__MODULE__, version: 9, otp_app: :my_app, repo: MyApp.Repo)
       end

   `down` says the version your last such migration has. One migration may do this step together with D98, and with D90 to D93: `up` then says `version: 10`.
   A suite you list after this one (steps D90 to D93, with `version: 10` in both lines of its migration) gets its indexes with it.
   The migration also makes `BIGINT` of the columns that a large installation outgrows, because an `INTEGER` ends at 2,147,483,647, which is 21.4 million dollars in cents: the money in cents of
   Billing and of the monthly revenue (`mrr_revenue_rollup`), the metered quantities and their limits, and the milliseconds a workflow run took. The attributes stay as they are.
2. `mix ecto.migrate`, then your tests and your gate. A test that names all indexes of a table names the new ones too.
3. **On the deployment, the person** runs, from the new release and against the production database, `mix samen.schema.status`. It changes nothing, and it prints a
   `CREATE INDEX CONCURRENTLY` for every index that is missing, and names the columns that become `BIGINT`.
   - A table of up to a million rows: the migration builds its indexes, and writes to that table wait meanwhile. A table with a column that becomes `BIGINT` is written anew, and reading it waits too. On a laptop all 13 indexes over a million rows together took about a second; a busy server is slower.
   - A larger table: the migration refuses it and prints the same statements. Run them first, one at a time, outside a transaction, while the app runs: reading and writing go on. A build that was
     interrupted leaves an index that is not valid, which the migration refuses; `DROP INDEX CONCURRENTLY` it and build it again. The migration then finds the index and builds the rest.
     Another limit than a million is `config :samen_core, :schema_index_row_limit`.
   - A larger table with a column that becomes `BIGINT`: the migration refuses it too and prints an `ALTER TABLE`. Run it at a quiet hour with the app stopped, or with nobody at work: the table is
     closed until it is written anew, and that needs free disk space as large as the table with its indexes. Run it before the `CREATE INDEX CONCURRENTLY` of the same table.
   - A view of your own that reads such a column: Postgres does not change a column under a view, and the migration names the view. Drop it in a migration before this one and make it again after it.

   The release before runs with these indexes and columns too, so nothing has to stop but for a table over the limit. To go back, start the release before; `mix ecto.rollback` from the new one
   removes the indexes, and only them. The columns stay `BIGINT`.
   When it went out in one release with the migration of step D82, that step's way back takes out all migrations of that release from it on: `mix ecto.rollback --step 2`, or `step: 2`, when these two are all.
4. In your own code, change what the pages' readers give back now:

   | call | now |
   |---|---|
   | `Samen.Web.Operator.Reads.platform_billing/2` | the numbers of the whole book. The lists are `billing_subscriptions_page/3` and `billing_invoices_page/3` |
   | `Samen.Web.Operator.Reads.account_detail/4` | the newest 200 tickets, invoices and movements, and `more:` says which of them has older ones |
   | `Samen.Web.Billing.Reads.prices_by_plan` | takes the ids of the plans as its third argument |
   | `Samen.Web.Billing.Dunning.metrics_from_rows` | gone: `Samen.Web.Billing.Dunning.overview_result/3` has the numbers and the list |
   | `Samen.Web.Support.Reads.agents_by_id` | takes the ids of the agents as its third argument; the functions that read messages take no agents |
   | `Samen.Web.CRM.SequencesReads.step_sends_by_enrollment` | takes the ids of the enrollments as its third argument |
   | `Samen.Web.Tags.names_by_subject_key/4` | gone: read the tags of the records on your page |
   | the function you name as `org_directory:` on a mount | is called with one more argument, a list with `limit:` or `ids:`, when it takes one. Add `opts \\ []` and put `Samen.Identity.AccountRef.asked(query, opts)` before the read, or leave it as it is: then every page reads the whole directory, as before. If your module has a function of that name with one more argument that means something else, name another one |

5. Money in tables of your own. `mix samen.verify.catalog_parity`, a step of the app's gate, now names every column whose name ends in `_cents` and that is smaller than `BIGINT`, with the
   `ALTER TABLE` that widens it. That is so for your own resources, and for the tables of a scope you mount under your own names. Put the statements it prints into a migration with `execute/1`, and
   apply that one as in point 3: the tables are written anew. An app without any of the six suites whose gate names `mrr_revenue_rollup` puts that one in as well. SQL of your own that adds such a
   column up needs a cast, because `sum` of a `BIGINT` is a `NUMERIC`: `sum(amount_cents)::bigint`.

What each index is for, and what it costs. An index takes room and a little time at each write to its table. On a laptop a new row took between 2 and 5 millionths of a second longer with all the new indexes of its table:

| table | index on | read by | room for 100,000 rows |
|---|---|---|---|
| `person` | company, where there is one | the page of a company | 1 MB |
| `person` | organisation, name, id, for leads only | the leads | 1 MB for 10,000 leads |
| `opportunity` | company, where there is one | the page of a company | 2 MB |
| `opportunity` | stage, id | a stage of the pipeline | 5 MB |
| `opportunity` | organisation, closing date | the forecast and the calendar | 1 MB |
| `invoice` | organisation, status, due date | what is past due | 1 MB |
| `invoice` | customer | an account and Dunning | 2 MB |
| `subscription` | customer | an account and a customer | 3 MB |
| `conversation` | ticket | the page of a ticket | 3 MB |
| `message` | conversation, time, id | the newest messages of a conversation | 6 MB |
| `email_event` | send | the page of a campaign | 3 MB |
| `product_event` | organisation, time | when an account was last active | 1 MB |
| `run` | start, for running runs only | the scan for lost runs | next to nothing |

An index of your own on the same columns as one of these is not needed any more: drop it in a migration of your own. The step leaves it alone.

Find it: `rg -n 'platform_billing|account_detail|prices_by_plan|metrics_from_rows|agents_by_id|step_sends_by_enrollment|names_by_subject_key|org_directory' lib test`

**Check.** `mix samen.schema.status` prints `installed at version 10`.

Why: a page then reads the rows it shows and not the table. If skipped: the app does not start.
(CHANGELOG: "Added: indexes for an app with much data", "Changed: money in cents is stored as `BIGINT`", "Changed: the operator's pages read a page and count in the database")

## E. Test changes

### E1. Fixtures need active memberships

<!-- applies: every -->

Every signed-in test user needs a user row and an active `Identity.Membership` row in the org the test acts in, with the role the
test expects. A viewer fixture is a viewer. A test that drives a page without a signed-in person on an armed host now gets the
denied state: log in as a real person with the right role. The generated `api_case` of v0.1.0 already creates the user and an
active membership.

Find it: `rg -n 'Membership|role:|login|samen_session_token' test`

Why: roles come from memberships. If skipped: tests that wrote through a page get a refusal.
(CHANGELOG: "Fixed: authorization and honesty round 5 ...", upgrade note 1; "Fixed: the Support, Billing and Marketing pages acted as a fixed `:member` ...")

### E2. Keys need scopes, a minter role and an active membership

<!-- applies: `ApiKey|minter|scopes` in test -->

Test helpers that create an API key pass `scopes:` (for example `%{"all" => ["read", "write"]}`), `minter_role:` and a
`membership_id` that is an active membership of the actor.

Find it: `rg -n 'ApiKey|minter|scopes' test`

(CHANGELOG: "Changed: an API key's scopes are enforced, and a key with no scopes is refused"; "Upgrade notes (everything in this
security series, for a host or a generated app)")

### E3. Tests that used a tenant actor for system work

<!-- applies: `authorize\?: false|actor:` in test -->

Where a test enrolled contacts as a viewer, wrote mailbox rows, or ran a scan with a tenant actor, run it as a member or above, or
with `authorize?: false` for system actions. A test that changes a user's own `status` as that user must act as an admin over a
lower-ranked user instead.

Find it: `rg -n 'authorize\?: false|actor:' test`

(CHANGELOG: "Fixed: authorization and honesty round 5 ...", the entry on Outreach enrollments; "Security: authorization and erasure, round 4")

### E4. Shared sandbox and test database helpers (recommended)

<!-- applies: `Sandbox\.(mode|checkout)|storage_down` in test priv -->

Replace the raw `Sandbox.checkout` plus `Sandbox.mode(Repo, {:shared, self()})` pair in `DataCase` and `ApiCase` with
`Samen.TestSandbox.shared!(<App>.Repo)`. A test whose writes must commit calls `Samen.TestSandbox.auto!(<App>.Repo)`. Where
`test_helper.exs` and `priv/ci_bootstrap.exs` drop and create the database by hand, call `Samen.TestDb.reset!(Repo.config())`.

Find it: `rg -n 'Sandbox.mode|Sandbox.checkout|storage_down' test priv`

Why: the raw pair made the test process the owner (the `owner exited` flake). If skipped: nothing fails at once; tests can flake.
(CHANGELOG: "CI, tooling and the proof corpus"; observed in the upgrade test: the unchanged v0.1.0 test files still passed)

### E5. Vault-token assertions

<!-- applies: `vt_|VaultTokenAssert|OrgIdPinnedGuard|TenantActorGuard` in test -->

`Samen.VaultTokenAssert.refute_vault_token/3`, `assert_vault_token/2` and `leaks/2` take binary or iodata only (`nil` flunks). Replace
a bare `~r/\bvt_/` match in API tests with `Samen.VaultTokenAssert.refute_vault_token(body, "message", boundary: true)`. If you copied
the guard tests (the `org_id` pin walk, the tenant-actor ratchet), copy them again from the new tree.

Find it: `rg -n 'vt_|VaultTokenAssert|OrgIdPinnedGuard|TenantActorGuard' test`

(CHANGELOG: "Fixed: flakes and guards round 5 ...")

## F. Data checks on a production database

Run these read-only queries on a copy or a replica before you deploy. Replace the abbrevs (`uoo_`, `uou_`, `uom_`, `uok_`, `uon_`)
with the Identity map of your `lib/<app>/operator.ex` (org, user, membership, api_key, invitation).

### F1. Users with no active membership

**Operator step.** The person runs this read-only query on a copy or replica of the production database and decides what happens to each user it lists.

<!-- applies: every -->

    SELECT u.uou_id, u.uou_org_id FROM uou_user u
    WHERE NOT EXISTS (SELECT 1 FROM uom_membership m
                      WHERE m.uom_user_id = u.uou_id AND m.uom_org_id = u.uou_org_id AND m.uom_status = 'active');

These people get the denied state on tenant pages, and 403 on CSV export and file bytes. Create their membership rows (D13 shows what
each role may do), or decide they lose access. Ask before choosing a role for anyone.

(CHANGELOG: "Fixed: authorization and honesty round 5 ...", upgrade note 1; "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)")

### F2. More than one membership for one user in one org

**Operator step.** The person runs this read-only query on a copy or replica of the production database and keeps one membership row per user per organisation.

<!-- applies: every -->

    SELECT uom_org_id, uom_user_id, count(*) FROM uom_membership GROUP BY 1, 2 HAVING count(*) > 1;

The resolver takes the lowest-ranked active row, so a second, lower row demotes the person. Keep one row.

(CHANGELOG: "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)")

### F3. API keys

**Operator step.** The person runs these read-only queries on a copy or replica of the production database and re-mints the keys they list.

<!-- applies: every -->

    -- empty or null scopes (C7 backfills these; check what is left)
    SELECT uok_id FROM uok_api_key WHERE uok_scopes IS NULL OR uok_scopes = '{}'::jsonb;
    -- scopes with no write
    SELECT uok_id, uok_scopes FROM uok_api_key WHERE uok_scopes <> '{}'::jsonb AND uok_scopes::text NOT LIKE '%write%';
    -- no minter role
    SELECT uok_id FROM uok_api_key WHERE uok_minter_role IS NULL;
    -- minting membership missing or not active
    SELECT k.uok_id FROM uok_api_key k LEFT JOIN uom_membership m ON m.uom_id = k.uok_membership_id
    WHERE m.uom_id IS NULL OR m.uom_status <> 'active';
    -- keys with no expiry
    SELECT count(*) FROM uok_api_key WHERE uok_expires_at IS NULL;

- Empty scopes: a key with no role stays empty after C7 and is refused; re-mint it.
- No write in scopes: keys minted on the API-keys page with its old default of `read` only no longer write until re-minted.
- No minter role: refused at every key-check site; re-mint.
- Minter not active: the key stops authenticating.
- No expiry: stays non-expiring (there is no backfill); an update may give it a clamped expiry.

(CHANGELOG: "Changed: an API key's scopes are enforced, and a key with no scopes is refused"; "Upgrade notes (everything in this
security series, for a host or a generated app)")

### F4. Duplicate token digests

**Operator step.** The person runs this read-only query on a copy or replica of the production database and resolves any duplicate digest before C6 runs there.

<!-- applies: every -->

    SELECT uok_token_digest, count(*) FROM uok_api_key GROUP BY 1 HAVING count(*) > 1;

Run the same query for each `*_csat_survey_token` table and its digest column. Resolve duplicates before C6; the migration deletes
nothing.

(CHANGELOG: "Fixed: hardening batch 3 (database TLS, API-key digest uniqueness, expired API keys)")

### F5. Workflow and agent owners

**Operator step.** The person lists these workflows and agent runs on a copy or replica of the production database and reassigns their owners.

<!-- applies: `Samen\.(Scopes\.)?Automation\b|Samen\.AI\.Agent` in lib config -->

If you mount Automation or run agents: list workflows, and agent runs in progress, whose owner has no active membership in the
workflow's or run's org. After the upgrade those stop with `owner_unavailable`. Reassign the owner, or accept that they stop. Ask
before reassigning.

(CHANGELOG: "Fixed: the Automation engine's guards, owner role, schedule scan, escalation advance and webhook delivery ids")

### F6. Organisation slugs

**Operator step.** The person runs these read-only queries on a copy or replica of the production database, reviews the colliding slugs and the accounts that name a tenant, and rewrites text references to ids.

<!-- applies: every -->

    SELECT a.uoo_id, b.uoo_id FROM uoo_org a JOIN uoo_org b ON a.uoo_id < b.uoo_id
    AND (lower(btrim(a.uoo_slug)) = lower(btrim(b.uoo_slug))
      OR lower(btrim(a.uoo_slug)) = b.uoo_id::text OR lower(btrim(b.uoo_slug)) = a.uoo_id::text);

New writes are refused; rows that already collide are not changed.

The operator console names the tenant of an account by id (`Samen.Identity.AccountRef`): the organisation's own id, or the UUID in the
slug of an account filed under the operator's organisation. The person also reviews the filed accounts whose slug is a UUID, and
confirms that each names the tenant it was opened for:

    SELECT uoo_id, uoo_name, uoo_slug FROM uoo_org WHERE uoo_org_id IS NOT NULL AND uoo_org_id <> uoo_id
    AND btrim(uoo_slug) ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$';

`Org :update` does not change the slug of a filed account, so a wrong one is corrected in the database by the person. If your operator
book names a tenant by a text slug (`tenant_org_id` in a customer's `custom`, `requester_org_id` in a ticket's `custom`, a user handle
`acct:<slug>`), the person rewrites the text to the organisation's id: until then that account shows no billing, tickets or contacts.

(CHANGELOG: "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)")

### F7. Invitations, calendar events, legacy vault cells and tickets

**Operator step.** The person runs these read-only checks on a copy or replica of the production database and reviews what they list.

<!-- applies: every -->

- `SELECT uon_id, uon_status FROM uon_invitation WHERE uon_status NOT IN ('pending','accepted','revoked','expired');`
- Calendar events whose `ends_at` is before `starts_at`: they can be edited, but an edit that touches either instant must leave
  them ordered.
- `mix samen.verify.vault_token_binding` against the database lists cells that do not belong to their record
  (`foreign_subject`, `field_mismatch`, `dangling_token`, `non_token_value`, `shared_token`). A legacy cell holding plaintext that
  starts with `vt_` blocks updates of a versioned record with an explicit error; the remedy is in `docs/guides/gate-failures.md`.
- Tickets with tags, before you drop or move the column (C2).

(CHANGELOG: "Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)";
"Fixed: authorization and honesty round 5 ..."; "Security: vault tokens are bound to the record that holds them (High)")

### F8. After the migrations

**Operator step.** The person runs these checks on the production database after the migrations have run there and reads the backfill output.

<!-- applies: every -->

- `mix samen.verify.indexes` against production: it counts only a valid, ready index. A `CREATE INDEX CONCURRENTLY` that failed
  leaves an invalid index; the migration drops it and builds it again on the next run.
- Check the `aud_event` DEFAULT partition holds no rows you did not expect.
- Read the output of the reveal-request backfill: it counts requests whose state could not be derived and left `pending`.

(CHANGELOG: "Tenant indexes (ARCH-4)"; "Audit partition hardening (ARCH-9)"; "Fixed: kernel phase D, honest reads ...")

## G. Verify

### G1. Compile and test

<!-- applies: every -->

    mix compile --force --warnings-as-errors
    MIX_ENV=test mix test

The number of tests passed must be at least the number you wrote down in A1.

### G2. The gate

<!-- applies: every -->

    MIX_ENV=test bash ci.sh

It must end with `<app> CI gate: ALL PASSED`. For a generated app it now has 19 steps; the added ones are `catalog_meaning`,
`oban_queues`, `read_scope`, `indexes`, `erasure_completeness`, `no_pan_columns`, `ai_prompt_masking`, `replay_schema` and
`signals_no_pii`. Copy the new `ci.sh` from the reference app if yours lacks them. What it then asks of an app of before is in
steps C9 (descriptions), D28 (the reason above the write in `lib/<app>/seeds.ex`) and D70 (`openapi.v1.json`).

### G3. Run it

<!-- applies: every -->

Start the app and request `/readyz`: it answers 200. A browser page carries a `content-security-policy` header with
`frame-ancestors 'self'`. `/api/v1/...` without a key answers 403. Seed with `mix <app>.seed` while the dev server runs: no
`:eaddrinuse`.

### G4. Sign in as each role

<!-- applies: every -->

Sign in as an owner, an admin, a member and a viewer and try one write in each area your app uses. A viewer must see no write
control. Compare with the table in D13.

## How this guide was tested

This is what was run, stated as fact.

**The rehearsal.** `scripts/upgrade_rehearsal.sh` follows this guide on two apps, every night (docs/ci.md section 5f; `upgrade_rehearsal_first` and
`upgrade_rehearsal_second`). Both run as packaged production releases against a Postgres with TLS.

- *An app of v0.1.0*, generated at the tag with `--web --api --deploy`, with rows in every table. Done in it: A2 to A9, B1 to B4, B7 to B9, B12, B13, B16,
  B18 to B25, B27, C1, C2, C4 to C9, C11, C12, D1, D3, D5, D7, D8, D12, D18, D22 to D26, D28, D30, D33, D34, D36, D40, D42, D43, D70, and in a release of its own D80 to D83. Then: the gate of the upgraded app (G2), the old API key, the owner of
  before signs in, reveal, export and erase through the pages, the audit chain, the release before on the migrated database, the way back from the backup
  with the current keys, forward again, and the managed key store in both directions.
- *An app of 2026-12-23*, with passwords, sessions, API keys and stored workflows. Done in it: D28, D30, D33, D34, D40, D45, D50 to D55 and D70, while a visitor asked for a page all
  the time and always got it. Then the workflows of before ran on both releases, before and after they were converted, and through a way back and forward. After that D80 to D83, with
  the site down.

On that second day both apps have rows of billing and of the desk for the operator organisation, and one subscription an organisation pays for that stands in both books. The dry run refuses that subscription, a row of
an organisation in the operator's set, and a row of the operator in the organisations' set; each passes once it is settled. The operator's accounts, revenue, billing and desk read the same before the merge, after it,
on the release before after the way back, and after going forward again. An organisation's billing page shows its own customer only. A customer that moved is revealed with a grant, exported and
erased, and stays erased on the way back. The key whose scope names the operator's domain is listed and not changed.

The rehearsal names each step of groups A to D that it leaves out, with the reason (`NOT_HERE` in `scripts/upgrade_rehearsal/first.py`). What it does not
show: a hosting platform, a mounted volume, a real mail provider, an identity provider, a database with much data, and an app with pages, sidebars or modules of
its own. The paragraphs below say what else each step rests on, and describe the first test of this guide, by hand.

**The first test. Setup.** A detached worktree at tag `v0.1.0` generated an app with its own generator:
`mix samen.gen.app --module Upg014 --prefix ug --abbrev ugr --web --api`. Its gate (`MIX_ENV=test bash ci.sh`, 18 steps) and its 7 tests
passed on v0.1.0. A development database was created, migrated and seeded with `mix upg014.seed`. The app's `mix.exs` was then pointed at a
second detached worktree of the commit this guide was written on, so the real checkout's abbrev registry was not written, and the guide was
followed step by step. The app mounts Billing, Primitives, and the operator Identity, Billing and Support scopes, and has the API surface. It
has no CRM, Work, Chat, Marketing, Automation or agent scope, no `--deploy` layer and no user code beyond the generated files.

**Result.** After the steps below the app compiled with `--warnings-as-errors`, `mix ecto.migrate` ran clean on the development database and
from nothing on the test database, the comparison in C1 was empty in both directions, and `MIX_ENV=test bash ci.sh` ended
`CI gate: ALL PASSED` with 19 steps and 7 tests passed. The unchanged v0.1.0 test files also passed (7 tests) against the upgraded code.

**What the first draft of this guide got wrong or lacked, found by following it.** The abbrev registry step (A4) was missing: the compile
failed on the app's abbrevs. The reference-app command (A5) failed without `--no-compile`. The Ash string-length setting (B2), the new mount
abbrevs (B3) and `config/prod.exs` with the logger keep-list (B9) were missing; each stopped the compile or the gate. The reveal action (B4)
stops compilation, so it moved ahead of the generators. `samen.gen.reveal_requests` needs `--no-approvals` on an app with no approvals engine
(C4). Running the generators back to back wrote two migrations with one version and `mix ecto.migrate` refused (the `--timestamp` note). The
CSAT digest migration failed because its table did not exist yet. The migrations the CHANGELOG names were not the whole schema gap: the app
was missing 8 tables and 56 columns, none of them named as host actions, which is why C1 and C2 exist. Two gaps had no migration to copy: the
Billing provider column renames and the ticket `tags` column (C2). The draft said `/readyz` always carries `partitions:` and `single_node:`
lines; it answers a plain `ready` when there is nothing to advise.

**Exercised by this test:** A1 to A5, B1 to B4, B7, B9, C1 to C9 (C3 only through the money migration on an empty Price table), D1, D3, D5,
D7, D8, E4, F1 to F4 and F6 to F8 (F1, F2, F3 and F6 against rows planted for them; F4 and the invitation query returned no rows), G1 to G3.
The key-scopes backfill (C7) was run on planted keys: empty scopes became read and write for an admin key and read for a viewer key, a key that
already had scopes was left alone, and a key with no minter role stayed empty.

**Not run by the upgrade test:** B16 (real mail in production) comes from the build, not from the upgrade test: the recipient and adapter tests in `samen_core`, `samen_web` and `samen_postmark`, the runtime-config tests of every generated web shape, the flagship probe (the seven refused mail settings and the two accepted ones on a generated app in production; a production sign-up reaching the adapter's transport with the registered address, subject, code and link), and one request to Postmark under its test token. The `Find it:` command of B16 was not run against an upgraded app, and delivery to a real inbox was not tested. B15 (an identity provider's unverified email) comes from the build, not from the upgrade test: the kernel and controller tests in `samen_web` (a claim without a verified email writes no row, the `trust_email` option, the removal of identities and revocation of sessions on the link, the code and a reset, and the confirm page sentence). The `Find it:` command of B15 was not run against an upgraded app. B14 (the six-digit code before the first sign-in) comes from the build, not from the upgrade test: the kernel, controller and router tests in `samen_web`, and the flagship probe's signed-in journey on a freshly generated app (sign-up goes to the code page, a wrong code is refused, the right code signs in on `/home`, the link of the same mail is then refused). The `Find it:` command of B14 was not run against an upgraded app. A10 comes from the generator's golden files and a test of the templates and the demo config, not from the upgrade test. A9 comes from the build, not from the upgrade test: a generated app was compiled and started in production with `MIX_ENV=prod` and refused to start with no key directory, with a temporary one and with `master.key` deleted, and started on a prepared directory (the flagship probe, section 2b); the copy-and-compare steps against a running release, the systemd private-temp case and the container operations were not run. C11 (the kernel schema delegate), D18 and D19. C11 comes from the build, not from following this guide against a v0.1.0 app: what ran is the delegate against databases built by the migrations of demo, driftwood, pawchart, the samen_web test host and the samen_core test host (it stamped version 1 and changed nothing where the tables matched, converged the samen_core test host's ledger, created the missing ones, and raised naming the difference for an altered table), and the generated-app flagship probe on a freshly generated app. D18 (mount `/api/help`) comes from the CHANGELOG and the build, not from the upgrade test, which was run before `/api/help` existed. D19 (sort and filter keys) comes from the CHANGELOG and the build in the same way. D20 (a missing subject key or blind-index key is refused) comes from the build and its tests; the A10 paragraph was checked in a throwaway database (created and dropped for the run) by registering an account under one development key directory, pointing the app at a directory that did not exist, and running the seven steps listed there in that order.

D25 (the members page, the change-password page and the confirmation for two-factor) comes from the build, not from the upgrade test: the `samen_web` tests (`members_core_test.exs`, `members_page_test.exs`, `password_change_test.exs`, `two_factor_confirmation_test.exs`) over a real router with the CSRF pipeline, and the `people` steps of the flagship probe's signed-in journey on a freshly generated app. The `Find it:` commands of D25 were not run against an upgraded app.
B17 (the account footer, Sign out and router-derived navigation) comes from the build, not from the upgrade test: the `samen_web` tests (`account_footer_test.exs`, `no_dead_links_test.exs`) over a real router with the CSRF pipeline, the generator's golden files, and the flagship probe's signed-in journey on a freshly generated app (the Sign out form on the landing and the wizard, a `POST` without the token refused with 403, the old cookie refused afterwards, the crawl of the owner and the teammate from `/home`). The `Find it:` command of B17 was run on the rendered files of a generated web and API app with `--modules` (the generator's golden files). An app with its own sidebars was not run.
B18 (the key directory's backup retention) comes from the build, not from the upgrade test: the `samen_core` tests of the store's health, of the retention verdict across its date and of both oracle checks, and the readiness test in `samen_web`. The `Find it:` command of B18 was run in the golden fixture of the generated deploy app (`samen_core/test/fixtures/templates_golden/web_api_deploy`) and printed nothing, as it does for an app that has not declared a retention; it was not run against an upgraded app.

B19 (an account without a mail service, and a demo account) comes from the build, not from the upgrade test: the kernel, command, controller and page tests in `samen_web`, the source-scan and boot tests in `samen_core`, the generator's golden files, and the flagship probe on a freshly generated app. The probe runs the literal `mix setup` in development against its own scratch database (the printed email and password sign in over HTTP with no code step; a second `mix setup` prints no password), the generated tasks `account.create` and `account.password` (generated password, standard input, refusals with exit code 1), and the same tasks under `MIX_ENV=prod` on the generated non-deploy app against the probe's production database and its file-backed key directory. What did not run: the tasks on a `--deploy` app (whose key store of Operator TODO 1 is not in place in the probe), and any release. The `Find it:` command of B19 was run on a rendered `mix.exs` of the generated web and API app (the generator's golden file).

B20 (the operator sign-in) comes from the build, not from the upgrade test: the `samen_web` tests (`operator_sign_in_test.exs` over a real router with the generated app's operator wiring, including open console pages whose membership is removed or demoted (events, patches and messages), and `auth/operator_create_test.exs` for the command), the generator's golden files, and the flagship probe on a freshly generated app. The probe's journey steps O0 and O1 run the literal command, sign in over HTTP with the printed password, land on `/operator/accounts` and refuse an owner of an organisation; it runs `mix <app>.operator.create` in development and with `MIX_ENV=prod` (a new address, the same address again, an address that already has an account) and signs the printed password in. The `Find it:` command of B20 was run on the rendered golden files of a generated web app (`config/config.exs`, `lib/<app>_web/router.ex`, `lib/<app>/operator.ex` and the task file all match). What did not run: the command on a `--deploy` app or from a release, and an app that mounts its own operator sidebar.

B21 (record a lost key, finish the erasure) comes from the build, not from the upgrade test: the `samen_core` tests of the report, both consent rules (count and set), the lock, the audit events, the `key_lost` erasure (with and without newer data under a new key) and its oracle answer, a key file that comes back, the reach scan and the boot test, the generator's golden files, the `samen_web` readiness test, and the flagship probe, which runs `mix <app>.kms.report`, `kms.accept_lost_keys` (no arguments, another set, `--count 0 --set <digest>`) and `kms.reshred` (wrong count) in development, and in a production build records a subject whose key file it deleted with the line the report printed, with a wrong count, another set and a missing argument refused. What did not run: `kms.reshred` with a restored key against a generated app (the `samen_core` tests run it), and the mix tasks on a `--deploy` app. The release form ran from a built release of a `--deploy` app: `kms_report` on the healthy store (nothing lost), then, after one subject's key file was removed from the probe's key directory, `kms_report` listing it with the release-form line, a wrong count, another set, a missing argument and a `kms_reshred` with nothing to shred each exiting 1 with nothing written, the exact `kms_accept_lost_keys` line recording it, and the same line refused afterwards. The `Find it:` command of B21 was run in the golden directory of the generated web app.

B22 (invitations) comes from the build, not from the upgrade test: `samen_web/test/samen/web/auth/invitation_proof_test.exs` (the three cases of an accept, the profile through `MailRecipient`, the order of the send, resend and revoke, the suspended member, the claim lock held by an accept and by a server command), `invitation_accept_page_test.exs` (the Join button and its POST, the sockets of a revoked session, the log of a raising adapter), `invitation_pages_test.exs` (the inviter's page, the causes, the no-mail state, the rate limit, the accept page) and `member_add_test.exs` (the command) in `samen_web`, the source-scan test in `samen_core` (`account_create_reach_test.exs`), the generator's golden files, and the flagship probe on a freshly generated app. The probe's tenant strand invites the teammate through the real form, reads the mail from the development mailbox, accepts on the real page and signs in; its account-command section runs the literal `mix <app>.member.add` in development and with `MIX_ENV=prod` (a new address, an address that already has an account, an active member, a missing role). What did not run: the command on a `--deploy` app or from a release, a real mail provider, and an upgrade of an existing app by following step B22.

B23 (the first operator and the first account on a packaged release) comes from the build, not from the upgrade test: the generator's golden files and tests of the release module and `config/runtime.exs`, the `samen_web` tests of the command messages (the mix form and the release form), and the flagship probe, which generates a `--deploy` app, builds a real `MIX_ENV=prod mix release` of it and runs the commands above from its binary against a throwaway Postgres cluster with TLS: the key create, `Release.migrate`, `operator_create` refused while `SAMEN_KMS_KEY_DIR` is unset (non-zero exit, the variable named, no row written), `operator_create` and `account_create` (one generated password each), a second run of each (the address exists, no password), `account_create --password-stdin`, `account_password` (generated and `--password-stdin`; an unknown address exits 1), `operator_create --password-stdin` and `demo_account` (twice), a key directory that is set and unusable (a temporary path, mode 0755, no `master.key`, inside the release: each exits non-zero naming the cause with no row written in any schema), `eval 'Samen.Kms.assert_prod_adapter_ready!()'` with and without a usable directory, and the sign-in of every printed password (a replaced one is refused). What did not run: a container image build, a hosting platform, a mounted volume, and the sign-in over HTTP on the packaged release.

B24 (the database and its key store belong together) comes from the build, not from the upgrade test: the `samen_core` tests of the store identity, every state (bound, mismatch, unbound with no row, unbound with rows, not supported, table missing, database unreadable), every refusal point (the vault's key creation and its write under a present key, the blind-index and fleet keys, the production start, the server commands, the Reconcile report and writers), the automatic bind and its condition, the race of two first writes, the writers on a database that is not bound (one lost key recorded, the erasure finished as `key_lost`, then the bind; a foreign store refused without `--store-holds-no-key`; the table missing), `kms.bind` (the count, every live subject checked, the keys attested outside the lock, a changed live set including an equal-count swap, a foreign store with colliding subject ids, no live subject and `sys:bidx`, an unhealthy store, an adapter without identity, already bound), the refresh timer and the writes that consult the cached mismatch (audit chain, erasure, fleet handles) and the cached state, the generator's golden files, the `samen_web` readiness test, and the flagship probe, which on a generated app checks that the first account binds, that another valid key directory made by `mix samen.kms.create_master_key` is refused by `account.create`, by the production start, by `kms.report` (NOT USABLE), by `kms.accept_lost_keys` and by `kms.bind`, that on a prepared database with no row and one removed key file the report says `key store not bound` and lists the lost subject, `kms.bind` refuses and names the order, `kms.accept_lost_keys` records the loss, `kms.bind` prints the exact line and binds on it, and, from the release binary of a `--deploy` app, `account_create` and `kms_bind` against another key directory and `Release.kms_bind` on a database with no row. What did not run: a hosting platform or a mounted volume, and two nodes writing a first key at the same moment against a real second node (the race is proven with a seam, and the unique row is what serializes real nodes).

The Docker commands of A9, and the release commands of B23 and B24, are run as they are written by the CI step
`kms_container_drill`, on Linux, against the image of a freshly generated `--deploy` app and a throwaway Postgres: a new volume,
a copy of existing keys, the running release, the bind, and the refusals the text names. They were not run against an upgraded app.
B12 (sign-up mail, the local sink, the mailbox pages and the production check) comes from the build, not from the upgrade test: the generator's golden files, the flagship probe's signed-in journey on a freshly generated app (sign-up, the mailbox page, resend, the verify link, a second use of the same link, sign-in), and the probe's production starts, which were refused with the local sink as the delivery adapter and with the mailbox flag set (both set at run time), started with neither, and answered a send reached through the `:test` delivery env fallback with `{:error, :sink_in_production}` (section 2b). The `Find it:` command of B12 was run on the rendered files of a generated web and API app (the generator's golden files). The hand-mounted resend route and an app's own sign-up controller were not run.

B25 (the record screen) comes from the build, not from the upgrade test: `samen_web/test/samen/web/records_surface_test.exs` (a real router, a real sign-in: the mount's resource rules, the screen's own organisation filter, tenant isolation on read and write, the vault write, CSRF, the roles and the viewer's events, archive and restore, the operator-plane masked read, the masking proofs), the generator's golden router and resource files, and the flagship probe's signed-in journey on a freshly generated app (steps r1 and r2: the form creates a record whose secret is a vault token at rest, and the owner reads it in clear). What did not run: the screen rendered on the operator plane.

B13 (the landing page, the onboarding labels and the signed-out `/`) comes from the build, not from the upgrade test: the generator's golden files, the controller and router tests in `samen_web`, and the flagship probe's signed-in journey on a freshly generated app (sign-in lands on `/home`, a new owner is sent to the wizard, a person whose setup is done sees the organisation, name and role, `/` redirects a signed-in person). The `Find it:` command of B13 was run on the rendered files of the generated web and API app (the generator's golden files). A host that sets `tenant_landing` itself, and an app with its own root controller, were not run.
D24 (the generated MCP tools) comes from the build, not from the upgrade test: `pawchart/test/mcp_upgrade_test.exs` moves the pawchart reference app from the earlier mount to this one and compares the rows and fields, `samen_web/test/samen/web/router_test.exs` checks that the earlier options stop the compile, and the demo and driftwood tests cover keys, scopes, limits and masking. The rehearsal changes the mount of an app of v0.1.0; the flagship probe checks `/mcp` over HTTP on a freshly generated app.

D27 (what an agent runs on) comes from the build, not from the upgrade test: the `samen_core` tests of the verifier and the generator, the `driftwood` test that compares `Samen.AI.Migration` with a host's separate migrations, and the post-app generator probe, which adds an agent to a freshly generated app and runs it. The step was not run against an upgraded app.

C10 (model-call traces, for a host that mounts `Samen.AI.Domain`) also comes from the build, not from the upgrade test: the test app mounts neither the AI plane nor `Samen.AI.Domain`, and the step was not run against an upgraded app.

D30 (one repo key) comes from the build, not from the upgrade test: the `samen_core` test of the order and of the refused build, the pawchart reference app, which sets only the one key, and the demo reference app, which sets only the keys of the parts.

D31 (the names of the framework's suites) comes from the build, not from the upgrade test: the `samen_core` tests under `test/suite/`, which move a fixture suite onto the tables of another module, record its names in a scratch database, take them back, and read rows and replay a migration that name the former module. The `Find it:` command was not run against an upgraded app.

D32 (fields of your own) comes from the build, not from the upgrade test: the `samen_core` tests under `test/operator_fields/`, which add five fields to the company of the CRM scope, run the generated migration both ways, start an app without one of the columns, and write each field as the operator, as the tenant and with an API key; the `operator_fields_*` tests of `samen_web` for the pages, CSV and search; and the demo's test of the API, its help, MCP and a webhook. The step was not run against an upgraded app.

D33 (Approvals and Primitives) comes from the build, not from the upgrade test: the `samen_core` tests `test/schema/suite_move_test.exs` and `test/schema/suites_v02_test.exs`, which run the step on a database built from the migrations of an app of that time, and the three reference apps, which moved. The rehearsal runs it on both apps.

D34 (Identity) comes from the build, not from the upgrade test: the `samen_core` tests `test/schema/identity_move_test.exs` and `test/schema/suites_v03_test.exs`, which run the step on a database built from the migrations of an app of that time, with sessions, API keys, invitations and memberships made before it, and the three reference apps, which moved: the demo publishes its Identity over JSON:API, driftwood and pawchart keep Billing and Support in the domain that had it, and both had run version 3 before they listed Identity. The rehearsal runs it on both apps.

D26 (what a subject export names, and moving a sensitive field) comes from the build, not from the upgrade test: the `samen_core` tests of the export, the test that runs the step's own `UPDATE` on a real database, and the flagship probe's export of a record in a freshly generated app.

D28 (the checks of eight more wrong moves) comes from the build, not from the upgrade test: `samen_core/test/wrong_moves_test.exs` makes each move and its correction, demo, driftwood and pawchart run the new steps with their own exceptions, and the post-generation probe makes the moves in a freshly generated app. The rehearsal runs it on both apps.

D35 (new apps) comes from the build, not from the upgrade test: `samen_core/test/gen_app_test.exs`, `samen_core/test/gen_field_test.exs` and `samen_core/test/suite/names_test.exs`, and the generator probes, which generate apps, run their gates and sign in to them.

D40 (the erasures after a restore) comes from the build, not from the upgrade test: `samen_core/test/kms_after_restore_test.exs` restores real copies of a database made before the erasures, and the flagship probe runs both commands of a generated app and of its packaged release.

D41 (changing the master key) comes from the build: `samen_core/test/kms_rotation_test.exs` runs whole rotations against the store's tables. The drill of a generated app's packaged release (`docs/ci.md` §5e) runs `rotate`, `verify` and `confirm` beside the serving app; retiring a key was run in the tests only, because it waits for the backup retention. No app was on this store before.

D42 and D43 (the import and the way back) come from the build: `samen_core/test/kms_move_test.exs` moves keys between a real key directory and the store's tables, in both directions and in again, and the drill of a generated app's packaged release (`docs/ci.md` §5e) imports, starts and goes back. The rehearsal moves its app of v0.1.0 in and back. No platform's one-off command was tried with a volume and the database at once.

D44 (Amazon's key service) comes from the build: `samen_core/test/kms_rotation_test.exs` moves a store from keepers to a key service and back, and the tests of `samen_kms_aws` ask a stand-in of AWS KMS. It was not run against AWS, and no upgraded app was moved.

D45 (the pages to export and erase) comes from the build, not from the upgrade test: `samen_web/test/samen/web/privacy_page_test.exs`, `samen_core/test/erasure/requests_test.exs` and `samen_core/test/dsar_people_test.exs`, and the flagship probe, whose journey exports and erases a person of a freshly generated app through the pages (step p4; it runs the queue by hand, because the test environment does not). The rehearsal exports and erases through the pages of both apps.

D49 (the cost of AI calls) comes from the build, not from the upgrade test: `samen_core/test/ai/cost_test.exs` and `samen_web/test/samen/web/ai/agent_cost_test.exs`. It was not compared with a provider's bill.

D46 (a campaign is sent in the background) comes from the build, not from the upgrade test: `samen_core/test/marketing/`, `samen_web/test/samen/web/campaign_send_page_test.exs`, and the migration on the three reference apps, whose tables held no campaigns. The two SQL statements ran on test tables only, no upgraded app was run through it, and no email left through a real provider.

D47 (who writes the framework's records) comes from the build, not from the upgrade test: `samen_core/test/suite_write_rights_test.exs`, `samen_core/test/clear_names_test.exs` and the behaviour tests of demo. The command ran on test databases only, and no upgraded app was run through it.

D48 (what a record may name) comes from the build, not from the upgrade test: `samen_core/test/suite_value_checks_test.exs`, `samen_core/test/pii_text_shape_test.exs`, `samen_web/test/samen/web/billing_manual_entry_test.exs` and the behaviour tests of demo. The rehearsal exports and erases through the pages of both apps.

D50 (who writes a workflow, and what a save checks) comes from the build, not from the upgrade test: `samen_core/test/automation/run_guarantees_test.exs`, the builder tests in `samen_web`, and `mix samen.automation.check` on the driftwood reference app's empty test database. The rehearsal runs the list on stored workflows.

D51 (timers and overdue work) comes from the build, not from the upgrade test: `samen_core/test/jobs_triggers_test.exs`, `samen_core/test/jobs_overdue_test.exs` and `samen_core/test/automation/timers_test.exs`, the builder tests in `samen_web`, and `driftwood/test/automation_wiring_test.exs`. The rehearsal runs the `eval` line on a packaged release and starts it with overdue rows.

D52 (columns for steps) comes from the build, not from the upgrade test: the migration ran up and down on the driftwood reference app, the dry run on its empty test database, and `samen_core/test/automation/steps_test.exs` runs it over stored workflows.

D53 (the history of the runs) comes from the build, not from the upgrade test: the migration ran up and down on the samen_core test database and up on driftwood and the samen_web test host, `samen_core/test/automation/advance_test.exs` writes runs with the columns the release before knows, `samen_core/test/automation/decide_test.exs` reads and masks the note, and the abbrev was reserved with the command of step 1 and an explicit `--abbrev`. The rehearsal runs the two migrations beside the release before.

D54 (workflows run as steps) comes from the build, not from the upgrade test: `samen_core/test/automation/engine_corpus_test.exs` runs 36 recorded workflows on the new engine and again from jobs in the form of the release before, and `samen_core/test/automation/engine_steps_test.exs` reads the rows of this release with a frozen copy of that release's reader. The rehearsal runs both releases of an app on one database.

D55 (events) comes from the build, not from the upgrade test: `samen_core/test/automation/event_waits_test.exs`, `samen_core/test/suite/former_names_test.exs` for a wait stored under a former name, and the builder tests in `samen_web`. The cost in step 1 was measured once, on a development machine, with 10,000 waiting runs and 100 workflows in one organisation.

D56 (who reads, and who sends) comes from the build, not from the upgrade test: `samen_core/test/suite_read_rights_test.exs`, `samen_web/test/samen/web/suite_read_rights_pages_test.exs` and the behaviour tests of demo. No upgraded app was run through it.

D58 (escalations) comes from the build, not from the upgrade test: `samen_core/test/automation/escalation_steps_test.exs` stores a workflow as the release before did, converts it, runs it and reads it with that release's own reader.

D60 (unsubscribing, senders, one way to send) comes from the build, not from the upgrade test: `samen_core/test/marketing/`, `samen_core/test/delivery/senders_test.exs`, `samen_web/test/samen/web/unsubscribe_page_test.exs`, and the route test of driftwood and pawchart. The requests to Postmark, Resend and SES are checked up to the transport; no email left through a real provider, and no upgraded app was run through it.

D61 (the emails of a sequence) comes from the build, not from the upgrade test: `samen_core/test/crm/sequence_send_test.exs`, `samen_core/test/crm/sequence_migration_test.exs` and `samen_web/test/samen/web/crm_sequences_test.exs`. The way back was tried with the code of the release before the claim: it sends nothing for an email in the state `:handed_to_provider`. No email left through a real provider, and no upgraded app was run through it.

D62 (sequences become workflows) comes from the build as well: `samen_core/test/automation/emails_test.exs`, `samen_core/test/crm/sequence_migration_test.exs` and `samen_web/test/samen/web/sequence_workflow_test.exs`. The way back was tried with the code of the release before, on one database: it sent nothing and moved no run, and after a pause and a new start every run finished with each email once. Two releases on one database were tried by killing their processes at random while enrollments and runs were sending; after more than 50 kills in 150 seconds no contact had got an email twice, every enrollment had ended or was paused for a person, and every run had ended or was asking a person about an email whose fate nobody knows. The older of the two was a build with the claim of D61; the worker of the release before that claim can repeat an email by itself when it is killed.

D63 (datasets for evals) comes from the build: `samen_core/test/ai/eval_test.exs`, `samen_core/test/ai/eval_task_test.exs` and `samen_core/test/ai/eval_dataset_test.exs`, and its migration ran on driftwood. No live run through a real provider was made.

D57 (workflows in an app that has none) comes from the build: the post-generation probe adds them to a freshly generated app and runs the test that comes with them.

D64 (roles for your own records) comes from the build, not from the upgrade test: `samen_core/test/wrong_moves_test.exs`, `samen_core/test/suite_write_rights_test.exs`, and the suites of demo, driftwood and pawchart, whose own tables were changed as step 2 says. No upgraded app was run through it.

D65 (active sequences) comes from the build, not from the upgrade test: `samen_core/test/outreach_catalog_behaviour_test.exs`, `samen_web/test/samen/web/crm_sequences_test.exs` and `samen_web/test/samen/web/tenant_role_chat_test.exs`. No upgraded app was run through it.

D70 (more descriptions) comes from the build, not from the upgrade test: steps 1 to 3 ran on demo, driftwood and pawchart, whose lists of undescribed entries are empty now, so step 2 removed the three files. The rehearsal compiles both apps with it.

D80 (what an organisation pays you): the rehearsal moves a subscription that is in both books. The other cases come from the build: `samen_web/test/samen/billing/platform_rows_test.exs` stores
subscriptions the way `AshCheckoutMirror` does and moves them.

D81 to D83 (Billing and Support once): driftwood and pawchart did D81 and D82, and the rehearsal does D80 to D83 for both of its apps. A foreign key, a custom field and a column of an app's own on these tables come from the
build: `samen_core/test/schema/`.

D85 (the app's own registry) is what demo, driftwood and pawchart did, and the rehearsal does it for both of its apps.

A3 (an app that holds a changed copy of Samen): the merge was tried on two small repositories, one with the copy at its top and one with the copy in a directory, each taken on to a second release. A mount macro and its blueprint
were moved into a freshly generated app, whose gate passes with them, and a resource was given another module name there. No app with such a copy was upgraded from end to end.

D86 and D87 (Samen by its git tag, and the image) come from the build: `samen_core/priv/gen_app_tag_probe.exs` tags the packages in a repository of its own, generates an app on that tag
outside this tree, compiles it and builds a release from the lines of its `Dockerfile`. No container was built, and no app of before was moved from a path to a tag.

D90 to D93 (the other scopes in the framework): the rehearsal gives its first app labels, contacts, content and conversations of its own, on tables the
migrations of that time made, moves them (D90 to D92) and adds documents, which the app never had (D93). The release before keeps running on the moved
tables, each release reads what the other wrote, and the way back and forward again is walked. The other scopes of these steps come from the build: the
`samen_core` tests `test/schema/record_suites_move_test.exs`, `test/schema/sales_suites_move_test.exs` and
`test/schema/workflow_suites_move_test.exs` run the steps on the tables of an app of that time, and demo, driftwood and pawchart moved theirs. No
upgraded app was run through the move of its workflows.

D95 (the API and a suite that is off): demo, driftwood and pawchart have the plug, `demo/test/suites_off_test.exs` asks an API for a suite that is off, and the
rehearsal adds the plug to its first app and reads the plan for Billing.

D94 (fields that are no longer public) and D98 (stopped addresses, tokens written to the cache) come from the build, not from the upgrade test: `samen_core/test/delivery/stopped_address_test.exs` and `samen_core/test/schema/kernel_v09_test.exs`. The rehearsal takes the
version into the migration of step D99, on an app that writes to nobody.

D99 (much data): the rehearsal runs its migration on both apps. The tables over the limit, the views and the columns that become `BIGINT` come from the build: `samen_core/test/schema/suites_v10_test.exs`.
The times and sizes were measured on a laptop with a million rows, and no production database with that much data was upgraded.

D96 (a suite off and on) comes from the build, not from the upgrade test: the tests of each suite switch it off and on again, and no upgraded app was. D97 (your own pages, jobs and tools): the rehearsal runs the check of point 1 on its first app;
demo, driftwood and pawchart have it in their `ci.sh`.

**Not applicable to the test app, so not exercised:** B5, B6, B8, B10, B11, D2, D4, D6, D9 to D12, D14 to D17, E1 to E3, E5 (for E1 and E2 the
generated test helpers already create a user with an active membership and mint keys with scopes), F5.

**Could not be exercised in the first test:** Fly, the Oban `BootRun` path, replay, approvals, the AI agent loop, the CRM, Work, Chat, Marketing and tenant Support pages, signed-in role behaviour in a browser (G4), any data volume, the
`CONCURRENTLY` index builds and the reveal-request backfill on populated tables, and the money, Activity and CMS data conversions with rows.
The steps for those come from the CHANGELOG alone.

**Order.** The test applied the draft in order and fixed it where it failed. The final text has the order that worked; the rehearsal
runs it from the start.
