# Upgrading from 1.0.0

<!-- upgrade: 1.0.0 to 1.1.0 -->

This guide takes an app that runs on samen 1.0.0 to 1.1.0, which is not released yet: the guide grows with it. Within 1.x nothing your app uses goes away
([compatibility.md](../compatibility.md)), so there are few steps, and most apps need only some of them. Read [README.md](README.md) first for how upgrading works. To hand the work to an AI coding agent, give it the prompt in
[prompts/from-v1.0.0.md](prompts/from-v1.0.0.md).

`<app>` is your OTP app name, `<App>` its module.

## Steps a person does on the running deployment

`**Operator step.**` under a heading says that a person does all of it on the deployment, `**Operator part.**` that the source or config part is for
whoever edits the app and the rest is for a person. The marked steps, in order:

- **D106** Optional: the second lock in the database — The agent changes the code, writes the migration and runs the tests with the lock on; the person decides whether the app gets it, makes the second database user and sets two addresses before the deploy.
- **D107** Uploaded files get a place of their own — The agent sets the directory in the config; the person makes it on the deployment and copies the files that are there before the deploy.
- **D108** Uploaded files are scanned by the scanner you choose — The agent adds the choice to the config; the person chooses a scanner, installs it if it is ClamAV, and asks the running app whether it works.
- **D110** The ticket list shows the newest ticket first — The agent writes the migration and adapts the tests; the person runs the migration with the deploy.

## D. What the app may take

### D106. Optional: the second lock in the database

**Operator part.** The agent changes the code, writes the migration and runs the tests with the lock on; the person decides whether the app gets it, makes the second database user and sets two addresses before the deploy.

<!-- applies: every -->

**When this applies.** Only if you want it. An app that skips this step runs as before, and nothing later depends on it.

Postgres can hold the line between organizations itself, behind the policies of your resources. [The guide](../guides/row-security.md) says what it protects against and what it costs. In the app:

1. `use Samen.RowSecurity.Repo` in `lib/<app>/repo.ex`, after `use AshPostgres.Repo, …`.
2. `config :samen_core, Samen.RowSecurity, enabled: true` in `config/config.exs`.
3. A migration with `def up, do: Samen.RowSecurity.Migration.up(repo())` and `def down, do: Samen.RowSecurity.Migration.down(repo())`.
4. In `lib/<app>_web/api/key_auth_plug.ex`, if the app has it: the search for the key in `Samen.RowSecurity.across("an API key is found by its digest", fn -> … end)`, building the actor in
   `Samen.RowSecurity.with_org(key_row.org_id, fn -> … end)`, and after it `Samen.RowSecurity.put_org(actor.org_id)`.
5. In `lib/<app>/release.ex`, if the app has it: `Samen.RowSecurity.Owner.run(<App>.Repo, fn -> … end)` around the migrations, after `load_app()`.
6. The proof as a test and the line in `test/test_helper.exs`, both in the guide, and `mix samen.verify.row_security` in `ci.sh`.
7. `SAMEN_ROW_SECURITY=1 mix test`. A page or job of your own that finds nothing has not said whose rows it works on; the log names the line. Find candidates: `rg -n 'authorize\?: false|Repo\.|SQL\.query' lib`

On the deployment, before the deploy:

1. As the user that owns the tables: `CREATE ROLE <app>_app LOGIN PASSWORD '…' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;`
2. `DATABASE_OWNER_URL` gets the address the app has today, and `DATABASE_URL` the same with the new user. If there is a `DATABASE_DIRECT_URL`, it gets the new user too.
3. Backups go on as the owner. The new user would make one without rows.

The release that runs today names no rows, so with the new user it would find none. Change the addresses together with the deploy, not before it (on Fly: `fly secrets set --stage`).

**Check.** The app starts, and `mix samen.doctor --db` with the address of the new user says `row_security … ready`. With the owner in `DATABASE_URL` it refuses to start and names the user.

**Back.** `enabled: false`, and the owner in `DATABASE_URL` again. The policies may stay: they do not bind the owner.

If skipped: nothing. (CHANGELOG: "A second lock in the database, off by default")

### D107. Uploaded files get a place of their own

