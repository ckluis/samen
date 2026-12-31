# Row-level security: a second lock in the database

An organization sees its own rows because of the policies of your resources. That lock is in your app. With this switch Postgres holds the same line itself, so a query that forgets it (`authorize?: false`, Ecto, SQL) finds nothing of another
organization. The switch is off unless you turn it on. The decisions behind it are in [ADR-066](../adr/ADR-066-row-level-security.md).

It protects against a mistake in a query. It does not protect against somebody who can run code in your app.

## A new app

`mix samen.gen.app … --row-security` makes an app that has it: the switch, the migration, a test that proves it for each table, and a step in `ci.sh`. With `--deploy` the runbook says how to make the two database users.

## An app you have

1. The repo, after `use AshPostgres.Repo, …`. Without the switch it does nothing:

   ```elixir
   use Samen.RowSecurity.Repo
   ```

2. The switch, in `config/config.exs`:

   ```elixir
   config :samen_core, Samen.RowSecurity, enabled: true
   ```

3. One migration:

   ```elixir
   def up, do: Samen.RowSecurity.Migration.up(repo())
   def down, do: Samen.RowSecurity.Migration.down(repo())
   ```

4. The check of an API key, if your app has one (`lib/<app>_web/api/key_auth_plug.ex`), names the organization of the key. A newly generated app shows the four lines.
5. A test:

   ```elixir
   test "for each covered table the database gives an organization its own rows and none of another" do
     assert Samen.RowSecurity.Proof.failures(MyApp.Repo) == []
   end
   ```

`mix samen.verify.row_security` in your gate names a table that has an organization column and no policy.

## Two database users

A policy does not bind the owner of a table, a superuser or a role with `BYPASSRLS`. In production the app refuses to start with such a user. So the database has two:

- The **owner** migrates and makes backups. A release reads its address from `DATABASE_OWNER_URL`, in `Samen.RowSecurity.Owner.run/2` around the migrations.
- The **user of the app** serves (`DATABASE_URL`). Make it once, as the owner, with SQL:

  ```sql
  CREATE ROLE my_app_user LOGIN PASSWORD '…' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;
  ```

```elixir
def migrate do
  Application.load(:my_app)

  Samen.RowSecurity.Owner.run(MyApp.Repo, fn ->
    {:ok, _, _} = Ecto.Migrator.with_repo(MyApp.Repo, &Ecto.Migrator.run(&1, :up, all: true))
  end)
end
```

After the migrations it gives the user of the app its rights (`Samen.RowSecurity.Migration.grant/2`), on the new tables too. On your own machine you probably connect as a superuser. The app then starts, and says in the log that the lock does not hold there.

## Whose rows your code works on

The pages, the API, MCP and the jobs of the framework name the organization. So does your own page in a `live_session` of the framework, your Ash action with an actor, and your Oban job with `"org_id"` in its arguments. Other code says it:

```elixir
alias Samen.RowSecurity

# one organization, for this function
RowSecurity.with_org(org_id, fn -> MyApp.Repo.all(query) end)

# every organization, and why
RowSecurity.across("the nightly report counts all organizations", fn -> MyApp.Repo.aggregate(query, :count) end)

# one organization, for the rest of this process: a socket, a server process
RowSecurity.put_org(org_id)
```

Code that names nothing finds no row. While you build, let the log tell you where that is:

```elixir
config :samen_core, Samen.RowSecurity, enabled: true, report: true
```

Things to know:

- Call `MyApp.Repo.query/3`, not `Ecto.Adapters.SQL.query/4`, which goes round the repo.
- An operator who changes a row of an organization, and a check that a value is unique over all organizations, need `across`.
- A row whose organization is empty belongs to none. Everybody finds it, as before.

Run your tests with the lock on before you deploy it. In `test/test_helper.exs`, after the migrations and before the sandbox mode:

```elixir
if System.get_env("SAMEN_ROW_SECURITY") == "1", do: Samen.RowSecurity.TestRows.on!(MyApp.Repo)
```

`SAMEN_ROW_SECURITY=1 mix test` then binds every page, request and job of your app, and leaves what a test itself writes and reads alone.

## Table by table

Name the tables that go without, and take them out of the list one at a time:

```elixir
config :samen_core, Samen.RowSecurity, enabled: true, except: ["abc_invoice", "abd_line"]
```

Each time, one more migration calls `Samen.RowSecurity.Migration.up(repo())`. A migration of yours that makes a table with an organization column calls it too, after `flush()`; `mix samen.gen.resource` writes that for you.

## Off again

Set `enabled: false` and deploy, with the owner as the user in `DATABASE_URL`, or with a migration that calls `Samen.RowSecurity.Migration.down(repo())`. With the switch off and the policies still there, the user of the app finds no rows.

## What it costs

A statement outside a transaction takes three more round trips to the database. On a database with 1.6 million rows on the same machine, pages took 0 to 50 percent longer, at most 15 milliseconds. Keep the database near the app, and put several statements of one
page or job in one transaction. A search by text or by similarity in one organization with millions of rows in a table gets slower, because Postgres reads the rows of the organization first. Measure yours.
