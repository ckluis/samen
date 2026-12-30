# ADR-066 — Row-level security in Postgres, as a second lock

- **Status:** **ACCEPTED (2026-12-28, issue #306: a second lock, off by default); BUILT.**
- **Date:** 2026-12-30
- **Governs:** `Samen.RowSecurity` and the modules under it, `Samen.Web.Rows`, `mix samen.verify.row_security`, `mix samen.gen.app --row-security`.
- **Builds on:** ADR-055 (the schema of the framework), ADR-058 (the framework's suites), ADR-054 (one instance per database).

---

## 1. Context

An organisation sees its own rows because of a policy in Ash (`Samen.Policy.OrgScope`). That lock is in the app. A read with `authorize?: false`, a query with Ecto or a report in SQL goes past it, and what stops a
mistake there is a lint that asks for a reason (`mix samen.verify.read_scope`) and a review. Postgres can hold the same line itself: a policy on a table, which the database applies to every statement.

## 2. A switch, off by default

**D1. The second lock is `config :samen_core, Samen.RowSecurity, enabled: true` and one migration.** An app that leaves it off runs the statements it ran before: each function of the repo is the one it was, no policy is on a table, and
no job or page does anything else. The first lock does not change in either case. No policy of Ash is taken out because Postgres has one too.

## 3. How a transaction names its organisation

**D2. With settings that end with the transaction.** `Samen.RowSecurity.Repo`, in the repo of the app, sends one statement before the first one of a transaction:
`SELECT set_config('samen.org_id', $1, true), set_config('samen.across', $2, true)`. Nothing stays on a connection, so a pool, PgBouncer in transaction mode and the pooler of Neon hand it to the next one clean. A statement outside a
transaction gets one of its own. Rejected: `SET` for the session, which a transaction pooler gives to somebody else, and a database user for each organisation.

**D3. A process names the rows, not a query.** `put_org/1` for the rest of the process, `with_org/2` for a function, `across/2` with a reason for work that has no single organisation. The nearest wins. A process that named nothing takes the
organisation of the actor of an Ash action, and a `Task` that of the process that started it. The framework names them where it already decides whose page, request or job it is (`Samen.Web.CurrentOrg`, the key check of the API, the arguments
of a job).

**D4. A process that names nothing gets no rows.** An empty page is a mistake that is seen; the rows of another organisation are one that is not. `report: true` writes in the log which line of code read a covered table without a name.

## 4. The policy, and the tables

**D5. One policy, the same on every table, for reading and writing:** the row is of the organisation that is named, or work across organisations was named. The two settings are read in a sub-select, once for a statement. The rule is a `CASE`,
because Postgres estimates a plain comparison as one more filter, expects almost no row, and sorts where it should walk the index.

**D6. A table is covered when it has an organisation column** (`<abbrev>_org_id`), found in the database and not in a list: 78 to 113 tables in the three apps of this repository. The table of the organisations is covered too, where the row is one.

**D7. A row without an organisation belongs to none, and the lock does not concern it:** a person's account and sessions, and what the operator keeps for the whole app. So an organisation can also take its name off a row of its own, where the column
may be empty.

**D8. What is not covered, and what holds there.** The key store, the vault and its ledger hold no organisation; a token says nothing without the key, and a reveal has its own checks. The catalog and the version tables hold no data of a customer.
The job queue holds ids, never personal data. The audit trail (`aud_event`, `aud_chain`) is written before anybody is signed in and from every plane; it is append-only, and its hashes show a change.

## 5. Work across organisations, and the two database users

**D9. The operator's console, a sign-in, a nightly sweep and a job of AshOban's triggers name `across`.** It is the same user of the database: a second pool for the operator would double the connections of an app that runs as one instance, and
would keep out nobody who can run code in the app. `across/2` takes a reason, so a search finds every place.

**D10. The app serves with a user that owns nothing it is bound by.** The owner of a table, a superuser and a role with `BYPASSRLS` pass by every policy. So the owner migrates and makes backups (`DATABASE_OWNER_URL`), and the app serves with another
user (`DATABASE_URL`). `Samen.RowSecurity.Owner` runs the migrations of a release as the owner and gives the other user its rights. One table changes hands: `aud_event`, because the app makes its monthly parts; the right to change or delete a row is
taken away there.

**D11. A production build does not start with a user the policies do not bind**, and no build starts while a covered table has no policy. A lock that is on in the config and open in the database would be worse than none. In development the user is
usually a superuser, and the log says so.

## 6. What it costs

Measured on a copy of Driftwood's development database with 61 organisations and 1.6 million rows, 20,000 per table in the largest organisation, Postgres on the same machine, the median of 20 requests:

| Page | Off | On |
|---|---|---|
| `/broker` | 2.4 ms | 3.2 ms |
| `/crm/companies` | 20.4 ms | 20.1 ms |
| `/crm/pipeline` | 35.9 ms | 36.4 ms |
| `/support` | 13.4 ms | 15.8 ms |
| `/billing` | 17.5 ms | 25.1 ms |
| `/billing/invoices` | 21.3 ms | 28.2 ms |
| `/notifications` | 29.7 ms | 44.7 ms |
| `/operator/accounts` | 49.3 ms | 53.5 ms |

Most of it is the way to the database: a statement outside a transaction takes three more round trips. On the same machine that is a part of a millisecond; with a database one millisecond away it is three for each statement. Several statements in
one transaction pay once.

**D12. An index does not help a search the policy cannot trust.** Postgres runs the policy before a function that could tell what a row holds (`ILIKE`, full text, `pgvector`, `citext`, `jsonb`). Such a search reads the rows of the organisation, by the
index on the organisation column, and not the index of the search itself. In the largest organisation above it took as long as before; an organisation with millions of rows in one table will feel it.

## 7. On and off, table by table

**D13. `except:` names the tables that go without.** An app that turns it on in steps names them all, and takes them out one by one with a migration each. `mix samen.verify.row_security` fails on a table without the policy that is not named. Off again is the
switch, and `Samen.RowSecurity.Migration.down/2` for the policies.

**D14. The proof is a test over every covered table** (`Samen.RowSecurity.Proof`). It writes a row of two organisations and asks for them in plain SQL, as a user the policies bind. The three apps run it with policies it puts on and takes off again, and their suites run
a second time with the lock on (`SAMEN_ROW_SECURITY=1`).

## 8. Consequences

- It is a lock against a mistake in a query. Somebody who can run code in the app can name another organisation, or `across`.
- `Ecto.Adapters.SQL.query/4` does not pass through the repo. Inside a transaction it finds the rows that were named, outside one none. Code calls `MyApp.Repo.query/3`.
- An app's own code that has no page, API request or job of the framework around it names its organisation itself: a socket, a script, a server process.
- An operator who changes a row of an organisation, and a check that a value is unique over all organisations, need `across`.