**Operator part.** The agent sets the directory in the config; the person makes it on the deployment and copies the files that are there before the deploy.

<!-- applies: `Samen\.Files\b|samen_files_routes|Storage\.Local` in lib config -->

**When this applies.** The app stores files with `Samen.Files.Storage.Local`, which is also what it uses when no storage is named, and gives it no `root:` in production
(`rg -n 'storage_config|root:' config lib`). An app that names a `root:` on storage that outlives a deploy has nothing to do.

Without a `root:` the files were in `samen_core_files` under the temporary folder of the server. In production samen no longer uses that folder: until a `root:` is there, an upload is refused, and a file stored before cannot be opened or
erased. In `config/runtime.exs`, inside `if config_env() == :prod do`:

    files_dir = String.trim(System.get_env("SAMEN_FILES_DIR") || "")

    if files_dir != "" do
      if Path.type(files_dir) != :absolute, do: raise("SAMEN_FILES_DIR must be an absolute path, got #{inspect(files_dir)}.")
      config :samen_core, Samen.Files, storage_config: %{root: files_dir, root_must_exist: true}
    end

`root_must_exist: true` refuses an upload while the directory is not there, so a volume that is not mounted is noticed. An app that has the page `/files` and no
`config :samen_core, Samen.Files` could not take files until now: add it as in `driftwood/config/config.exs`.

On the deployment, before the deploy:

1. Make a directory on storage that outlives a deploy, owned by the user the app runs as, mode 0700, and set `SAMEN_FILES_DIR` to its path.
2. With the app stopped, copy what is in the old folder into it, with the folders inside. The old folder is the answer of
   `bin/<app> eval 'IO.puts(Path.join(System.tmp_dir!(), "samen_core_files"))'` on the machine that serves.
3. Back the directory up together with the database.

**Check.** Open a file from before the upgrade, and upload one.

**Back.** Unset `SAMEN_FILES_DIR` and run the release from before. Copy the files that came in since then back into the old folder.

If skipped: uploads are refused, and files from before cannot be opened. (CHANGELOG: "Uploaded files are not kept in a temporary folder in production")

### D108. Uploaded files are scanned by the scanner you choose

**Operator part.** The agent adds the choice to the config; the person chooses a scanner, installs it if it is ClamAV, and asks the running app whether it works.

<!-- applies: `Samen\.Files\b|samen_files_routes|Files\.Scanner` in lib config -->

**When this applies.** The app stores files. Without a scanner nothing changes: an uploaded file stays locked.

An app with a scanner (`scanner:` in `config :samen_core, Samen.Files`) no longer calls `Samen.Files.promote/3` itself: each upload is scanned by a job, and files that wait are scanned within a quarter of an hour, **old ones too**.
That holds for `Samen.Files.Scanner.Noop` as well, which opens every file unseen. In the code:

1. To let the person choose at the deployment, take the block "virus scanner" of `driftwood/config/runtime.exs` into `config/runtime.exs`.
2. Take out a call of `Samen.Files.promote/3` that follows an upload, or let it accept `{:error, :already_active}`. It can now also answer `{:ok, :infected, file}`.
3. An app with an `Oban.Plugins.Cron` of its own adds `{"*/15 * * * *", Samen.Files.ScanSweepWorker}`.
4. A file has a new status, `:infected`. Write the committed dictionary again: `mix samen.catalog.dump`. The database needs no migration.

On the deployment, one of three:

