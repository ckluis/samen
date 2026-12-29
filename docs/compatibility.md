# What a version of Samen promises

**What this page lists works in every 1.x release, from 1.0.0 on** (ADR-062). Samen follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html): 1.1 adds, 1.1.1 fixes, 2.0 may break. The releases before 1.0.0 promise nothing.

## Within 1.x, these keep working

| What | How it is held |
|---|---|
| Documented modules, and their documented functions, macros and callbacks | the list below |
| Route macros of `Samen.Web.Router` | the list below, with their options |
| The names of the audit trail and of the record of protected access (`Samen.AuditChain.Events`) | the list below; the rest of an entry's text is not promised |
| The addresses that a mail, another service or a calendar program holds, where the app gave its route macro no other `path:` | the list below. No other address of a page is promised |
| The resource DSL: sections and options of `samen`, `pii`, `meaning` and `context` | the list below |
| Config keys of `:samen_core`, `:samen_web` and the packages, and those Samen reads from your own app | the list below, for the keys. The options inside an entry are part of the promise and are not in the list |
| Mix tasks and their documented options | the list below |
| The environment variables that the guides, the runbooks and the generated `docs/runbooks/deploy.md` name | review; they are not in the list |
| The telemetry events and the metadata keys that [alerts.md](runbooks/alerts.md) names | review; they are not in the list |
| The exit status of the Mix tasks: 0 when it holds, another number when it does not | the tasks' tests |
| Names of the framework's tables and columns, of suites and of abbrevs | the list below, and the schema steps: a released step is never rewritten |
| The shape of your JSON API | `mix samen.verify.api_contract` in your own app |

- The modules that a migration of yours calls (`Samen.Schema` and every `*.Migration`) stay for all of 1.x, with the versions they know, so an old migration runs on a new database.
- An upgrade goes from any 1.x to any later 1.x, with the steps of the [upgrade guide](upgrade/README.md).
- Something that is to go is deprecated first: it works and warns for at least one minor release, and goes at 2.0 at the earliest.
- The release before runs on the newer schema, so you can go back one release without touching the database.
- Fixes go into the newest minor release.

## Not promised

- A module with `@moduledoc false`, or a function without documentation.
- The pages: every `Samen.Web.*Live`, `Samen.Web.*.*Live`, `Samen.Web.*Controller` and `Samen.Web.*.*Controller`, and what they read, `Samen.Web.*.Reads` and `Samen.Web.*.*Reads`. A `*` is
  one or more characters of one part of the name, so `Samen.Web.Live` and `Samen.Web.CRM.Live`, which hold parts of pages, are promised. An app mounts pages with the route macros. Three things keep
  working although these names cover them: `use Samen.Web.ListLive`; `Samen.Web.Settings.Reads.principal_ref/3`, which generated pages call; and `Samen.Web.Auth.AccountController`
  with the action `resend_verification`, for a route that an app wrote by hand (step B12 of the guide from 0.1.0).
- The names of the actions and of the API types of a suite that is experimental: `docs`, `locations` and `sales_ops`, which no page of the framework shows. Its tables are kept and moved by every
  upgrade like those of any suite, and a change of a name stands in the changelog. `mix samen.suites` marks them.
- What the pages of an account and of feedback call: `Samen.Billing.PlatformWrites`, `Samen.Identity.AccountDelete`, `Samen.Identity.EmailChange`, `Samen.Web.Feedback` and
  `Samen.Web.Operator.AccountActions`. An app has the pages, and for feedback also `Samen.Scopes.Support.Feedback` and its routes `/api/v1/feedback`.
- Reporting usage to a payment provider, which is experimental: `Samen.Billing.UsageReporter`, `Samen.Billing.UsageMirror`, `Samen.Billing.PlatformUsageMirror`, `Samen.Billing.FakeUsageMirror` and the callback
  `report_usage/2` of `Samen.Billing.Provider`. That callback keeps its name, and what it gets may change. No real account was used yet. Recording usage and its totals (`Samen.Billing.Meter`, `Samen.Billing.UsageTally`) is promised.
- What is not built yet, and answers every call with an error: `Samen.Anchor.S3ObjectLock`, `Samen.Cdc.ClickHouse`, `Samen.Delivery.Api`, `Samen.Delivery.Smtp` and `Samen.Files.Storage.S3`.
  Each is promised from the release that makes it work.
