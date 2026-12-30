# Upgrading from 1.0.0

<!-- upgrade: 1.0.0 to 1.1.0 -->

This guide takes an app that runs on samen 1.0.0 to 1.1.0, which is not released yet: the guide grows with it. Within 1.x nothing your app uses goes away
([compatibility.md](../compatibility.md)), so the only step so far is one you may leave out. Read [README.md](README.md) first for how upgrading works. To hand the work to an AI coding agent, give it the prompt in
[prompts/from-v1.0.0.md](prompts/from-v1.0.0.md).

`<app>` is your OTP app name, `<App>` its module.

## Steps a person does on the running deployment

`**Operator step.**` under a heading says that a person does all of it on the deployment, `**Operator part.**` that the source or config part is for
whoever edits the app and the rest is for a person. The marked steps, in order:

- **D106** Optional: the second lock in the database — The agent changes the code, writes the migration and runs the tests with the lock on; the person decides whether the app gets it, makes the second database user and sets two addresses before the deploy.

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

## G. Verify

### G1. The app's gate

<!-- applies: every -->

`mix compile --warnings-as-errors`, the app's tests, and its gate (`ci.sh` in a generated app). The count of tests must not fall.

## What was run to test this guide

For step D106 the suites of the three apps, of `samen_web` and of `samen_core` run with the lock on and with it off, and each app proves the policy for every covered table (`test/row_security_test.exs`). A newly generated app with
`--row-security --deploy` was built as a release and run on a local Postgres with two users: its migrations ran as an owner that is no superuser, it refused to start as the owner and with one table left open, and it served its pages as the other user.
The steps were not done on an app that runs on 1.0.0 in production, nor at a database provider.