- None: do nothing.
- ClamAV, a program of its own under the GPL version 2, which samen neither contains nor installs: install it ([docs.clamav.net](https://docs.clamav.net)) where only the app reaches it, set `StreamMaxLength` above the largest file the app takes and
  `AlertExceedsMax yes` in its `clamd.conf`, and set `SAMEN_FILE_SCANNER=clamav` and `SAMEN_CLAMAV_ADDRESS`.
- A module of your own with `@behaviour Samen.Files.Scanner`.

**Check.** `bin/<app> rpc 'IO.inspect(Samen.Files.check_scanner())'` answers `:ok`.

**Back.** Unset `SAMEN_FILE_SCANNER`. Before the release from before runs again, no file may have the status it does not know: `UPDATE <table of the files> SET <prefix>_status = 'quarantined' WHERE <prefix>_status = 'infected'`.

If skipped: files stay locked, as before. (CHANGELOG: "A virus scanner of your choice")

### D109. The links of a mail stay out of the request log

<!-- applies: `Plug\.Telemetry` in lib -->

**When this applies.** The app's endpoint has `plug Plug.Telemetry` and the app mounts pages of samen that a mail links to (`samen_auth_routes`, a survey, the page to unsubscribe).

Phoenix logs the path of every request, and those links carry a secret in it. In `lib/<app>_web/endpoint.ex`:

    plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: {Samen.Web.RequestLog, :level, []}

A request with such a secret in its path then has no line in the log; every other request has. An app that gives `log:` a function of its own calls `Samen.Web.RequestLog.level/1` in it.

**Check.** Ask for a reset link in development and open it: the log shows no line `GET /reset/…`.

**Back.** Take `log:` out again.

If skipped: the log goes on showing those paths. (CHANGELOG: "The links of a mail stay out of the request log")

### D110. The ticket list shows the newest ticket first

**Operator part.** The agent writes the migration and adapts the tests; the person runs the migration with the deploy.

<!-- applies: `Scopes\.Support\b` in lib config -->

**When this applies.** The app has Support.

The list of tickets was in the order of the subjects, so a new ticket could stand anywhere in it. It now starts with the newest, and so does the operator's desk. That order has an index of its own, in version 16 of the framework's schema:

    defmodule <App>.Repo.Migrations.TicketsNewestFirst do
      use Ecto.Migration

      def up, do: Samen.Schema.up(__MODULE__, version: 16, otp_app: :<app>, repo: <App>.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: 15, otp_app: :<app>, repo: <App>.Repo)
    end

If the app made its ticket table itself and lists no suite, this builds nothing: run `mix samen.gen.indexes` on a migrated database, and it writes the migration. Either way `mix samen.verify.indexes` says whether an index is missing.

A test of your own that expects the tickets in the order of their subjects sorts by the subject first, or expects the newest. A list page of your own that is a `Samen.Web.ListLive` keeps what a person searches, sorts and
filters in its address from now on, without a change in your code.

**On the deployment, the person** applies the migration with the release: `bin/<app> eval '<App>.Release.migrate'`. Writes to the tickets wait while the index is built. With more than a million tickets the migration refuses, and
prints the statement to run first, which does not hold up writes; then migrate again. The release before runs with the new index too.

**Check.** `mix samen.schema.status` prints `installed at version 16`, and the page Tickets has the newest one on top.

**Back.** `mix ecto.rollback` removes the index. The index of the order by subject stays as it is, before and after.

If skipped: an app that lists Support in its `suites` does not start and names this step. In another the list works, but reads all tickets of the organization for one page. (CHANGELOG: "Tickets show the newest first")

## G. Verify

### G1. The app's gate

<!-- applies: every -->

`mix compile --warnings-as-errors`, the app's tests, and its gate (`ci.sh` in a generated app). The count of tests must not fall.

## What was run to test this guide

For step D106 the suites of the three apps, of `samen_web` and of `samen_core` run with the lock on and with it off, and each app proves the policy for every covered table (`test/row_security_test.exs`). A newly generated app with
`--row-security --deploy` was built as a release and run on a local Postgres with two users: its migrations ran as an owner that is no superuser, it refused to start as the owner and with one table left open, and it served its pages as the other user.
The steps were not done on an app that runs on 1.0.0 in production, nor at a database provider.

For step D107 the config was read as a build and a release read it, and tests ask with it, as production, whether a file is taken: not without the directory, not while it is missing, and yes once it is there. Copying the files of a
running app was not done.

For step D109 a test asks the rule about every address a mail links to, and the generated endpoint has the line. Step D109 was not done on a running app.

For step D110 the three apps of this repository ran the migration, and tests run it on a scratch database: forwards, back, with the index already there, with another index under its name, and over the limit of rows. It was not done on a
running app.

For step D108 the tests speak with a stand-in that follows the protocol of ClamAV's manual. No real ClamAV was used.