- Four commands that an app from before 0.9.0 runs once: `samen.gen.api_key_digest_unique`, `samen.gen.api_key_scopes`, `samen.gen.csat_token_digest_unique` and `samen.gen.reveal_requests`
  (`Mix.Tasks.Samen.Gen.ApiKeyDigestUnique`, `Mix.Tasks.Samen.Gen.ApiKeyScopes`, `Mix.Tasks.Samen.Gen.CsatTokenDigestUnique`, `Mix.Tasks.Samen.Gen.RevealRequests`). A later release may leave them out.
- The machinery behind the Mix tasks, the build and the key store. It is documented for whoever works on samen itself, and is not in the list:
  - all of `Samen.Gen.*`, `Samen.Lint.*`, `Samen.Verifiers.*`, `Samen.Pii.Verifiers.*`, `Samen.Transformers.*`, `Samen.PiiReads.*`, `Samen.CatalogMeaning.*` with
    `Samen.CatalogMeaning`, and `Samen.NoPlaintextPii.Tiers.*`. The tasks are promised;
  - `Samen.Verifier`, `Samen.PiiClassify`, `Samen.PiiReasonScan`, `Samen.AbbrevRegistry`, `Samen.Migration.DownCheck`, `Samen.Jobs.QueueParity`, `Samen.Cdc.NeverReadCurrent`,
    `Samen.Cdc.NeverReadCurrent.Violation`, `Samen.Web.Reads.Lint`, `Samen.Web.Reads.SwallowLint`, `Samen.Web.Reads.Adoption`;
  - `Samen.Kms.Binding`, `Samen.Kms.Binding.Refused`, `Samen.Kms.Crypto`, `Samen.Kms.AfterRestore`, `Samen.Kms.Export`, `Samen.Kms.Import`, `Samen.Kms.Rotation`, `Samen.Vault.DekMemo`. An app has the
    commands of `Samen.Kms.Reconcile`;
  - `Samen.Automation.Definition`, `Samen.Automation.DispatchWorker`, `Samen.Automation.NonPiiPredicates`, `Samen.Automation.RunRecord`, `Samen.Automation.StepWorker`. An app has
    `Samen.Automation` and `Samen.Automation.Runs`;
  - what stands in for a service in samen's own tests: `Samen.Automation.Actions.Webhook.Resolver.Test`, `Samen.Automation.Actions.WebhookHttpAdapter.Test`,
    `Samen.Egress.Guard.Resolver.Test`, `Samen.Webhook.HttpAdapter.Test`, `Samen.Web.Reads.Guard.InjectedFault`, `Mix.Tasks.SamenWeb.TestSetup`.
- The HTML and CSS of the pages, and texts, log lines and error messages.
- Test support: `SamenCore.*`, fixtures, and the seams the framework's own tests use.
- Files a generator wrote into your app. They are yours; a later generator may write them differently.
- The lowest version of Elixir, Erlang or Postgres. A minor release may raise it, and its notes say so.

## The list

Each package has one, `priv/samen/public_surface.txt`, written by `mix samen.surface --write` from the compiled code. A line is a kind and
a name:

| Kind | Entry |
|---|---|
| `module` | a documented module, without the machinery named above |
| `function`, `macro` | a documented one, or one that only leads to a documented one (`Samen.UI`), once for each number of arguments it can be called with |
| `callback`, `callback!` | of a documented behaviour. With `!`, an implementation must have it |
| `task`, `flag` | a Mix task, and an option its documentation names |
| `config` | an application and a key. `<app>` is your own application |
| `dsl` | an extension, and the path to a section, an entity or an option (with `:`) |
| `table`, `column` | of the framework's tables. A suite's have the names of a new app; an app that adopted its tables keeps its own |
| `option` | an option of a route macro. The keys of `labels:` are described with the macro and are not in the list |
| `event` | a name of the audit trail |
| `address` | a method and a path |
| `suite`, `abbrev` | a suite, and the owner of a name |

**Release 1.0.0 froze the list** (`mix samen.surface --freeze`), and its first line names that release. The test suite of each package refuses

- an entry that is gone, and
- a new callback that an implementation must have, in a behaviour that is listed,

until the major version is higher. A new entry has to be written into the list (`mix samen.surface --write`), so that it is held from then on.

The list knows names, not behaviour. That a function still does what it did is for its tests.
