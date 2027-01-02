# Changelog

All notable changes to Samen are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); Samen follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html) from 1.0.0 on.

## [Unreleased]

### Added

- **A second lock in the database, off by default.** With `config :samen_core, Samen.RowSecurity, enabled: true` and one migration, Postgres itself gives a query only the rows of the organization it is about, also when the
  query goes past the policies of your resources. `mix samen.gen.app --row-security` makes an app that has it. In production the app then serves with a database user that does not own the tables, and refuses to start with
  another. Pages took 0 to 50 percent longer in our measurement. [The guide](docs/guides/row-security.md), and [step D106](docs/upgrade/from-v1.0.0.md) for an app you have. An app that leaves it off does nothing. (#306)
- **The sign-in page leads on.** "Forgot your password?" and "Create an account" are on it, and both of those pages lead back. A provider named in `oidc:` that has its credentials gets a button. Where the app sends
  no mail, the page says that the administrator sets accounts.
- **A new app with the Files page takes files.** `mix samen.gen.app --modules files` writes the settings an upload needs, and reads the directory for production from `SAMEN_FILES_DIR`. `Samen.Files.ready/1` says whether an app
  can take a file, and `Samen.Files.limits/1` what it takes.
- **A virus scanner of your choice.** Uploaded files are locked until a scanner calls them clean. The one who runs the app now chooses it while setting it up: none, a ClamAV they installed themselves, or a module of their own
  (`SAMEN_FILE_SCANNER`, `Samen.Files.Scanner`). Each upload is then scanned in the background, and files that wait are scanned later. A file in which something is found gets the status "infected" and stays locked.
  `Samen.Files.check_scanner/1` asks a scanner whether it works. ClamAV is GPL software: samen neither contains nor installs it. [Step D108](docs/upgrade/from-v1.0.0.md). Tested against a stand-in that speaks ClamAV's protocol, not yet against ClamAV itself.
- **No GPL in samen, checked.** A step of the gate fails when a package or a file under such a licence comes in.

### Fixed

- **The Files page stored nothing.** Every file a person picked on `/files` was refused with "upload failed", whatever the settings, because the page did not pass on the organization. Files stored by code of your own were not
  affected. The page now names the size and the types before a file is picked, shows the progress, and says in words why a file is refused.
- **A failed sign-in through an identity provider** is no longer called a wrong password.
- **The CSV import page takes what people bring.** A file over 5 MB, or Import pressed before the file had arrived, took the page down; now it says what is wrong. The UTF-8 file a spreadsheet saves is read, a file in another encoding is refused
  whole instead of stopping half-way, a picked file can be taken back, and of many failed rows the first hundred are shown.
- **"Back to inbox" on a ticket and "Back to tasks" on a task lead back.** They were buttons without an address. `Samen.UI.button/1` now takes `href` and is then a link.
- **A restore that restores nothing says so** on the lists of contacts and plans.
- **The pipeline page's value counts open deals only**, as the dashboard's does. It added won, lost and held ones.
- **After signing in, a person lands on the page they asked for.** A page opened without being signed in led to the sign-in page and from there to the start page. The address now goes along, also past a wrong password, the code page, the
  second factor and an identity provider. Only a page of the same site is followed. `Samen.Web.ReturnPath.login/2` does the same for a check of your own that sends people to the sign-in page.
- **The link that confirms an address asks before it confirms.** Opening it was enough, so a mail program that looks at links beforehand confirmed the address and the person was told that the link is invalid. The page has a button now.
- **The billing page says what happened after a checkout**, and an invoice is shown in its own currency instead of always in dollars.
- **A search hit leads to its page**: a file, contact, company, ticket, task, campaign or conversation the same app has a page for. ⌘K no longer sends an empty search, and the
  search fields of the operator pages that did nothing are gone.
- **The chat page calls nobody online.** It showed everybody as online and knew nothing about it. The newest message stays in view, the box empties after a message was sent, and a
  message has at most 4,000 characters.
- **A task can be given a due time, a person and a description**, in the form for a new one and with Edit on its page, where "New subtask" makes one under it. The tree and the
  timeline lead to the task, and the list shows the due date of a task that is done as well.
- **The pages that ask an AI say that it is at work.** They stood still until the answer came, a second click asked and paid twice, and an answer that took more than 30 seconds was
  lost. The page of an agent's runs now follows a run that goes on.
- **Setting up two-step sign-in shows a QR code.** The page said "scan this" above a line of text. The code is drawn by samen itself; the secret goes to no service.
- **A list keeps what you chose.** What a person searches, sorts and filters in a list is in the address of the page, so Back, a reload and a link lead to the same list. The term of a search page too.
- **A list says how many there are, and where it stops.** Under a list with pages stood the number of rows on the page; now it is the number of all of them, counted up to 10,000. A list without pages that shows 200 rows says that
  there may be more, instead of ending silently.
- **Tickets show the newest first**, for the team and on the operator's desk, with the date they came in. They were in the order of their subjects. They can be narrowed by status and by priority, and files by status.
  [Step D110](docs/upgrade/from-v1.0.0.md) for an app you have: a migration with an index (version 16 of the framework's schema).
- **A message of a ticket starts at the margin.** Its first line stood far to the right.
- **The operator's revenue and analytics pages show the newest figures also after years.** The revenue page stopped after 360 rows and the analytics page after 260, from the oldest on: after five years, or one,
  the newest months and weeks were missing, and "MRR" was an old one. Both pages now show the newest, and say when their figures were calculated. The months of the revenue page stand newest first.
- **The webhook page fits.** Seven columns instead of eleven, with the payload folded. It says when its list is cut, and Replay and Resolve say that they work.
- **A calendar file is recorded like a CSV export**: who downloaded it and how many events it held (`calendar_export` in the audit trail). An organization with more events than an export may have gets a refusal instead of a file that
  takes the server's memory. Making the file no longer takes longer and longer with many events.
- **A file that cannot be opened because no storage is set up says so**, instead of "storage error".
- **A company's page opens without adding up the whole customer book.** The totals of all customers are read when somebody asks for them.
- **A password reset also ends a sign-in that is under way.** A sign-in that began with the old password and finished at the same moment as the reset could keep its session. The session is now made while the account's row is
  held, and only when the password is still the one that was typed.
- **The request for a reset link or a new confirmation takes as long for an address with an account as for one without.** What is written for an account is written after the answer.
- **An erased person's audit entry takes no new text** when their key comes back with a restored copy of the key store.

### Changed

- **The links of a mail stay out of the request log.** A request whose path carries such a link's secret gets no line in it (`Samen.Web.RequestLog`). [Step D109](docs/upgrade/from-v1.0.0.md) for an app you have.
- **One address gets at most 10 invitations an hour**, from all organizations together (`invite_address` in `config :samen_web, Samen.Web.RateLimit`).
- **Uploaded files are not kept in a temporary folder in production.** `Samen.Files.Storage.Local` without a `root:` used the temporary folder of the server, which is cleared. In production it now answers `:not_configured` and
  keeps nothing. [Step D107](docs/upgrade/from-v1.0.0.md) moves the files you have.

## [1.0.0] — 2026-12-29

From this release on, what [docs/compatibility.md](docs/compatibility.md) lists works in every 1.x. An app runs on 0.9.0 before it takes 1.0.0, because this release no longer has the older engines or the commands that convert what an app stored for them.

**What is new**

- **A promise.** Documented modules and functions, route macros, config keys, Mix tasks, and the names of tables and columns stay for all of 1.x. Something that is to go warns for at least one minor release, and goes at 2.0 at the earliest. A test in each package holds the list.
- **Languages.** A person chooses a language and an organization its default. The pages of samen, mails and notices are in the language of who reads them. One command writes the files for a new language; samen has no translations of its own yet, so your app brings them ([the guide](docs/guides/languages.md)).
- **Time zones.** A person has one, and an organization its default. A workflow that starts every Monday at 9:00 does so in its own zone, in summer and in winter. The digest and events that repeat follow the clock of their zone too, and the pages of samen show dates and times in the zone of the reader.
- **Email on the right contact.** The mailbox finds a contact by its address among any number of them, and says so when two contacts have the same address.
- **Faster pages.** A page of the framework reads its data once when it opens, not twice.
- **Backups.** A restored database can be compared with the primary, table by table.
- **Members.** Every way to change a membership follows the same rules, writes an audit row, and looks at the role a person has now.
- **Your own account.** A person changes the address they sign in with, and deletes their account, on the page Security. Owners and admins see what the app stores about their organization, and download the list.
- **The operator's side of an account.** On one page an operator suspends an organization, changes its plan, gives money back and writes notes. Each of these leaves an audit row. In a suspended organization nobody gets in, its workflows, digests and marketing emails wait, and nothing is deleted.
- **Feedback.** In an app with Support, people and programs with an API key tell whoever runs the app what is wrong or missing. The operator reads it on a page of the console, with the text masked.
- **Failed payments.** The operator's book can keep each invoice that could not be collected. The features then stay for 14 days from the first failure, or as many as your app sets, and never less than what is paid.
- **Usage, experimental.** The operator's book can report metered usage to the payment provider, in Stripe through meters. It is off until your app sets it, and how it is set up may still change in a minor release.

**What is gone**

- The list of actions as a second way to run a workflow, the engine that sent the emails of a sequence itself, and the commands that converted both. A workflow is its steps, and a sequence sends through its workflow.

**What an app must do**

Follow [the upgrade guide from v0.9.0](docs/upgrade/from-v0.9.0.md). `mix samen.upgrade --from v0.9.0` lists the steps for your app and `--apply` writes the migration. An app on `v0.1.0` takes 0.9.0 first.

1. While 0.9.0 still runs: convert the stored workflows and sequences, and let the open enrollments end (step A1).
2. Give the app an abbrev registry of its own, if it has none. Without it the build stops (step B2).
3. On the day, in an app with workflows or sequences: stop the app, make a backup, migrate, start 1.0.0. That migration removes columns, and the only way back is the backup (step D59). Any other app migrates with the site up.
4. After the start, in an app with contacts or billing customers: run `Samen.Pii.Lookup.backfill()` once. Until then the mailbox reads and sends no email for an organization that had contacts before (step D101).
5. If your code decides itself who may work in an organization, leave the suspended ones out (step D104).
6. In an app with Stripe: add `invoice.payment_failed`, `invoice.voided` and `invoice.marked_uncollectible` to the events of the webhook endpoint in Stripe (step D104).
7. If your app has a usage mirror or a payment provider of its own: the mirror names `customer_ref` in place of `provider_ref`, and the provider gets `:total` in place of `:quantity` (step D104).
8. Add the line that runs the checks of the start before the app serves (step D105).

**What was not tested with a real account**

This repository has no accounts at these services. The code is tested against stand-ins on the same machine, or up to the request it builds. Try the ones you use before you rely on them.

| Service | What was tested | What was not | How to try it |
|---|---|---|---|
| Email through Postmark | Postmark took the request with its public test token, which delivers nothing | an email in a real inbox, and a webhook from Postmark | `SAMEN_POSTMARK_SMOKE=1 mix samen.smoke.postmark`, then a sign-up on your own server ([byo-esp.md](docs/guides/byo-esp.md)) |
| Email through Amazon SES or Resend | the request, and the reading of answers and webhooks written by hand | any call to the service | `SAMEN_ESP_LIVE=1 mix samen.smoke.ses`, or `samen.smoke.resend` |
| Payments through Stripe | checkout, plans, invoices, refunds, unpaid invoices, reported usage and webhooks, with answers written by hand | any call to Stripe, with a test key or a live one | [real-accounts.md](docs/runbooks/real-accounts.md), section 6: Stripe's test mode in your own app, before a live key |
| Master key in AWS KMS | the whole path, with a stand-in for Amazon | any call to AWS | [real-accounts.md](docs/runbooks/real-accounts.md), section 3 |
| Restore on Neon | the restore and the comparison, on a local Postgres | a Neon branch | section 1 |
| Deploy on Fly.io | the generated files and the container image, on a local machine | a deploy | section 4 |
| Anthropic | the agent, its budgets and approvals, with answers written by hand | an answer of a real model | section 5 |

Files kept in S3, email over SMTP, the audit log's copy in S3 and the export to ClickHouse are not built yet: each answers every call with an error.

**Versions.** Schema version 15. Tested with Ash 3.43.0, AshPostgres 2.16.1, Spark 2.7.12, Ecto 3.15.0 and Oban 2.23.0, on Elixir 1.20.4 and OTP 29.1.1, with Postgres and pgvector.

The entries that follow say it in detail, the newest first.

### Changed: the checks of a start run before the app serves

- `{Samen.Schema.Status, <App>.Repo}` in the children of an application, right after the repo, runs the checks of the start there: the schema, the suites, the binding of the key store and what the key store says of this
  database. A start that is refused has run no job and answered no request. `Samen.Schema.Status.checked/3` at the end of `start/2` raises the refusal with the same message as before, and still runs the checks in an app without the line.
- Generated apps and the three apps of this repository have the line. The drill of a packaged release proves that a refused app never listened.
- **Upgrade:** step D105 of `docs/upgrade/from-v0.9.0.md`, one line.

### Added: every page of the framework can be translated, and shows times in the reader's zone

- Each text of the pages of `samen_web` goes through Gettext: about 3,000 of them, with the names of statuses, roles and fields (domain `names`) and what a form says under a field (domain `errors`). An app brings the translations,
  as before; `mix samen.text.merge` puts the new texts into the files of its languages. In English the pages read as they did.
- Dates, times, numbers and amounts of those pages are in the zone and the language of the person who reads them. Billing periods, AI cost and the reports of an operator stay in UTC. An amount that is not in dollars shows its currency.
- `Samen.UI.sentence/1` puts a link or a value in bold inside one translated sentence, `Samen.UI.Names` translates a value of a list, and `Samen.Format.cents/2` writes an amount that is kept in cents.
- `form_field` has `in_zone`: a `datetime-local` field in the reader's zone, with `Samen.UI.Form.params/1` for what it sends. The screens of `mix samen.gen.resource --live` and `mix samen.gen.field` use it. A field without it means UTC, as before.
- `mix samen.verify.text --every` asks a reason for every string that looks like words, and `# text of this file: <why>` gives one for a whole file. The plain check also reads functions and variables named `…_copy` and `…_crumbs`.
- **Upgrade:** point 6 of step D102 of `docs/upgrade/from-v0.9.0.md`, for an app with a `datetime-local` field of its own.

### Added: a suite without a page is marked experimental

- `Samen.Suites.experimental?/1` and `mix samen.suites` name the suites that no page of the framework shows: Docs, Locations and SalesOps. Their tables are kept by every upgrade; the names of their actions and API
  types may change in a minor release (`docs/compatibility.md`).

### Added: failed payments and usage at the payment provider are kept

- `Samen.Billing.PlatformDunningMirror` keeps an invoice of the operator's book that could not be collected, with the provider's own schedule, in the new `Samen.Scopes.Billing.DunningCase`. An app made with
  `--billing stripe` has it in its config.
- A failed payment leaves the features for 14 days from the first failure (`config :samen_core, :billing_grace_days`; 0 is at once), and never less than what is paid. They end sooner when the provider says that the
  subscription is unpaid or cancelled. They come back when no invoice of the subscription is owed.
- An invoice that is voided or given up at the provider closes its case; one that is given up does not give the features back. Stripe has to send `invoice.payment_failed`, `invoice.voided` and
  `invoice.marked_uncollectible`: add them to the webhook endpoint.
- A subscription has `subscription_items`: the provider's reference of each item with its price and the metric it counts. `samen_stripe` reads the metric from the metadata `samen_metric` of the price.
- `Samen.Billing.PlatformUsageMirror` reports the usage of the operator's book, as the total of the billing period so far. `samen_stripe` sends it as meter events, for a meter that takes the last value. Reporting usage is
  experimental and was not tried against a real Stripe account.
- **Changed:** `c:Samen.Billing.Provider.report_usage/2` gets a `:total` and a `:customer_ref` where it got the difference and the reference of an item, a `Samen.Billing.UsageMirror` names the `customer_ref`, and
  `Samen.Billing.UsageReporter.idempotency_key/3` takes the total and its time. `samen_stripe` no longer sends usage records, which Stripe has taken out of its API.
- An app with a Billing of its own adds a column to its table of subscriptions.
- **Upgrade:** step D104 of `docs/upgrade/from-v0.9.0.md`.

### Added: feedback to whoever runs the app

- In an app that lists `Samen.Scopes.Support` a member writes on `/settings/feedback` what is wrong or missing in the app, or an idea. Everybody reads their own, an owner or admin all of the organization's. A
  link can say what it is about: `/settings/feedback?about=/deals`. A program with an API key sends it with `POST /api/v1/feedback` and lists with `GET` what its person may
  read; the row says that a program wrote it. Of the page only the route is kept.
- The operator reads what every organization in their scope wrote on `/operator/feedback`, with the text masked, and marks it as seen or done. To read a text they ask the organization, like for any other record.
- It goes on while the suite Support is switched off; it is the one resource that does. One person writes at most 20 in an hour.
- An app made with an API serves `/api/v1/feedback`. Another one that lists Support says `json_api: true` in `config :samen_core, Samen.Scopes.Support` and adds the domain to the router of its API. A key needs the
  scope `support.feedback`. The OpenAPI document of an app names an attribute that a create action asks for with `require_attributes`.
- `Samen.Policy.AuthorOnly` lets a person read what they wrote.
- **Upgrade:** step D104 of `docs/upgrade/from-v0.9.0.md`.

### Added: an organization sees what the app stores about it

- Privacy in the settings links to "What this app stores", for the owners and admins of an organization: every kind of record with its fields, the personal ones first, each with the description of the catalog.
  The list can be downloaded as CSV. It is made from the code (`Samen.DataMap.Organization`), reads no row and shows no stored value.

### Added: a person changes their sign-in address, and an operator suspends an account

- On the page Security a person asks for another sign-in address with their password or second factor. The new address gets a link that is good for one day, the old one a notice, and nothing changes before the
  link's button is pressed; then the old one gets a second notice. An address that has an account already gets a mail without a link, and the page answers the same.
- A person deletes their own account there. It is erased the way `Samen.Dsar` erases a person, in every organization they belong to. The only owner of an organization that has other members removes them first, or asks the operator of the app.
  The only member of the organization that runs the app adds somebody first, and the only member of one that pays ends the subscription on the page `/plan` first. In an app without that page they go, and the
  operator's page of the account says that its subscription runs on. The mailbox a person connected is released.
- The operator console has a page of actions for each account: suspend it and lift that, change its plan, give money back for a paid invoice, and write notes. Each asks for a reason, but a note, needs the
  operator's write role and is a row of the audit trail. The plan and money back need an admin of the operator (`:operator_admin`).
- In a suspended organization nobody is an active member: no page, no API key and no workflow, and marketing emails, digests and notification mails wait until the suspension is lifted. Workflows that were held then go on. Nothing is deleted. `Samen.Identity.Suspended` names the suspended ones.
- A plan with a subscription changes at the payment provider, and money goes back there: `Samen.Billing.Provider` has the optional `refund_invoice/3`, and `samen_stripe` does it. Without a provider the page says so.
  A refund whose answer was lost stays open on the page and in the audit trail, and asking again for the same amount never gives the money back twice.
- `use Samen.Suite` takes `added:`, for a resource that a later step brings to a suite apps have. `Samen.Scopes.Support` has the first, `AccountNote`; the map of an app that adopted the suite may leave it out.
- Version 15 of the schema adds the columns and the table.
- **Upgrade:** step D104 of `docs/upgrade/from-v0.9.0.md`.

### Added: a check of a restored database, and what 1.x promises

- `Samen.Backup.Restore.RestoredDatabase` checks a database that is restored already, such as a Neon branch at a point in time, against the primary: every table, by its number of rows and a
  checksum. It reads only, and refuses the primary itself. `Samen.Backup.Verification.capture/2` makes the manifest of the primary, for all tables in one snapshot.
- `Samen.Backup.Verification.verify/1` answers `{:error, :no_expected_manifest}` when it gets no table to compare. `Samen.Backup.Restore.LocalPgDump` reads in UTC, as `capture/2` does.
- `docs/runbooks/real-accounts.md` has the commands of the checks that need an account at Neon, AWS, Fly.io, Anthropic or Stripe, and what counts as done. None was run for this repository.
- The list of what 1.x promises has the options of the route macros, the names of the audit trail (`Samen.AuditChain.Events`), the addresses that mails and other services hold, the functions of `Samen.UI`, the config key of each part's repo, and every function a generated app calls. It has no page or controller, nothing that is not built yet, and not the machinery behind the Mix
  tasks, the build and the key store, which `docs/compatibility.md` names. That page also says that environment variables, the telemetry events of the alert page and the exit status of a task are promised.
- **Upgrade:** step D103 of `docs/upgrade/from-v0.9.0.md`, for an app whose own code names such a module or checks its backups.
- `Samen.Kms.prod?/1` is documented, for an adapter of a key store.

### Security: mint 1.12.2

- `mint` moves from 1.12.0 to 1.12.2 in the six adapter packages that lock it (EEF-CVE-2026-155482), and their floor is `mint >= 1.12.2`. An app takes it with `mix deps.update mint`.

### Added: a person has a time zone, and an organization its default

- The profile page lets a person choose a time zone, and an admin the default of the organization; who chose none has that default, and then the app's (`config :samen_core, Samen.TimeZones, default: …`, UTC unless set).
  `Samen.TimeZones` answers whose zone it is, and gates and plugs of the framework set it with the language.
- `Samen.Format` writes a date, a time, a number or an amount in the reader's language and time zone. English keeps its form, `2026-12-26 14:05`.
- A schedule of a workflow has a time zone: "every Monday at 9:00" is 9:00 there in summer and in winter. A new one gets the zone of its organization, and the editor changes it. A workflow from before stays in UTC.
- A digest is due in the zone of who gets it, for every zone and with summer time. A zone of the digest itself that is no zone counts as not set.
- An event that repeats stays at its hour on the clock of its own zone, on the calendar and in the calendar file, which describes the zone. Every other time in that file is in UTC, as before.
  The first occurrence is the start of the event, also in an hour that exists twice, and the file then gives the length of the event instead of its end.
- `mix samen.verify.dates` names a date that a page or a mail writes by hand. A generated app runs it in `ci.sh`.
- The rules of the zones come with the package `tz`, which needs no network. `Samen.Notifications.Digest.offset_minutes/1` is gone, and `Samen.Automation.ScheduleArm.next_fire/3` takes the zone.
- Version 14 of the schema adds the columns.
- **Upgrade:** step D102 of `docs/upgrade/from-v0.9.0.md`. [ADR-065](docs/adr/ADR-065-time-zones.md) has the decisions.

### Added: every mail and notice is in the language of who gets it, and an app gets its translation files

- The mails about an account and its payments, the survey, the digest, the line to unsubscribe and every notice are worded in the language of the person who gets them; for somebody without an
  account, such as a customer or a subscriber, in the default of the organization that writes. A notice keeps the language it was written in. `Samen.Identity.Language.of_recipient/2` gives the
  language when only the organization and the recipient are known.
- `Samen.Delivery.Rendering.lifecycle_content/2` and `csat_survey_content/3` take the language as an argument, and `render/5` takes `:language`, in which the template of the mail runs. The
  `rendered_body` of `Samen.Notifications.Engine.notify/2` can be a function, which is called in the language of the recipient. `mix samen.verify.text` reads the texts of notices.
- `mix samen.text.language nl` writes the files of one more language, with every text of the app and of the framework; `mix samen.text.merge` brings new texts in after an update, and
  `mix samen.text.status` counts what is not translated. A text whose English changed is in English until somebody translated it again. [docs/guides/languages.md](docs/guides/languages.md) explains it.
- A generated app has its texts in Gettext from the first day: a backend of its own, one for its words for the framework's texts, and a step of `ci.sh` that finds a new text outside Gettext. The screens
  of `mix samen.gen.resource --live` and `mix samen.gen.field` are written that way, and an app that has no backend gets one with its first new screens.
- The files for the framework's texts are in `priv/samen_gettext` of the app. A directory inside `priv/gettext` does not work for them, because Gettext takes it for a language.
- **Upgrade:** point 4 of step D100 of `docs/upgrade/from-v0.9.0.md` names the calls that changed.

### Added: the upgrade guide has a way for an app that holds a changed copy of Samen

- Step A3 of `docs/upgrade/from-v0.1.0.md` has two ways and says when to choose which: merge the release into the copy, or move the app's own code into the app. For the second it lists what an app
  can have in its own tree, and where each is described. `docs/guides/scope-authoring.md` says how a scope of one app differs from one of the framework.
- `scripts/vendor_report` counts the files an app added by directory, and with `--to <release>` lists those that the app and the release both changed.
- The guides say that `bin/<app> rpc` needs a release with a node name, and what to do without one.
- `mix samen.upgrade` lists step B27 for an app without the routes of sign-in, or with accounts still to connect, and step D24 for an app that serves MCP. An `applies:` line can join conditions with "or".

### Changed: the tools of this repository

- Every patch in `scripts/sabotages/` has a number of its own: 18 have a new one, 5340 to 5357. The lint refuses a second patch with a number that is taken, and one that deletes more than 80 lines.
- `ci/actions_timeouts.tsv` has a row for each leg of the upgrade rehearsal: 65 and 35 minutes, twice the slowest nightly run.
- `scripts/sabotage reauthor <n>` proves a patch whose change was written again by hand: its header is the committed one byte for byte, it applies, and its named test fails under it.
- A generator probe asks Hex again, up to three times, when it could not be reached. An answer of Hex is judged once.
- A generator probe drops the databases it made when it ends, also after a failure or a signal, and no other database. `GEN_PROBE_KEEP_DATABASES=1` keeps them. The restore test, the multi-node test
  and an interrupted point-in-time recovery drill drop theirs too.
- The flagship generator probe also opens an organisation's landing page (`/home`). `gen_app_web_probe.exs`, whose other checks it already made, is gone.

### Changed: the pages of the framework read once to be opened

- LiveView renders a page for the request and mounts it again for the connection, and calls `handle_params/3` after `mount/3` each time.
  `Samen.Web.LoadOnce` skips the load of `handle_params/3` when it asks the same, and hands what `Samen.Web.Reads.Guard` read for the request to the connection that follows it: once,
  within ten seconds, in the same browser session, for the same page, question and acting person, and out of the memory of the node only. Who acts, and a person's membership, is resolved again each time. A navigation reads as before.
  A page on the operator plane is read again by its connection, and so is one that is larger than a megabyte.
- Every page of `samen_web` that loads in both callbacks uses it. The inbox of notifications subscribes first and says `reuse: false`: its connection reads for itself, once. A conversation still loads twice;
  the documentation of the module says why, and a test names a new page that loads twice. An app's own page can use it: `LoadOnce.mounted/5` in `mount/3`, `LoadOnce.params/3` in `handle_params/3`.
- A chart (`Samen.Web.Reads.aggregate_by!/3`) reads its slices and its total in one statement, a chart over months its months in one. A sum of money
  is added up as numbers; amounts in two currencies still have no sum. The figures of the whole book on a company count invoices,
  subscriptions and tickets in one statement each. Every number is exact, as before.

### Changed: a membership written without `Samen.Identity.Members` follows the same rules

- `:update` and `:destroy` of `Identity.Membership` lock the row and the membership of the person acting, and judge the role that person holds then, not the one in the scope. An actor that is no person of the organization keeps the role of its scope; a person whose membership is gone has none.
- They write an audit row for a changed role, a changed status and a deletion, and withdraw the open invitations of a person who is deleted or removed. The status `removed` also revokes the keys of the membership. `:destroy` is not atomic: a bulk destroy names `strategy: :stream`.
- A suspended admin gets no notice of an accepted invitation, and an organization that suspended a person does not cap that person's sessions.
- Every audit event of an account starts with `identity.auth.`: `identity.auth.email_verified`, `identity.auth.password_reset`, `identity.auth.invite_sent`, `identity.auth.account_opened` and all others. Rows written before the upgrade keep their name, so a search over both asks for both.

### Changed: an erasure and a bulk create check what they did

- An erasure reads every file of the person before it deletes the first one. A read that fails stops it with `{:error, {:erasure_tx_failed, {:files_unreadable, resource}}}`; the erasure stays open in `Samen.Erasure.pending/1`, and the same call finishes it. A file that two specs find is deleted and counted once.
- A bulk create of a resource with protected fields checks each row after the write, whether or not it returns them, and takes back a row whose key is not the one its values were stored under.

### Changed: a generated form reads the choices of a reference once

- `mix samen.gen.resource` and `mix samen.gen.field` read what a `ref` field offers when the page loads, and not at every key typed. A page generated earlier works as it did; to change it, assign the options in `load/4` and name the assign in `options=`.
- On the list, the choices for a new entry are read when its form opens.

### Changed: an email finds its contact among any number of them

- The mailbox sync finds a contact by a keyed fingerprint of its address, made when the contact is written, and decrypts none for it. The billing customer of a company is found by the domain of its email
  address the same way. Both look at every contact and customer of the organisation, however many there are.
- An address that two or more contacts have names none of them. The mailbox page says how many such addresses there are, a contact's page names the others with the same address, and the result of a sync counts the emails (`ambiguous:`).
  `Samen.Mailbox.Match.person_for_address/2` answers `:ambiguous` for one. A company whose domain several billing customers have says so.
- While a contact from before the upgrade has no fingerprint yet, no email of that organisation is read or sent, and the mailbox page says so. `Samen.Pii.Lookup.backfill/0` makes them with the site up; the sync then goes on where it was.
- `Samen.Mailbox.match_again/1` looks once more at the stored emails that are on no record, and leaves one that somebody puts on a record meanwhile.
- `lookup :field, by: :address | :domain` in a resource's `pii` section gives a field of the app's own the same. An erasure takes the fingerprints away, also while a backfill runs or the contact is changed.
- `max_match_candidates` is no longer an option of `Samen.Mailbox.Config` and `Samen.CRM.AccountLink.Config`.
- Version 13 of the schema adds the table `pii_lookup`.
- **Upgrade:** step D101 of `docs/upgrade/from-v0.9.0.md`. An app with contacts or billing customers does not start before its migration ran, and a person runs one command after it.

### Added: a person chooses a language, and an organization its default

- In an app that offers two or more languages (`config :samen_core, Samen.Languages, offered: [...]`), a person chooses one on the profile page, and an admin the default of the organization. A page is in the
  language of the person who looks at it: the person's own, else the organization's, else the app's. An operator's page is in the operator's own language, on a customer's data too. The pages before sign-in
  follow the last choice in that browser, else what the browser asks for. With one language nothing is shown and nothing changes.
- `plug(Samen.Web.Language)` in a pipeline gives the app's own plain pages the same language, and `Samen.Web.Language.tag/0` is the `lang` of a page. `mix samen.verify.routes` names a page without a language in
  an app that offers more than one.
- The emails of signing in (confirm an address, a new password, an account that exists already) are in the language of the person who gets them, and an invitation is in the organization's.
  `Samen.Delivery.Rendering.auth_content/4` and `account_exists_content/2` take the language as an argument. `Samen.Identity.Language` gives the language of a person or an organization.
- The texts for translators are in `priv/gettext/*.pot` of samen_core and samen_web. samen has no translations of its own yet.
- An app that had Identity as its own module, and has the two columns already, moves it into the framework with them.
- Version 12 of the schema adds `language` to the tables of a user and an organization.
- **Upgrade:** step D100 of `docs/upgrade/from-v0.9.0.md`. An app does not start before its migration ran.

### Removed: the earlier engines of the workflows and the sequences

- A workflow is its steps, and one engine runs it. A list of actions is still taken by a save, which stores the one step it is. The columns `actions` and
  `steps_from_digest` of a workflow and `parked_state` of a run go, with the actions `:start`, `:park` and `:unpark` of a run, `Samen.Automation.RunWorker`,
  `Samen.Automation.Convert` and `mix samen.automation.convert`.
- The emails of a sequence are sent by the workflow it names. The enrollments of before are history: a page lists them, an admin can delete one, and nothing changes one. The
  scan of enrollments, `Samen.Sequences.SendWorker`, `Samen.Sequences.Convert`, `mix samen.sequences.convert` and the config key `Samen.Sequences.SendWorker` go;
  emails leave through `config :samen_core, :delivery_provider`.
- Schema version 11 (`Samen.Schema.V11`) removes the columns. It refuses, and changes nothing, while the database holds work that only 0.9.0 can finish: a workflow that is
  not converted, a parked run, an open enrollment, a sequence with emails and no workflow, or an unfinished job. It names each kind with the ids and what to do. An app with
  mounts of its own calls `Samen.Automation.Migration.finish_steps/2` and `Samen.Sequences.Migration.finish_sequences/2`. The step has no way back but a restore of the backup, and
  the app is stopped while it runs.
- `mix samen.upgrade --from v0.9.0 --apply` writes the migration of such a step as a contract migration without a `down/0`.
- What 0.9.0 read under an earlier name is not read any more: `approver_membership:` of `Samen.AI.Agent` (now `config :samen_core, Samen.Identity.ActiveMember, membership:`) and
  `config :samen_core, :ash_domains` in place of `:host_domains`, which is refused at the start with the name of the right key. `Samen.Marketing.Consent.state/3` is gone; use `state_result/3`.
- While Outreach is off, the emails of runs wait with the reason `suite_off` and go when it is on again.
- **Upgrade:** `docs/upgrade/from-v0.9.0.md`. Do step A1 while 0.9.0 runs, and step D59 with the deploy.

## [0.9.0] — 2026-12-28

The first release an app can take by its git tag. It still has what 1.0 takes out, the older engines, and the commands that convert what an app has stored. An app of `v0.1.0` therefore takes 0.9.0 first and runs on it before it takes 1.0.0. Nothing is promised yet; [docs/compatibility.md](docs/compatibility.md) says what 1.x will promise.

**What is new**

- **Sign-in and people.** Sign-up with a code by email, a page for the members, invitations, two-factor, a landing page, and server commands that make the first operator and an account where no mail is sent.
- **Privacy.** A person's data is exported and erased from the settings. An operator asks for a protected value from the console and another person decides. The keys are in a protected directory, or in
  the database under a master key two people keep, or under a key of AWS KMS. After a restore one command applies the erasures made since the backup.
- **Workflows** that run step by step and wait for a time, an event or a person's decision, with an editor and a history of every run. A sequence of emails is one of them.
- **Marketing** that is sent in the background, with a link to unsubscribe, verified senders, and a list of addresses that get no more emails.
- **AI.** What the calls of an organisation cost, evals with recorded answers, a dictionary that says what every table and column holds, and the app's own API as MCP tools.
- **One set of modules and tables.** The suites (people, billing, support, CRM, marketing, workflows, chat, content and the rest) are domains of the framework, listed in the app's config. An app keeps its tables, their
  names and their rows, adds fields of its own to them, and switches off a suite it does not use.
- **Upgrades.** One versioned schema, an abbrev registry of the app's own, `mix samen.upgrade`, and a rehearsal of the upgrade on old apps with data, every night.
- **Much data.** Pages read what they show, the database has the indexes for it, and money in cents is a `BIGINT`.

**What an app must do**

- Follow [the upgrade guide from v0.1.0](docs/upgrade/from-v0.1.0.md). `mix samen.upgrade --from v0.1.0 --app <path>` lists the steps for your app. An app that is deployed rehearses the day on a copy first (step D36).
- Before the deploy: move the key directory to a durable place (A9), set the endpoint secret (A8) and the mail setting (B16), and copy the database.
- Give every person an active membership with the right role. A role now decides what somebody reads and writes (steps D13, D56, E1 and F1).
- Give the API keys scopes, and make those again that have none (step F3).
- An app that already runs a later tree than `v0.1.0` does the steps it has not done yet, D98 and D99 among them: without the migrations of the newest schema version an app that uses the framework's suites does not start.

**Versions.** Schema version 10. Tested with Ash 3.43.0, AshPostgres 2.16.1, Spark 2.7.12, Ecto 3.15.0 and Oban 2.23.0, on Elixir 1.20.4 and OTP 29.1.1, with Postgres and pgvector.

The entries that follow say it in detail, the newest first. Those from "Security: identity authorization" down to "Generators, docs and agent experience" are grouped by theme.

### Changed: Ash 3.43.0

Every lock file has `ash` 3.43.0, `ash_postgres` 2.16.1, `ash_sql` 0.9.3, `ash_json_api` 1.9.0 and `spark` 2.7.12. Samen asks for `ash ~> 3.43`, `ash_postgres ~> 2.16 and >= 2.16.1` and, in an app with an API,
`ash_json_api ~> 1.9`: the versions below have published advisories. An app sets its own requirements to the same ranges and moves its lock (step A6 of the guide).

Ash 3.43 encrypts the page cursors of the JSON:API with the secret in `:keyset_signing_secret`; a cursor made before the update is still accepted. The check that a cursor holds only values stored in clear
(`Samen.Api.CursorGuard`) and `Samen.MaskingCase.refute_token_in_cursors!/1` read the encrypted form too, and a cursor that names its record. A test of an app that compares two reads of a record with `==` compares
the fields instead: a read puts the cursor in the record's metadata, and an encrypted one differs each time.

### Fixed: a sequence that an admin closed takes nobody from a page that is still open

`Outreach.Sequence`'s `:enroll_person` reads the sequence as it is stored now. A page that was opened before the admin closed the sequence answers with
"an admin has not opened this sequence" and starts no run.

### Added: the languages an app offers, and a check on text that no language can change

- `config :samen_core, Samen.Languages, default: "en", offered: ["en"]` names the languages of an app. `Samen.Languages.resolve/1` picks the first one the app offers from what is known of a
  person, or from the languages of a browser. A mistake in the configuration stops the boot. With one language offered nothing changes on the screen.
- A text of the framework is written with Gettext: `use Gettext, backend: Samen.Web.Gettext` in a page, `Samen.Gettext` in samen_core. An app says it in its own words, in English or another language, from
  files of its own (`words:`), and keeps the framework as it is (`Samen.Languages.Backend`).
- The pseudo-language `en_XA` shows each text of Gettext in brackets, for development and tests. samen_core refuses to start with it in production.
- `mix samen.verify.text` fails when a page or a mail gets a new text outside Gettext. The texts there are now are counted per file in `priv/text_baseline.tsv`, and the counts only go down. An app that begins with the check
  runs it with `--write-baseline` once.
- `mix samen.text.wrap` puts the plain texts of templates into Gettext and names what needs a person: sentences with a value or a tag in them.
- samen_core and samen_web require Gettext 1.1 (`~> 1.1`). An app that names Gettext in its own `mix.exs` allows that version.

### Changed: a hold on files is a function, checked before an erasure begins

- The `hold?:` of a file erasure spec (`config :samen_core, :file_erasure_specs`) is absent or a function of one argument. A file is kept when it
  answers anything but `false` or `nil`, such as `true` or the date until which the file is held. When it raises for a file, that file is kept and the report counts it as an error.
  An app with anything else under it does not start, and `Samen.Erasure.shred/2` answers `{:error, {:file_hold_invalid, specs}}` before the key is destroyed or a file
  is deleted. `/settings/privacy` says why such a request was not done.
- The specs that `Samen.Erasure.install_default_specs/1` derives at the start are added to those the app registered. The app's own entry for a resource and field stays,
  with its hold and its storage.
- **Upgrade:** for an app with a `hold?:` of its own, `rg -n 'hold\?' config lib`: give each a function of the row.

### Added: 37 more modules on the mutation watch-list

- The watch-list now has the steps 4 and 5 of the framework schema and the join of two suites, the rules about roles and the list that states them, the checks of a
  subject, an owner and an entry by hand, the arms of an erasure, the emails of a sequence, the notices of a workflow, the service level of a ticket, the shapes of
  protected values in text, the wrappers of the key store and the cost of a model call. Every mutant of each is killed by its owning tests; one has a row in the ledger,
  with its proof.
- 14 sabotages (4591 to 4599 and 4900 to 4904) hold the new tests.

### Changed: a sequence takes contacts while it is active, and a conversation is closed on its page

- A contact is enrolled in an active sequence only. The action refuses a draft or an archived one with a sentence, and `/crm/sequences` offers the active ones.
- A sequence that is archived sends no more emails. Its enrollments pause at the step they have reached, and the page shows "Paused (sequence archived)". When the
  sequence is active again, a person resumes them.
- The page of a conversation has a button that closes it, after a confirm, and one that reopens it, both for members. Each change of the status is a record in the audit
  chain, and the other pages that show the conversation learn of it.
- Upgrade: step D65 of `docs/upgrade/from-v0.1.0.md`.

### Added: an address that unsubscribed gets no more emails, whichever record holds it

- Somebody who unsubscribes stops the address in that organization: no campaign, sequence or workflow writes to it, also when a second subscriber or a contact has it. So do a complaint and a bounce
  the mail provider calls permanent; any other bounce stops the one record. The list (`dlv_stopped_address`, `Samen.Delivery.StoppedAddress`) holds a keyed fingerprint and never the address.
- When the address cannot be read at that moment, the person is unsubscribed all the same. The operator's page Deliverability counts who is not finished, a job tries again, and its failures show
  among those of the other jobs.
- An address is written to again after `Samen.Delivery.StoppedAddress.opted_in/3`, which an app calls after a new, confirmed permission, after an operator lifts the suppression of the person, and after the person
  is erased. An import, an edit or a new record does not lift it.
- An app with Marketing or Outreach needs version 9 of the `samen` schema and runs `Samen.Delivery.StoppedAddress.backfill/0` once (upgrade step D98).
- `Samen.Delivery.ProviderEvent` has `bounce`, `:hard` or `:soft`, which the adapters for Postmark, Resend and Amazon SES set. A stored event of a mail provider keeps the provider's id of the email for
  every adapter, so an event is matched to its email whatever the adapter's redaction removes.

### Added: tokens written to the prompt cache are priced at their own rate

- A recorded model call says how many of its input tokens were written to the provider's prompt cache (`cache_write_input_tokens`), when the provider reports it; the adapter for Anthropic does. A price
  entry may have a rate for them (`cache_write:`), and an entry without one prices them as input. The most an eval may cost takes the dearer of the two rates.
- A call from before the column stays empty and is priced as input. The operator's page of what the AI calls cost says how many such calls it has when the price has the rate.
- An app with `Samen.AI.Domain` needs version 9 of the `samen` schema (upgrade step D98).

### Added: indexes for an app with much data

- Thirteen indexes that the pages, the scans and the jobs of the framework read by, on the tables of Crm, Billing, Support, Marketing, Analytics and Automation: the contacts
  and deals of a company, a stage of the pipeline, the leads, what is past due, the conversations of a ticket and their newest messages, what happened to an email, when an
  organisation was last active, and the runs that may be lost. They are version 10 of the framework's schema (`Samen.Schema.V10`).
- The migration builds them on tables of up to a million rows (`config :samen_core, :schema_index_row_limit`). For a larger table it changes nothing and prints the
  `CREATE INDEX CONCURRENTLY` to run first, while the app runs; `mix samen.schema.status` prints the same for every index that is missing.
- **Upgrade:** step D99 of `docs/upgrade/from-v0.1.0.md`. An app that lists one of these suites does not start before its migration ran. The step says what each index costs.

### Changed: money in cents is stored as `BIGINT`

- The columns in cents of Billing and of the monthly revenue, the metered quantities and their limits, and the milliseconds of a workflow run are `BIGINT`. An `INTEGER` ends at 21.4 million
  dollars in cents. The migration to version 10 of the framework's schema changes them; it refuses a table with more than a million rows and prints the `ALTER TABLE` for a quiet hour.
- `mix samen.verify.catalog_parity`, a step of the gate of every app, names a column whose name ends in `_cents` and that is smaller than `BIGINT`, with the statement for a migration.
- **Upgrade:** step D99, and its point 5 for money in tables of your own.

### Fixed: the operator's pages for an unknown handle of the fleet say so

- The three pages `…/resolve` of the operator plane that open an account by its handle in the fleet say "Unknown fleet handle" for one this deployment does not know, and link the accounts. They
  need no flash in the pipeline of the app.

### Changed: the operator's pages read a page and count in the database

- The numbers above the accounts come from one SQL statement that groups the book by what the health score depends on. They are those of the accounts one by one, and as
  exact and as fresh as before.
- A page of the accounts reads the customers, subscriptions, invoices, tickets and contacts of the accounts on it. The page of an account reads that account, shows its newest
  200 tickets, invoices and movements, and says when there are older ones. The desk reads the people and the answers of its own tickets.
- Platform billing shows its subscriptions and its invoices as two lists with pages, the newest first, 50 at a time. Its header covers the whole book.
- **Upgrade:** for code of your own that calls these reads. `Samen.Web.Operator.Reads.platform_billing/2` returns numbers; the lists are `billing_subscriptions_page/3` and
  `billing_invoices_page/3`. `account_detail/4` has `more:`.

### Changed: a page and a job do the same work when an organisation is large

- Boards, calendars, charts and the list of campaigns count all their groups in one SQL statement, and an empty column or day costs no read. `Samen.Web.Reads.Grouped`
  adds up money of one currency as a `%Money{}` with `{:money, field}`.
- The workspace switcher lists the first 50 workspaces by name, and says where to find another when there are more. A page reads the names it shows: the function an app names
  as `org_directory:` is called with one more argument, a list of options (`limit:` or `ids:`), when it takes one. `Samen.Identity.AccountRef.asked/2` puts them into a query.
- The scan of the ticket deadlines (`Samen.Scopes.Support.SlaBreachWorker`) takes the 500 tickets that are due the longest and queues the next 500 at once
  (`config :samen_core, :support_sla_batch`).
- The operator's list of webhook envelopes reads the newest of each state by the index, and its header counts all that are dead (`Samen.Webhook.Event.count_dead/1`).
- Driftwood keeps the totals in cents of its summaries as `BIGINT`.
- `scripts/scale_report.sh` fills a scratch database with one large organisation, 200 small ones and 2,000 accounts, opens every page and runs every scan and job once, and
  prints for each the time, the statements and the rows read.
- **Upgrade:** point 4 of step D99, for a function named as `org_directory:`.

### Fixed: a page answers about all rows, not about the first ones it read

- Dunning, the health of a customer, the plans, the campaigns, the sequences and the operator's revenue count and add up in SQL, over every row the reader may see
  (`Samen.Web.Reads.Grouped`: one `GROUP BY` statement with the policies of the reader). Dunning lists the 200 customers who are longest behind and says when there
  are more; its header covers all.
- The names beside a row, such as the customer of an invoice, the plan of a subscription, the agent of a message or the owner of a deal, are read for the rows on the
  page (`Samen.Web.Reads.by_ids!/3`).
- A search or a filter on the load board of Driftwood and on the pets of an owner in PawChart is part of the query.
- "Answered by" on the list of tickets is the first agent who answered.
- A form that offers customers, subscriptions, companies or granted entitlements says when there are more than it lists.
- **Upgrade:** for code of your own that calls the reads of the pages. `Samen.Web.Billing.Reads.prices_by_plan/3`, `Samen.Web.Support.Reads.agents_by_id/3` and
  `Samen.Web.CRM.SequencesReads.step_sends_by_enrollment/3` take the ids they are asked about. `Samen.Web.Tags.names_by_subject/4` replaces
  `names_by_subject_key/4`, and `Samen.Web.Billing.Dunning.metrics_from_rows` is gone.

### Changed: what a form did is said by the form

- After a plain form post, the pages of records, reveal approvals, members, privacy and the password say what happened when the address carries the code together
  with a signature of the controller, which holds for a minute, that page and that organisation. A code alone says nothing. A test of an app that opens such a page
  with `?status=` follows the redirect instead.
- pawchart counts its table of animals by species every ten minutes (`PawChart.Jobs.AggregateWorker`), by a fixed list of species.

### Changed: a field nothing fills is not offered

- A mailbox that the provider cannot reach has the status `error` and the reason in `last_error`, and the Mailbox page says it. The next sync that reaches it sets
  `connected` again. The caller of `Samen.Mailbox.sync/2` gets the error as before.
- `online_at` of a chat participant, `custom` of an email of a sequence and `idempotency_key` of a campaign email are filled by nothing. They are no longer public
  fields: no action takes them, no page or form shows them, and the catalogue a model reads leaves them out. The columns stay. Upgrade step D94 is for an app that passes one.
- `field(:name, unused: true)` in the `meaning` section says the same of a field of an app. It is refused for a public field.

### Changed: what a service level and a segment show is measured

- The page of a ticket shows after how many minutes its first answer came, beside the target of its service level (`first_response_minutes`). The first answer is the
  first message of an agent, in any conversation of the ticket, that is not a note.
- The deadline of a ticket follows its service level: when the ticket gets another level, and when `resolve_minutes` of the level changes. A deadline that somebody
  set, one that was missed, and that of a resolved or closed ticket stay.
- The number of subscribers beside a segment is counted when the page is read, by the rule a send uses. `subscriber_count` of a segment is no longer a public field:
  an action does not accept it, and an app that wrote it drops it from its call. The column stays.

### Added: Automation, Chat and Cms as domains of the framework

- An app may list `Samen.Scopes.Automation`, `.Chat` and `.Cms` instead of mounting them under its own names. Its tables, their names and their rows stay
  (`adopted_from:` and `prefixes:`, ADR-058), and the release before runs on them. The next version of the framework's schema takes them over and builds the
  lookup indexes they lack. Mounting the scopes with `use` works as before.
- The engine of the workflows finds the resources of the listed suite by itself: `workflow_module:`, `run_module:`, `transition_module:`, `reminder_module:` and
  `escalation_module:` are for an app with a mount of its own. The scans of an adopted suite keep the names of the app's own workers in the queue, so either release
  runs what the other queued.
- The resources of Chat are part of `samen_core`; the pages, the search and the cards stay in `samen_web`.
- `mix samen.gen.scope --workflows` lists `Samen.Scopes.Automation` in the app's config and writes a migration that calls `Samen.Schema.up/2`: the app gets no module
  and no prefixes of its own for the workflows. A table whose name the app gave to a resource of its own gets another one.
- The history of a page, a post and a block goes with the suite, under names of its own in the map (`page_version`, `post_version`, `block_version`).
- The editor of a workflow, the page of a run, the page of a conversation and an article of the knowledge base show the operator's own fields
  (`Samen.OperatorFields`), masked per plane. The editor and the forms for a conversation and an article have inputs for those the organisation fills in.
- `Samen.OperatorFields` takes no vaulted field on a resource that is written with an upsert, such as the run of a workflow, and says so when the app compiles.
- A versioned record that a page read, with its protected fields resolved, can be updated as it is: the version holds the tokens.
- **Upgrade:** nothing to do for an app that keeps its mounts. Step D92 of `docs/upgrade/from-v0.1.0.md` moves them, and step D93 adds a suite to an app that has
  none of it.

### Fixed: a lead whose addresses have no label converts

- `convert` on a lead reads an email address or a phone number that was stored as text alone, `["ada@example.com"]`, as an entry without a label. The contact gets it
  in the form with a label, beside the others.

### Added: `mix samen.upgrade` lists the steps of an upgrade for the app it runs in

- `mix samen.upgrade --to vX.Y.Z` shows what taking a release changes in `mix.exs`, and with `--apply` writes the tag. An app older than 0.9.0 is told to take
  0.9.0 before 1.0.0.
- `mix samen.upgrade --from vX.Y.Z`, with the new release in the app, lists the steps of the upgrade guide that are about this app, each with the line of the app it is
  there for, and apart from them the steps of which a person does a part on the running deployment. It names the abbrevs the framework has too, and
  the migrations of the framework's tables that are missing; with `--apply` it writes those.
- With `--app <directory>` it runs in a checkout of the new release on an app that does not have the command, such as one built on `v0.1.0`, and reads its files only.
- It connects to no database, asks no git remote and commits nothing (ADR-062 section 5, `docs/upgrade/README.md`).
- Every step of an upgrade guide says for which app it is, in a line `<!-- applies: … -->`, and `scripts/docs_check` refuses a step without one.

### Added: Crm, SalesOps, Marketing, Outreach and Mailbox as domains of the framework

- An app may list `Samen.Scopes.Crm`, `.SalesOps`, `.Marketing`, `.Outreach` and `.Mailbox` instead of mounting them under its own names. Its tables, their names
  and their rows stay (`adopted_from:` and `prefixes:`, ADR-058), and the release before runs on them. The next version of the framework's schema takes them over and
  builds the lookup indexes they lack. Mounting the scopes with `use` works as before.
- A suite whose rows refer to another suite says so (`linked:` of `Samen.Suite`): SalesOps and Outreach refer to contacts of Crm. An app that lists the first
  without the second does not start, and the migration refuses; both name the suite to add.
- A job in the queue and an unsubscribe link carry the name the app's own mount had for as long as the suite is adopted, so either release reads what the other wrote.
- The page of a contact and the page of a campaign show the operator's own fields (`Samen.OperatorFields`), masked per plane, and the forms for a contact, a
  campaign and a segment have inputs for those the organisation fills in.
- The health of a customer on a CRM page finds the app's Billing and Support by the same rule as every other scope (`Samen.Suite.Names.sibling/3`).
- **Upgrade:** nothing to do for an app that keeps its mounts. Step D91 of `docs/upgrade/from-v0.1.0.md` moves them.

### Added: Work, Calendar, Docs, Tags, Locations, Analytics and Views as domains of the framework

- An app may list `Samen.Scopes.Work`, `.Calendar`, `.Docs`, `.Tags`, `.Locations`, `.Analytics` and `.Views` instead of mounting them under its own names. Its
  tables, their names and their rows stay (`adopted_from:` and `prefixes:`, ADR-058), and the release before runs on them. The next version of the framework's schema
  takes them over and builds the lookup indexes they lack. Mounting the scopes with `use` works as before.
- One scope finds another in one way (`Samen.Suite.Names.sibling/3`): the tasks on a CRM page, the record a tag goes on, the membership of a record's
  owner. It is the app's own module, the suite the app moved it into, or the suite a new app lists.
- An app that lists a suite and still mounts the scope under its former name does not start; the message names the module.
- `Samen.Analytics` writes to the listed suite's ledger when the config names no `product_event_resource`.
- The page of a task shows the operator's own fields (`Samen.OperatorFields`), masked per plane, and the forms for a new task and a new project have
  inputs for those the organisation fills in.
- `mix samen.gen.operator_fields` gives the migration of a later declaration a name of its own (`operator_fields_2`), as Ecto wants it.
- **Upgrade:** nothing to do for an app that keeps its mounts. Step D90 of `docs/upgrade/from-v0.1.0.md` moves them.

### Added: an app takes a release of Samen by its git tag

- An app can name a release by its git tag (ADR-062 section 5). It then lives anywhere, `mix.lock` records the commit, and its image is built from the app alone.
  `mix samen.gen.app --tag vX.Y.Z` writes such an app, `--repo` names a fork or a mirror. The first such release is `v0.9.0`; without `--tag` an app names Samen by path, as before.
- All packages of a release have one version number.
- The packages take Ash, AshPostgres, Spark, Ecto SQL, Postgrex, Oban and StreamData in a range from the tested version on, not in one exact version, so an app can
  take a security fix without a release of Samen. The lock files keep the tested versions. New apps have the same ranges.
- `scripts/vendor_report <copy>` lists what an app added to, changed in or took out of its own copy of Samen.
- `scripts/release_check X.Y.Z` says whether a commit is ready to be tagged as a release. It makes no tag.
- **Upgrade:** steps D86 (Samen by its git tag, when you want it) and D87 (the image). The database does not change.

### Added: a suite can be switched off

- `config :samen_core, Samen.Suites, off: [:billing, :chat]` switches suites of the framework off for the whole app (ADR-059). Without the line nothing changes. The app reads it at
  its start, and does not start with an unknown id, a suite that another one needs, or one it still mounts in a module of its own.
- Every authorized call to a resource of such a suite is refused, its scans are not scheduled, and a job of a scan that was waiting ends without doing anything. Tables, rows, export,
  erasure and retention stay as they are, and an export names the suite. The operator organisation goes on with its own Billing and Support.
- A page that shows something of another suite, such as the tasks of a contact, has no such section while that suite is off (`Samen.Suite.Names.sibling/3`).
- `mix samen.suites` lists the suites; `--plan off <id>` says what would stop and changes nothing.
- The pages of such a suite answer 404, signed in or not, and menus, the home page, the AI and operator menus, the search, CSV files, the calendar feed and the links in chats leave it out. A page of an app follows
  with `on_mount {Samen.Web.SuiteGate, :crm}` or `plug Samen.Web.SuiteGate, :crm`.
- The API answers 404 for its paths and its published description leaves them out, with one plug in the app's endpoint (`Samen.Api.SuiteGate`), which a new app has. A new API key cannot name its scopes; an old one keeps them.
- No work goes out for it: a campaign that is being sent stops and a person continues it later; a single marketing email ends as failed with the reason `suite_off`; an email of a sequence waits for the next scan;
  mailboxes are not read; a message or a chat that comes in makes no ticket; the AI helpers of CRM and Support call no provider, and approving a drafted reply sends nothing. Unsubscribe links, bounces, usage and what an
  organisation pays the app's company go on.
- Automation holds the runs that are under way until a person lets them go on, and an event or a schedule starts none. A workflow waits at an email step while Outreach is off. An action of a suite that is off is not offered, and a
  step that has it fails with `suite_off`. Agents, MCP clients and the catalogue a model reads do without its tools and tables. An action of an app says whose it is with `suite/0`.
- `mix samen.verify.suite_gates` fails on a page, an API path, a resource, a job or an action of a suite that does not ask whether the suite is on. It runs in the gates of the example apps and of a new app.
- A new app starts with `config :samen_core, Samen.Suites, off: [:billing]`: the pages for an organisation that bills its own customers are in its router and answer 404 until the word is taken out. `mix samen.gen.app --modules billing` starts with
  them. `/plan` and the operator's console do not need it.
- `Samen.Automation.trigger_manual/2`, `Samen.Automation.Escalate.open/2`, `Samen.Automation.Remind.schedule/2` and `Samen.Automation.Health` answer `{:error, :suite_off}` while Automation is off.
- **Upgrade:** step D95 of the upgrade guide adds the plug to an API endpoint, step D96 switches a suite off and on, and step D97 lets the app's own pages, jobs and tools follow.

### Fixed: an operator's page of a module without organisations

- `samen_chat_routes(:chat, MyApp.Chat, plane: :operator, …)` has no organisations of its own to list. It lists those of the `org_directory:` label of the mount, and without the label none; it no longer tries to
  read them and reports a failure. Driftwood names its directory on `/operator/desk-chat`.

### Added: what a version of Samen promises

- `docs/compatibility.md` says what keeps working within 1.x and what does not. Nothing is promised before 1.0 is released.
- Each package has a list of the names the promise covers, `priv/samen/public_surface.txt`: modules, functions, route macros, callbacks, Mix tasks and options, config keys, the resource DSL, tables, columns, suites and abbrevs. It is open until 1.0 freezes it; then the package's tests refuse a release that drops one (ADR-062).
- 356 modules no app calls are internal (`@moduledoc false`) and not in the list: pages and controllers behind the route macros, jobs, changes and checks
  the framework's own resources use, transformers and verifiers. They work as before. What a guide, a generator, a host app or an adapter uses stays public.

### Changed: each app keeps its abbrevs in a file of its own

- `config :samen_core, :abbrev_registry` names the file, `priv/abbrev_registry.json` of the app. The build, `mix samen.abbrev.reserve` and the generators use it, and two apps may have the same abbrev (ADR-062). An app without the line reads the framework's file as before and is told so once in a build; from version 1.0 on its build stops.
- `mix samen.abbrev.extract --from <registry> --owner MyApp` writes the file, with every row of the app and no other. It refuses before it writes when a row has a prefix of the framework's own tables.
- `mix samen.verify.prefixes` compares the file with the tables of the database. A table without a resource, such as a rollup of the app's own, needs a row too.
- A suite's `prefixes:` works without `adopted_from:`: it gives a resource of the framework another abbrev where the app has the default one for a table of its own.
- `mix samen.abbrev.reserve` takes `--app-dir`, needs no `--host` for an app's own file, and writes nothing below `deps/`.
- A table of the app with a prefix of the framework gets another abbrev: `--leave-out` leaves its row out, and step D85 has the migration.
- `mix samen.gen.app` writes the file of the new app and its config line, and nothing outside the new app. `--no-reserve-abbrevs` writes the file without a row.
- No environment variable moves a registry. The generator probes of this repository write only into the app they generate.
- **Upgrade:** step D85 of the upgrade guide, done as step A4. The database changes only for such a table.

### Changed: a new app has no Billing, Support or operator module of its own

- `mix samen.gen.app` lists `Samen.Scopes.Billing` and `Samen.Scopes.Support` beside the framework's other domains, and the router names the framework's domains. `lib/<app>/billing.ex`, `lib/<app>/operator.ex` and their migrations are gone; an app reserves two abbrevs, its aggregate's and its resource's.
- What the app's own company sells and answers for is in the rows of the operator organisation. The pages with which an organisation bills its own customers are off, and `--modules billing` or one line in the router turns them on.
- The health panel of a CRM page finds the framework's Billing and Support in an app that has no module of its own for them.
- An app generated earlier does not change.

### Added: what the scopes of API keys open is listed

- `mix samen.api_keys.reach`, and `Samen.Scope.ApiKeyReach.command/1` on a release, list the live API keys whose scopes name the second former domain of Billing or Support, or nothing the app publishes, with
  what each scope opens. A key is named by its id and its organisation. Nothing is changed: every key keeps its scopes.
- `mix samen.gen.api_key_digest_unique` and `mix samen.gen.csat_token_digest_unique` leave out the tables of the framework's Identity and Support, whose schema has the unique index, and say there is nothing to do when no other is left.
- The rehearsal of the upgrade guide makes Billing and Support one in both of its apps, on a day of its own, with the way back and forward again.
- **Upgrade:** step D83 of the upgrade guide, after step D82.

### Added: Support as a domain of the framework, and once in an app

- `Samen.Scopes.Support` is a suite (ADR-058): an app lists it in the place of its own mount and keeps its tables, their names and their rows. Version 5 of the framework's schema takes them over.
- An app that had a second desk for its operator has one set of tables afterwards, and the operator's desk is in it as the rows of the operator organisation. It is done with the app stopped, and `down`
  gives the operator its own tables again, with what was written since. The router goes on naming the former namespaces.
- `Samen.Scopes.Support.SlaBreachWorker` finds the ticket table of the suite without config, and one run looks at the tickets of every organisation and of the operator.
- `Samen.ObjectKey.same/1` gives every key under which rows about a record may be filed. Tags are found and taken off by all of them, so those of the operator's tickets stay with their ticket.
- The app consolidates the listeners of the archive signals, those of the framework's tickets with its own; samen_core and samen_web build none.
- driftwood and pawchart have Support once, demo uses the framework's on the tables it had.
- **Upgrade:** a choice; mounts of an app's own go on working. Steps D81 and D82 of the upgrade guide, together with Billing or after it.

### Added: Billing as a domain of the framework, and once in an app

- `Samen.Scopes.Billing` is a suite (ADR-058): an app lists it in the place of its own mount and keeps its tables, their names and their rows. Version 4 of the framework's schema takes them over.
- An app that had Billing a second time for its operator has it once afterwards. The operator's rows move into the organisations' tables as rows of the operator organisation, with the app
  stopped; `down` gives the operator its own tables again, with what was written since. The router and the platform map go on naming the former namespaces.
- In the framework's Billing, a customer of the operator says in the column `account_org_id` which organisation it stands for. The column is set by the billing engines and by
  `Samen.Billing.Platform.stand_for/3`, never by an organisation. A mount of the app's own keeps the custom field `tenant_org_id`.
- driftwood and pawchart have Billing once, demo uses the framework's on the tables it had.
- **Upgrade:** a choice; mounts of an app's own go on working. Steps D81 and D82 of the upgrade guide.

### Changed: what an organisation pays the app's own company is one row, the operator's

- `mix samen.billing.platform_rows`, and `Samen.Billing.PlatformRows.command/3` on a release, find the subscriptions an organisation has with the
  app's own company that are stored among the organisation's own billing rows, or in both places, and move them to the operator's book. Without
  `--apply` it lists them and changes nothing; `--apply` needs the number it listed.
- The organisation may use afterwards what it could before, with the same end or a later one. Its own row stays for the usage and the invoices that refer to
  it, inactive and without the provider's reference. The usage events of the running period count for the operator's row. What it sells its own customers is not touched. One audit event for each: `billing_platform_row`.
- `Samen.Billing.Quota.within_limit?/4` takes `platform:` for a limit an organisation bought from the app's own company. The usage it counts stays the
  organisation's.
- `Samen.Billing.Platform.tenant_of/1` is the one reader of which organisation an operator's customer stands for, and `stand_for/3` the one writer.
- **Upgrade:** `Samen.Scopes.Billing.Entitlement` is `Samen.Billing.Entitlements`, with the same functions. Step D80 of the upgrade guide.

### Added: the two table sets of a suite become one

- `Samen.Schema.SuiteMerge` moves the rows of a second table set of a suite, the operator's, into the first, in one transaction with the app stopped. The names
  map of a suite takes `merged_from:` and `merged_prefixes:` for it.
- Each copied row keeps its id, so its protected values stay readable and one erasure still removes them, and is compared with its original. Columns, custom
  fields and foreign keys of the app's own come along.
- It is refused, with the list and with nothing changed, when a row could not be told apart afterwards: a row of another organisation in the operator's set, a row of
  the operator organisation in the other, an id or a unique value both have. The dry run of `mix samen.schema.status` says so before.
- `down` makes the second set again, with its indexes, triggers and privileges, and with every row the operator organisation has by then.

### Added: evals of an app's AI features

- `mix samen.ai.eval priv/ai_evals/triage.json` sends the cases of a dataset through an AI feature of the app, scores the answers and ends with status 1 under the bar of the dataset (ADR-063). A feature is one of the six verbs, an agent, or a module the app lists.
- The answers come from a file that an earlier live run recorded, so CI needs no key and sends nothing. An answer is found by a digest of what was sent and the model: after a changed prompt or model there is none until it is recorded again. A case without a score makes the run incomplete, which is never a pass.
- `--live` prints what the run may cost and sends nothing; with `--max-cost` it asks the provider of the app and stops before a call that could pass the amount. `--record` stores the answers.
- `--model` and `--prompt NAME@VERSION` run the same cases with another model or prompt. The result names dataset, prompt and model with their versions, and `mix samen.ai.eval.compare` says which cases got worse or better and what it cost.
- `Samen.AI.EvalDataset` keeps datasets in the organization, as versions that are never edited. A dataset that looks like it holds personal data is refused, in a file as in the table.
- In an eval the masks hold as in production, a reveal grant does not count, and an agent can use only tools that are on the surface `:ci_eval` too.
- Upgrading an app: step D63 of `docs/upgrade/from-v0.1.0.md`.

### Added: a contact is found by name in the form that enrolls them

- `/crm/sequences` has a search by name or email address above "Enroll contact", and the contact is chosen from what it finds: at most 20, of the organization, without archived ones. The search runs when the person asks. Names are encrypted, so it opens a bounded number of contacts a time and offers to look further.
- `Samen.Web.CRM.Reads.find_contacts_result/4` is that search. An operator gets masked names and finds nobody by them.

### Changed: an app's own records ask for a role, and a closed conversation takes no messages

- The own tables of demo, driftwood and pawchart ask for the roles the framework's tables ask for: a viewer reads, a member writes, and a reveal needs a
  member with a grant. Organizations and memberships of demo are written by an admin. `mix samen.gen.app`, `mix samen.gen.resource` and
  `mix samen.gen.field` write the same rules.
- `mix samen.verify.resources` names each action of an app's own tables that a lower role, or an actor without one, may run. It prints them; with
  `--role-floors` it fails on them, and the gate of a new app passes the flag. An action that is open on purpose says why:
  `samen do open_writes(...) end` or `open_reads(...)`.
- The policy of a reveal action may ask for a role (`forbid_unless {Samen.Policy.RoleAtLeast, role: :member}`) before `authorize_if actor_present()`.
- A closed conversation takes no messages until its status is `:open` again. The page says so in place of the composer.
- The tables of Outreach are described in the catalog, so no scope an app can mount has an undescribed table.
- driftwood counts its cross-tenant tables every ten minutes.
- Upgrade: step D64 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the catalog describes every table of the reference apps, and the check is strict

- Chat, the recorded visits, the mailbox scope, the rows of custom objects and the own tables of demo, driftwood and pawchart have descriptions
  now. They say, for example, whose real names support sees in a conversation, which dates stop a dispatch, how a settlement is worked out, and when a
  number of the operator's dashboards is withheld.
- demo, driftwood and pawchart have no `catalog_meaning.baseline` any more: `mix samen.verify.catalog_meaning` fails on every table or field
  without a description. A new app starts the same way, and `mix samen.gen.app` stops when something in it is not described.
- `mix samen.verify.catalog_meaning --shrink` removes the file when no entry is left, and `--init` writes none when there is nothing to list. The ratchet test
  refuses a file that comes back.
- Upgrade: step D70 of `docs/upgrade/from-v0.1.0.md`.
### Changed: the allocator gives an app no name of the framework

- `mix samen.abbrev.reserve` and the generators refuse an app three kinds of abbrev: a prefix of the framework's own tables (`aud`, `tnt` and 32 others, now listed under `kernel` in `samen_core/priv/samen/reserved_abbrevs.json`), the default of a framework suite, and every abbrev that starts with `q`, which are kept for tables of later releases (ADR-062).
- An abbrev an app has in its registry stays its own. An app that carries its rows into a new tree states with `--carried-over` that its tables exist: step A4 of `docs/upgrade/from-v0.1.0.md`.

### Added: a sign-in for a user an organisation already has

- `mix <app>.account.connect <email> --org <slug-or-id>`, and `<App>.Release.account_connect([...])` on a packaged release, connect a sign-in to an
  existing user: the person signs in with the role, the history and the API keys that user has. Without `--apply` the command changes
  nothing and names the user it found.
- It goes on only when exactly one user of the organisation has the address in the profile, or `--user` names one. A user with a sign-in, one with
  no active membership and an erased one are refused, and so is an account nobody confirmed. An address with no account gets one with a generated
  password, or the one on standard input; a confirmed account keeps its password.
- No line the command prints holds the address. The audit row is `identity.auth.account_connected by=server_command` with the id of the user.
- An existing app takes the task and the release function with step B27 of the upgrade guide, which uses the command.
- `Samen.Schema.V03` takes the unique index of the API keys under either of its two names, so an app generated from 2026-11 on moves Identity (step
  D34) with no rename.

### Added: a workflow sends emails and waits for a reply, and sequences become workflows

- A step of the kind `email` sends one email to the contact the workflow is about, with a link to unsubscribe (ADR-061 §9). It has four ways out: it was sent, the contact had replied, the contact may not get it, and it is not known whether it arrived. An email of the last kind is never sent again by itself.
- A wait can end when the contact replies. The mailbox tells the run at once, and the run asks once more when its time is up.
- `mix samen.sequences.convert` makes a workflow of each stored sequence, owned by the longest-standing active owner of its organization. It is a dry run unless you pass `--apply`. Enrollments that are open are finished by the sequence; a contact enrolled from then on starts a run.
- An admin lets members enroll contacts in a workflow with emails, on the page of the workflow. "Enroll" on `/crm/sequences` then starts a run in the member's name, and the page of the run shows what became of each email.
- Jobs of these runs have a queue of their own, `automation_emails`. A workflow has at most 75 steps instead of 25.
- `:resume` of an enrollment takes a paused one only; one that was stopped stays stopped. Upgrading an app: step D62 of `docs/upgrade/from-v0.1.0.md`.

### Changed: an email of a sequence is sent at most once, to the contact's address, with a link to unsubscribe

- `Samen.Sequences.SendWorker` takes the email before it calls the provider and reads the enrollment, the replies and the suppression list again at that moment (ADR-014 §8). What the provider answers is stored together with the enrollment's next step.
- An email whose fate is not known, because the provider gave an error or the server stopped while it was being sent, is not sent again by itself. The enrollment waits, `/crm/sequences` shows the reason, and a member chooses: go on without it (`:go_on`), or send it again (`:send_again`).
- `use Samen.Scopes.Outreach` takes `contact:`, the resource of the people the emails go to. The address is read from the vault when the email is sent. A contact who is gone or has no address ends their enrollment, with the reason on the email.
- Each email carries a link to unsubscribe, in the text, in the HTML and in the headers. It puts the contact on the suppression list and ends their open enrollments. `samen_unsubscribe_routes` takes an Outreach domain as well as a Marketing one.
- An email that cannot go says why: `StepSend` has a `reason`. Upgrading an app: step D61 of `docs/upgrade/from-v0.1.0.md`.

### Added: a marketing email has a link to unsubscribe

- Every email of a campaign, and every single marketing email, carries a link of its own to unsubscribe: in the text, in the HTML, and in the headers `List-Unsubscribe` and `List-Unsubscribe-Post`, which mail programs show as a button (RFC 8058). `{{unsubscribe_url}}` in a template says where it stands; otherwise it is added at the end.
- `samen_unsubscribe_routes MyApp.Marketing` mounts the page. It needs no sign-in: the link is signed. Opening it asks and changes nothing; the button, or the mail program's request, sets the subscriber to unsubscribed, records the withdrawal in the consent ledger and adds an entry to the suppression list, all or nothing. The page never says who the person is.
- An email that cannot have the link does not leave: a campaign stops with the reason when the page, its address or a provider that carries headers is missing. Adapters say so with the capability `:headers`; `samen_postmark`, `samen_resend` and `samen_ses` have it.
- Upgrading an app: step D60 of `docs/upgrade/from-v0.1.0.md`.

### Changed: a template that is switched off is not sent, and a template's sender is used

- A campaign with a template that is switched off is refused at the start. Switched off while a campaign is being sent, it stops the campaign at its next step; what is queued stays, and the campaign goes on after the template is on again.
- `from_name` and `from_address` of a template are the sender of its emails when the address is the mail provider's own or is listed for the organization in `config :samen_core, Samen.Delivery.Senders`. With any other address nothing is sent and the campaign says why.
- The Resend and SES adapters send the HTML of an email beside its text. A send without a subject or a text body is `{:error, :no_content}`, as with Postmark: no recipient is looked up and nothing is mailed.

### Changed: a single marketing email is sent like one of a campaign

- `Samen.Scopes.Marketing.SendWorker` takes the row before it calls the provider (`Samen.Delivery.Claim`), reads the lists and the consent again at that moment, and sends an email at most once. A refused or failed email has its reason on the row and is not tried again; one without a configured provider is blocked and goes when there is one.
- `Samen.Web.Marketing.Reads.enqueue_send/3` writes the row and its job in one transaction, and answers `{:error, :not_queued}` without either when the job cannot be written.

### Added: a rehearsal of the upgrade

- `scripts/upgrade_rehearsal.sh` follows `docs/upgrade/from-v0.1.0.md` on an app that the generator of v0.1.0 makes and on an app of
  2026-12-23, both with rows in every table: every step that applies, the day of the upgrade, sign-in with a password and an API key of before,
  reveal, export, erase and the audit chain, the release before on the new database, the way back and forward again, and the managed key
  store in both directions. It prints how long each phase takes and whether the site was down in it. It runs every night.
- Step D36 of the guide is new: rehearse on a copy, the lines of the day in their order, which of them need the site down, and the way back.
- Step B27 is new: an app without sign-in mounts it, and the people it has keep their user, role and history when they get a password.
- The guide says in more places what an app of before needs: the abbrevs of the operator Identity (B3), the framework's scripts and fonts (B13), the
  database role in the config of the build (C11), the dry run on a release without Mix (C11), the order of a restore and the bind (D40), the settings routes (D45), and that overdue work is counted after the
  migrations (D51).

### Changed: an escalation in a workflow is a wait and a notice

- The `escalate` action of a workflow becomes steps (ADR-061 D37): the other actions at once, a wait until the deadline, and a notice to each person of its chain. The run shows until when it waits, and an admin can cancel it. Saving a list of actions stores these steps, and `mix samen.automation.convert --apply` gives them to stored workflows; its dry run lists each workflow with an escalation and says what changes. The list of actions stays as it is for the release before.
- While a run waits for a record, another start of the workflow for the same record is skipped. It no longer moves the deadline.
- The editor does not offer the kind, opens a stored escalation as its steps, and a save of steps refuses it.
- The notification of a `notify` action names the workflow and the step and links to the run. It holds no id. `notify` takes `channel: "email"` for people who asked for email, and the editor has a field for it.
- The notification preferences list "A workflow has a message for you" and "An escalation reached you".
- Escalations of support deadlines, dunning and chat are unchanged. An existing app: step D58 of `docs/upgrade/from-v0.1.0.md`.

### Added: `mix samen.gen.scope --workflows` gives an app workflows

- The command adds the framework's workflows (ADR-061) to an app that has none, new or old: the domain with its five resources, the config, one migration, the pages under `/automation` behind the app's sign-in gate, and a test in which a workflow runs to its decision and to its end. It writes about forty lines beside the tests, and nothing at all when something it needs is missing.
- `mix samen.gen.app` makes the same app as before, without workflows.
- `Samen.Automation.Migration.create_all/2` creates the five tables of the Automation scope with their indexes and catalog rows, and `drop_all/1` removes them.
- Driftwood's demo data has an example, "Credit check for a customer": an admin starts it on a company, an admin decides, and the run waits until the company is changed. Driftwood lists `Driftwood.Crm.Company` in `event_resources`.
- After a decision the focus goes to the answer, also when the decision is refused and the form stays.
- `mix samen.gen.scope` keeps the indentation of the closing bracket of the domain lists.
- An existing app that wants workflows: step D57 of `docs/upgrade/from-v0.1.0.md`.

### Changed: who may read the framework's own records

- Reading a record of the framework needs a role in the organisation (`Samen.Transformers.SuiteReadRights`). A viewer reads the business
  records: contacts, companies, tickets, tasks, invoices. The messages of a mailbox, a chat, the runs of an agent and a replay need at least
  the member role (`read_role(:member)` on the resource). A reveal action needs at least the member role next to its grant.
- The public read of a help article answers without a role, and the resource says why (`open_reads`). `samen_core/priv/suite_rights.txt` lists
  the role each read needs, next to the writes.
- The pages follow: the mailbox, the chat and the agent runs show a viewer which role they need (`Samen.Web.TenantActor.assign_actor/3` with
  `needs: :member`), and a contact or company page says that the emails are left out. The agent runs ask who acts on every load and
  before every decision.
- The tables of the fleet carry a marker of their own, `operator_plane: true`: they answer the operator plane only, for every action, and
  the list names them so.
- A send of a campaign and what happened to it are the engine's records. A person sends through `Samen.Scopes.Marketing.Sends.create/3`, which
  asks for at least the member role in the organisation of the send.
- The text of a published page or post (title, web address, summary and body) is changed by an admin; anybody who may edit goes on once it
  is unpublished. A new version of an AI prompt needs an admin.
- The owner of a calendar event is the person who writes or an active member of the organisation.
- What an app does: step D56 of `docs/upgrade/from-v0.1.0.md`.

- `scripts/sabotage.sh` goes on after a patch whose suite passes, whose named test does not flip or whose build is refused, once the tree
  is restored byte-exact. It ends as FAILED with one line that names all of them; `scripts/sabotage-lanes.sh` and the digest of `scripts/ci`
  show that line too. A failed patch counts as processed, not as passed. A patch that does not apply, or a tree that is not restored, ends
  the run at once.


### Added: a page to edit a workflow, step by step

- `samen_automation_routes` also serves `/automation/new` and `/automation/edit/:id` (ADR-061 §6). The page shows when a workflow starts, its conditions, and one card for each step: actions, a condition, a wait, or a decision by a role or a named member, with a second person and a time limit. Each card says where the workflow goes next. A workflow stored as a list of actions opens as one step. The list at `/automation` links to it.
- Nothing is stored before "Save". What a save is refused for stands at the step it belongs to, for all steps at once. A new workflow is stored as a draft, and an admin activates it in the list.
- When somebody else saved in the meantime, the page says what they changed, keeps what was typed, and offers to load the stored version or to save over it. Runs under way finish as the workflow was when they began; the page says how many there are.
- Two outcomes of a step may lead to the same step.
- The editor needs an admin, works with the keyboard alone, and moves the focus to the answer of each click. An existing app has nothing to change: the pages come with the route macro.

### Added: a save of a workflow says which version it started from

- The `:update` of a workflow takes the argument `based_on`, a digest of the fields an editor shows (`Samen.Automation.Definition.version/1`, ADR-061 §6). When somebody else saved the workflow in the meantime, the save is refused with an error on `:based_on` and writes nothing. A save without the argument works as before.
- A change of the steps is judged against the rights of the workflow's owner, like a change of its actions, its conditions or its trigger.
- `Samen.Web.Automation.Draft` and `Samen.Web.Automation.Problems` are the model of the workflow editor: they change only what somebody changed, never send the address of a webhook to the page again, and word each refusal at its step.

### Added: the pages of workflow runs, and "My decisions"

- `samen_automation_routes` also serves `/automation/runs`, `/automation/runs/:id` and `/automation/decisions` (ADR-061 §6). A member of the organisation sees the runs of the workflows they can read: where a run is, its record, what it did and its history. The list needs one index, `(org_id, inserted_at, id)` of the run table: step D53 of `docs/upgrade/from-v0.1.0.md`.
- "My decisions" lists the runs that wait for a decision the person can take. The page of the run has the form: a note, and a button for each choice. A page that is out of date changes nothing and says who decided.
- The people who can decide get an in-app notification of the type `workflow_decision`. It holds no title and nothing of the record; the inbox links it to the run.
- An admin cancels a run or all open runs of a workflow, and lets held runs go on. On the page of a company, a contact or a record they start a workflow on that record.
- The operator plane sees notes, names and records masked, and has no buttons.
- `Samen.Automation.Decide.question/2` answers what a person can decide in a run now, for an app that builds a page of its own.

### Changed: a new app uses the framework's Identity, Primitives and Approvals

- `mix samen.gen.app` lists `Samen.Scopes.Identity`, `Samen.Scopes.Primitives` and `Samen.Scopes.Approvals` in the config, and one
  migration that calls the framework creates their tables (ADR-058). The app has no module, no abbrev and no migration of its own for
  them. The default app is 675 lines shorter, a headless one 124.
- `<App>.Operator` holds what the company sells and answers for, Billing and Support, and the router names it for every page. A name it
  has no resource for means the framework's resource (`Samen.Suite.Names.resource/2`).
- A generated web app names its memberships in the config (`Samen.Identity.ActiveMember`), so what acts for a person
  later, such as a workflow for its owner, reads that person's rights without another setting.
- `mix samen.gen.resource`, `mix samen.gen.field` and `mix samen.gen.agent` name the Identity the app has, the framework's or its own.
- The page of erasures in the settings names the person who asked, also when the app's people are in the framework's Identity.
- An existing app changes nothing: step D35 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the mutation gate passes only when every planned mutant has a verdict

- `scripts/mutate.sh` ends as FAILED on SIGINT (exit 130) and SIGTERM (exit 143), stops its test process and restores the target. A work
  directory, app or target that is gone fails the run. A test process ended by a signal is "no verdict" and fails the run at its end.
  `ALL PASSED` needs killed, ledger-exempt and build-refused mutants to add up to the planned number (ADR-049, contract 6).

### Changed: a sabotage run names every patch that fails

- `scripts/sabotage.sh` goes on after a patch whose suite passes, whose named test does not flip or whose build is refused, once the tree
  is restored byte-exact. It ends as FAILED with one line that names all of them; `scripts/sabotage-lanes.sh` and the digest of `scripts/ci`
  show that line too. A failed patch counts as processed, not as passed. A patch that does not apply, or a tree that is not restored, ends
  the run at once.



### Added: a campaign is sent in the background

- An admin starts a campaign on its page and can leave. A job on the new queue `:campaigns` queues one email for each subscriber of the
  segment and sends them, a batch at a time. The state of the campaign, its audit event and the job are written in one transaction, so a
  restart of the server does not lose or repeat the start (`Samen.Marketing.Campaigns`).
- A person gets at most one email of a campaign. The database holds one row per campaign and subscriber, and an email leaves the queue
  before the mail provider is called and never goes back unless the provider says that it did not take it. When a server dies in between,
  nobody knows whether the email arrived: it is counted as interrupted and is not sent again.
- The suppression list, the subscription and the consent ledger are read for each email when it is about to go. When they cannot be read,
  the email stays queued.
- Pause, Continue and Cancel stand on the page. They stop the next email; one the provider is taking at that moment still goes.
- Without a mail provider the campaign ends as failed with that reason, never as sent. So does one whose provider fails ten times in a row,
  whose template or segment is gone, or that reached nobody. Continue goes on with what is still queued.
- The page counts the rows: queued, sent, refused and failed, with the reasons, and says when a run is stuck.
- `config :samen_core, Samen.Marketing.Campaigns, batch_size: 100, per_minute: 600` sets the size of a batch and how many emails of one
  campaign leave in a minute. Another kind of value stops the start of the app.
- `status` and `sent_at` of a campaign are no longer input of `create` and `update`: the four actions `:start_sending`, `:pause`,
  `:continue` and `:cancel` and the job set them. `Samen.Web.Marketing.Reads.send_campaign_to_segment/7` is gone; call
  `Samen.Marketing.Campaigns.start/4`.
- Not part of it: sending at `scheduled_at`, repeating a failed email, and an unsubscribe link in the text.
- An existing app that mounts `Samen.Scopes.Marketing` needs a migration: step D46 of `docs/upgrade/from-v0.1.0.md`.

### Added: what the AI calls of an organisation cost

- `/operator/agents/:org_id` shows the cost of an organisation's AI calls over the last 30 days: in total, per agent and per day. A call
  without a configured price is named ("No price configured") and counted, and so are calls without a token count and simulated ones; none
  of them is shown as 0.
- The prices are the app's own: `config :samen_core, Samen.AI.Trace, currency: "USD", prices: [...]`, one entry per provider, model and
  first day. The framework ships none. A new price is a new entry, and the cost of earlier days stays as it was. Amounts are integers
  throughout (`Samen.AI.Cost`). A table that is not valid stops the start of the app with a sentence that says why.
- The cost is worked out from the recorded calls when the page is read. There is no migration, and it goes back as far as the calls are kept.
- The map form of `prices:` still works and holds for every provider and day. A rate finer than a millionth of the currency per million
  tokens is refused.
- An existing app: step D49 of `docs/upgrade/from-v0.1.0.md`.

### Added: a person's data is exported and erased from the settings

- `/settings/privacy` is part of `samen_settings_routes`, so every app with the settings has it. An owner or an admin finds a record of
  their organisation by kind, by a search over names and addresses, or by its id, and sees what an export of it holds, names without
  showing, and leaves out.
- The export is the answer to the request: a JSON file, not stored and not linked, and on the audit trail before it is given.
- An erasure starts with typed words that carry the end of the record's id and runs in the background. A record of somebody who is
  still a member is refused until they are removed on the members page. The page shows each erasure's state, and says "complete" only
  when no backup can hold the key any more.
- On the operator plane the pages are masked and read-only, and there is no search.
- `Samen.Dsar.contents/2` says what an export would hold without opening a value. `Samen.Dsar.People` finds records of an organisation that
  are about people. `Samen.Erasure.Requests` asks for an erasure and reads its state from the audit chain; there is no new table.
- An existing app: step D45 of `docs/upgrade/from-v0.1.0.md`.

### Changed: what a record of the framework may name, and which records only the framework writes

- A document, a note and a task name an object of their own organisation, or none (`Samen.Policy.SubjectInOrg` with `optional: true`); their
  owner, and a project's, is the person who writes or an active member of the organisation (`Samen.Policy.OwnerInOrg`). Both rules look at
  a write that sets the field, so a record whose owner has left stays editable.
- A text that is not vault-routed refuses an e-mail address and a phone number with its country code anywhere in it, and a national
  phone number or a US social security number as the whole text (`Samen.PiiValueShape.classify_text/1`). Amounts, order numbers, dates and
  file names pass; `Samen.PiiTextShapeTest` holds both lists. The reason an operator writes is checked the same way.
- Invoices, subscriptions, payments, entitlements and the movements of a subscription are written by the billing engines, and a consent
  event by the write of its subscriber. What an admin enters on a billing page goes through `Samen.Billing.ManualEntry`: the admin role,
  the person's own organisation, and an audit event `billing_manual_entry` in the same transaction.
- A request for approval is decided through `Samen.Approvals` only, which keeps the two parties apart and runs the handler.
- `:destroy_permanently` of a framework resource belongs to the retention and erasure engines. `archived_at` is no input of an app's
  own archivable resource either: archiving and restoring set it.
- `completed_at` of a task and `closed_at` of a ticket follow the status. The deadline of a ticket (`sla_breach_at`) is filled from its
  service level. A date the write gives is kept.
- The breach worker flags a late ticket and writes its audit event in an app without escalations too. Archived tickets and tickets resolved
  in time are left alone. A satisfaction score is 1 to 5, and the minutes of a service level are at least 1.
- A delete writes a last version that holds the record as it was, so the retention sweep removes archived pages, posts and blocks and
  keeps their history.
- The page that writes a campaign offers the templates that are in use.
- What an app does: step D48 of `docs/upgrade/from-v0.1.0.md`.

### Changed: who may write the framework's own records, and what a write may say

- A create, update or destroy of a resource the framework declares needs at least the `:member` role, whatever the policies of the resource
  say, and no `bypass` skips it (`Samen.Transformers.SuiteWriteRights`). A resource opens an action to every role with its reason:
  `samen do open_writes(update: "...") end`. An app's own resources keep their own rules.
- A field that says how far a record has come changes only through the action that owns the step (`owned_fields`), and no form, API document
  or agent tool offers it elsewhere: `status` and `published_at` of a page or post (`:publish`, the new `:unpublish`, `:mark_archived`),
  the recipient, state and times of a marketing send, `breached` of a ticket, the conversion of a lead, `archived_at` of everything that can be
  archived. A lead becomes `:converted` by `Lead.convert`, once, and stays it. The visibility of a published post is an admin's to change.
- No person writes history: versions, the turns, stops and folds of an agent, a usage total, the opening of an approval and the sent mark of a
  reply draft are written by the framework alone (`authorize?: false`).
- `samen_core/priv/suite_rights.txt` lists every resource of the framework with the lowest role for each action, reads included, and the
  owners of its state fields. `Samen.SuiteWriteRightsTest` and `Samen.Web.SuiteRightsTest` hold it against the compiled policies
  (`Samen.Policy.Rights`), so a new resource, action or role is a line in a review.
- A plain destroy of an archivable resource does what `:archive` does: it writes the audit event and takes the parts of a ticket, page or
  task along (`Samen.Transformers.SoftDestroy`).
- A contact made from a lead, from inbound mail or as sample data has a neutral `display_name`; the name is in the vault only.
  `mix samen.names.clear_copies` counts the stored contacts whose label repeats their name and, with `--apply`, gives them a neutral one.
- What an app and its operator do: step D47 of `docs/upgrade/from-v0.1.0.md`.

### Added: the catalog says what the framework's tables hold

- The tables, fields and relationships of Primitives (notifications, their settings, files, search, webhooks, feature flags), Tags, Views,
  Locations, Calendar, Analytics, Billing, Support, Marketing, SalesOps, CMS, Docs and Work are described, with synonyms where a person
  would use another word and units where a number has one. The history table of any versioned resource describes itself. An assistant reads these texts to find the right table, and `schema.dict.json` holds them.
- A text says what the code does: who may write a row, what a write refuses, what an empty value means, and who reads a protected field.
  `Demo.PrimitivesCatalogBehaviourTest`, `Demo.BillingCatalogBehaviourTest`, `Demo.SupportCatalogBehaviourTest`,
  `Demo.MarketingCatalogBehaviourTest`, `Demo.ContentCatalogBehaviourTest`, `Samen.VersionMeaningTest` and
  `Samen.Web.ViewsCatalogBehaviourTest` run the real actions beside the live sentence.
- The app's own names win: a framework synonym that is the label, module name, table name or synonym of a table of the app is left out,
  in `schema.dict.json`, `/api/help`, its MCP form and `mix samen.verify.catalog_meaning` alike (`Samen.Catalog.Synonyms`). An app with
  a table `Bill` keeps that word, and the framework's invoice does without it. A synonym the app wrote itself still has one owner.
- The lists of entries still without a text are shorter: 419 to 17 (demo), 624 to 88 (driftwood) and 524 to 34 (pawchart).
- The four older tables of workflows (workflow, run, reminder, escalation) describe themselves and every field too, so an app that adds workflows with the generator has no undescribed entry.
- No column, migration or behaviour changes. An app writes its dictionary again: step D70 of `docs/upgrade/from-v0.1.0.md`.

### Added: Identity as a domain of the framework

- `Samen.Scopes.Identity` is an Ash domain of the framework (ADR-058): organisations, users, memberships, roles, API keys, invitations, credentials, auth tokens, sessions, linked identities and the count of failed sign-ins. An app lists it and removes the mount from its own domain, which may keep Billing and Support.
- An app that has these tables keeps them. Sessions, API keys, passwords, invitations and memberships made before the move work after it, and one that was revoked, suspended, removed or expired stays so. An API key's scopes keep their names.
- Version 3 of the framework's schema (`Samen.Schema.V03`) moves the tables, or creates them in an app that has none. It adds lookup indexes only: a table without the unique index that sign-in rests on, or with auth tokens timed in whole seconds, is refused by name.
- `json_api: true` in the suite's config publishes its API: organisations, users and memberships. The demo uses it: its OpenAPI document and the rights of its API keys are the same as on its own mount.
- driftwood and pawchart use the framework's Identity too, and keep Billing and Support in their operator domain. Their API contracts and OpenAPI documents are unchanged. pawchart brings the NOT NULLs and defaults of its Identity tables to the framework's definition first.
- `Samen.Suite.Names.resource/2` answers which module a namespace means. The mounts, the sign-in plug, the auth gate, the operator's authority, the account tasks and the operator plane use it, so a router keeps the namespace it names.
- A new file row is quarantined unless a scan says otherwise, in the database too. An app that lists `Samen.Scopes.Primitives` adds the migration of version 3; demo, driftwood and pawchart have it.
- An app that lists neither Identity nor Primitives changes nothing: its schema stays at the version it has, and its modules and its own mounts stay.

Upgrading an app: step D34 of `docs/upgrade/from-v0.1.0.md`.

### Added: a person decides in a workflow

- A `person` step asks an active member of the organisation, named by role or by id, and each of its choices leads to a step (ADR-061 §6). `Samen.Automation.Decide.decide/5` takes the decision. The person's membership and role are looked up when they decide, and what follows runs as the workflow's owner. The operator plane decides nothing. The page to decide on and the editor for steps are not there yet.
- A choice with `"second_person": true` needs two persons with the role. It uses the approvals engine, kind `workflow_decision`, which an app with an approval resource does not have to register.
- A decision may have a note. It is stored in the vault, on the history row; the operator plane sees it masked. It needs one more column: step D53 of `docs/upgrade/from-v0.1.0.md`.
- A run stores the host of a webhook address and a digest of the address, not the address itself. When the workflow's address is removed or replaced while a run is under way, the run stops with `webhook_address_gone` and sends nothing.
- `config :samen_core, Samen.Identity.ActiveMember, membership: MyApp.Operator.Membership` says where the app keeps its memberships. This release also reads the earlier spelling, `Samen.AI.Agent, approver_membership:`; the next one does not. The module `Samen.AI.Agent.Approver` is now `Samen.Identity.ActiveMember`. Step D12.

### Added: a workflow can wait for an event, and starts on a record

- A `wait` step of the mode `event` waits until its record is changed or deleted, and at most as long as its `timeout_minutes` (ADR-061 §6). The event moves the run in the transaction of the move, so of an event and a timeout one counts.
- An app names the resources whose events start and wake workflows: `config :samen_core, Samen.Automation, event_resources: [...]`. None is named to begin with, and a resource that is not named does no work for it. A write of many rows in one statement sends one event for each row. Step D55 of `docs/upgrade/from-v0.1.0.md`.
- `Samen.Automation.trigger_manual/2` starts a workflow on a record: it looks the record up in the organisation, and with `scope:` it reads it as that person and the run keeps who started it. A record that is not there is `{:error, :record_not_found}`. `Samen.Web.Automation.Reads.run_on/4` is the same for a page.
- An event a workflow itself led to does not wake its own run, and events past the depth limit wake none.

### Added: a workflow can wait for a time

- A `wait` step waits a number of minutes, or until a date field of the record (ADR-061 §6). The run is a row with a time; the `:step_due` scan of the Run resource goes on with it, and `Samen.Jobs.install_defaults/1` installs that scan.
- A workflow that is paused or stopped, or whose owner has left, holds the runs that have begun. They go on when it is started again or gets a new owner. A run that has not begun is skipped, as before.
- `Samen.Automation.Runs.cancel/3` and `cancel_all/3` end runs, for whoever may change the workflow. A workflow with open runs cannot be deleted.
- A workflow that can wait has one open run for each record. The limits are 200 moves for a run, 1,000 open runs for such a workflow and 10,000 for an organisation; the new error kinds are `already_open`, `too_many_open_runs` and `too_many_moves`.
- When the rate breaker stops a workflow, the organisation's admins get a notification, and an admin can start it again on the workflows page. A workflow the operator stopped stays the operator's to start.

### Added: stored workflows are converted by a command, and there is a way back

- `mix samen.automation.convert --apply` stores the steps of every workflow that has none or whose list of actions was saved later (ADR-061 §4). It changes no column the release before reads. A row that somebody saves at the same time keeps what they saved.
- `mix samen.automation.convert --back` prepares the way back to the release before: it pauses the workflows that release cannot run, parks the runs it cannot read and counts the jobs still to finish. `--apply` takes the parked runs out again; a run that waited comes back held. `--dry-run` only lists.
- `Samen.Automation.Convert` has the same as functions, for a release without Mix. Steps 6 and 7 of D54 of `docs/upgrade/from-v0.1.0.md` say when to use them.

### Added: plans and payments in a new app

- `mix samen.gen.app --billing stripe` writes an app that sells its own plans: the plan list (`lib/<app>/plans.ex`),
  `mix <app>.plans.sync`, the page `/plan`, the endpoint `POST /webhooks/:provider` and a test of the whole way from the page to the
  event. It works from the first start: until both keys are set the page lists the plans and says that payments are not set up, and one
  key without the other refuses the start.
- `Samen.Billing.Platform` reads and writes the plans, and answers which subscription an organisation has and whether it may use a
  feature. `Samen.Billing.PlatformMirror` writes the operator organisation's customer, subscription and entitlements from the provider's
  events. `samen_plan_routes` mounts the page.
- The webhook ingress stores the organisation id and plan id of a checkout with the event, as UUIDs only. The Stripe adapter reads the
  billing period from a subscription's items when the subscription itself does not carry it.
- A new app no longer mounts the Billing suite, in which an organisation bills its own customers: `--modules billing` mounts it. The
  tables are there in either case.
- An existing app has nothing to do, and its routes stay as they are.
- The sign-in coverage test that `mix samen.gen.scope` writes checks every kind of tenant page the framework mounts, the record screen
  included. An app that has the test keeps its own; its `@tenant_kinds` list takes `records chat automation ai analytics flags`.

### Added: an OpenAPI document of the JSON:API

- `GET /api/help/openapi.json` serves an OpenAPI 3.1 document of what the calling key may do: its routes, parameters, bodies and
  fields, with a protected field described as that key gets it. It comes from the same source as `/api/help`, needs a key, and is part
  of every app that mounts `/api/help`; `/api/help` links to it.
- A new app commits `openapi.v1.json`, the document of its whole API with every protected field described as masked. The new step
  `mix samen.verify.openapi` in its `ci.sh` fails when the file and the API differ. An operator field is in a document only with
  `api: true`.
- An existing app has nothing to do. To commit the document as well: `mix samen.verify.openapi --router MyWeb.Api.Router --version v1 --update`.



### Changed: workflows run as steps, on one engine and in one stored form

- `Samen.Automation.Engine` runs a workflow's steps, one job for each step, on the new queue `automation_steps` (ADR-061 §5). A run follows the outcome of each step, so a workflow can decide on the way and take another path when a step fails. A list of actions is a workflow of one step and does what it did.
- When an action of a list fails, the finished actions are undone in reverse order: the last one done is the first one undone.
- A save stores the steps and the list of actions that mirrors them. `create` and `update` of the Workflow resource accept `steps`; a save gives either form, not both. The editor changes a workflow of one step, and says of a workflow of several that it has them.
- A job an earlier release left in the queue runs once with the same result, and so does a workflow that was stored without steps.
- `Samen.Automation.RunRecoveryWorker` judges the step a run is at, not the age of the run. A run whose definition cannot be followed ends as skipped with the error kind `invalid_definition`.
- An app that lists its own Oban queues adds one: step D54 of `docs/upgrade/from-v0.1.0.md`.

### Added: Approvals and Primitives as domains of the framework

- `Samen.Scopes.Approvals` and `Samen.Scopes.Primitives` are Ash domains of the framework (ADR-058). An app lists them in `ash_domains` and `:host_domains` and has no module of its own for approvals, notifications, files, search registrations, webhooks and feature flags.
- An app that has these tables keeps them, with their names and rows: a map in its config says which abbrevs they use. A router, a stored row or an old migration that names the app's former module means the framework's.
- Version 2 of the framework's schema (`Samen.Schema.V02`) moves the tables of the suites an app lists, or creates them in an app that has none. It compares each table with the framework's definition, builds missing lookup indexes, and refuses everything else with a list: rows that share a unique name, a table altered by hand, an index on a table with more than a million rows, an addition of the app that is not declared in `:schema_extras`. It deletes no row and renames no table.
- An app that lists neither suite needs version 1, as before: nothing asks for a migration, and its modules and its own mounts stay.
- `mix samen.schema.status` shows what the move would do, also for a suite listed later.
- demo, driftwood and pawchart use the framework's domains.
- The approval's table and fields have descriptions in the catalog.

Upgrading an app: step D33 of `docs/upgrade/from-v0.1.0.md`.

### Added: a workflow run moves from step to step in one transaction, with a history

- `Samen.Automation.Advance.take/5` writes the run, its history row, the audit entry and the next job together, only from the state and the number of moves the caller saw (ADR-061 §6). Of two callers that saw the same run, one moves it and the other gets `:stale_step`.
- The Automation scope has a fifth resource, `Transition`: one append-only row for each move, with the outcome and what caused it. The run has the states `waiting` and `cancelled` and the columns of its current step. The engine runs a workflow's list of actions as before and does not use them yet.
- A failed run stores the error kind its action answered, such as `delivery_failed`, `escalate_failed` or `notify_unwired`. `Samen.Automation.ErrorKind` is the one closed set. An HTTP status is stored as `delivery_failed` and stays readable in the outcome.
- `SamenCore.Support.AutomationCorpus` records what the engine does for 36 workflows, as a test an engine is judged by.
- An app that mounts Automation reserves an abbrev, names `transition_module` and adds one migration (`Samen.Automation.Migration.add_run_states/3`): step D53 of `docs/upgrade/from-v0.1.0.md`.

### Added: state the fields of a resource on the command line, and add one later

- `mix samen.gen.resource Invoice number:string:required amount:money due_on:date client:ref:Client contact_email:email:vault …` writes a
  resource with exactly these fields: module, migration, catalog, tests and, with `--live`, list, page and form. There are seventeen
  types. Without fields the command writes what it wrote before.
- `mix samen.gen.field Invoice paid_on:date` adds a field to a generated resource and its screens, with a migration that only adds and a
  test. It changes nothing when a file no longer has the generated shape, and names the line it looked for.
- Personal data is stated, not guessed: an e-mail address, a telephone number, or a field whose name `mix samen.verify.pii_classify`
  knows is refused until it says `:vault`.
- New in the libraries: `Samen.UI.Value` (how a value reads on a screen), `Samen.Web.References` (choices and titles of a reference),
  `Samen.Factory.attrs/3` (attrs of a valid record), `Samen.RedPath.field_round_trip/1` and `Samen.Web.GeneratedScreens` (the proofs in
  the generated tests). A form field shows money as `USD 12.34`, which reads back as the same amount.
- An existing app has nothing to do.

### Added: Amazon's key service as an option for the managed key store

- The package `samen_kms_aws` lets AWS KMS hold the master key of the managed key store: `config :samen_core, :kms_wrapper, SamenKmsAws.Wrapper`. The normal path stays the master key that two people keep. **It was not yet run against AWS**: it is tested against a stand-in that checks the signature, the key and the encryption context and answers with the documented errors. `mix samen.smoke.kms_aws` tries it with your own account.
- `config :samen_core, :kms_wrapper` takes a list. Its members are in use at once, and the first wraps new keys, so an app moves from its keepers to Amazon with a rotation, and back. The two keepers are asked only about the versions people keep.
- A wrapper can say what its causes mean (`c:Samen.Kms.Wrapper.describe/1`); a refused start prints it. `Samen.Kms.WrapperCase` takes `versions:`.
- `Samen.Kms.Wrapper.copies_kept?/0` is replaced by `kept_by/2`, which answers for one version.
- Removed: `Samen.Kms.AwsKmsDynamo`, an unwritten adapter that no production build started on.

An app that names `Samen.Kms.AwsKmsDynamo` in its config names another key store: step D44 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the erasure check knows an app that has no blind index and no stored file

- `mix samen.verify.erasure_completeness` asks the database when it discovers no `_bidx` or no `storage_key` column. When every table of the app is there and none has such a column, it prints `NOT APPLICABLE` for that class. Otherwise zero fails the gate, and the output says what the database showed.
- The gate of an app generated with `--headless` runs to its end. CI generates one and runs it, in the step `gen_key_store_app`.

### Added: generated apps on the managed key store, and the store in production

- `mix samen.gen.app --key-store database` makes an app whose keys are in its database, each encrypted under a master key that is not. The app needs no volume for keys. The default stays `file`, the protected folder outside the database.
- A production build starts on `Samen.Kms.DatabaseBacked` when `SAMEN_KMS_MASTER_KEYS` holds a usable master key, and refuses by name when it does not.
- The release of a `--deploy` app has `kms_rotation/1`, `kms_import/1` and `kms_export/1` beside `kms_after_restore/1`. Its deploy runbook says how two people each keep the master key.
- What the managed store means for a person's erasure: the running app can no longer read their protected fields; database backups made earlier still contain their key in encrypted form until they expire; after restoring a backup, erasures made since that backup must be applied again, and the app does not start in production on a restore it detects until this is done.
- CI generates such an app, runs its gate, and drills its packaged release: first start, erasure, dump, restore, `kms_after_restore`, a new master key, and the move from a key directory and back.

An app that exists changes nothing. Moving to the managed store is step D42 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the CI database image comes from a mirror, and `scripts/sabotage` alone runs nothing

- The GitHub workflows and the key directory drill take the same `pgvector` image, by digest, from `mirror.gcr.io`.
- `scripts/sabotage` without an argument prints its usage and exits 2. The whole corpus is `scripts/ci full`.

### Added: the step form of a workflow, its rules, and a dry run of the conversion

- `Samen.Automation.Steps` is the form a workflow will be stored in: steps that act, decide, wait or ask a person, each with its outcomes and where they lead (ADR-061). `Samen.Automation.Steps.Validate` refuses a step nothing reaches, an outcome that leads nowhere, a loop on which nothing waits, an action its own check refuses, and a field that is not condition-eligible in any step.
- `mix samen.automation.convert` counts the stored workflows that convert and lists by id and reason those that do not. It changes nothing.
- The Workflow resource has the columns `steps` and `steps_from_digest`. The engine runs the list of actions as before, and no action accepts steps yet.
- An app that mounts Automation adds one migration (`Samen.Automation.Migration.add_steps/2`): step D52 of `docs/upgrade/from-v0.1.0.md`.

### Added: workflow timers run in every app, what is overdue waits for a person, and the editor saves every action

- `Samen.Jobs.install_defaults/1` puts the scans of an app's mounted resources in its crontab: workflow schedules, reminders, escalations, outreach sequences and the agent watchdogs. A scan the app schedules itself keeps its entry and is not added twice (`Samen.Jobs.Triggers`).
- A scan holds what fell due more than a day ago. `mix samen.jobs.overdue` counts what will run and what is held, lists the held rows by id, and releases or drops them; on a release, `Samen.Jobs.Overdue` does the same. An hourly warning and the event `[:samen, :jobs, :overdue_held]` say that something is held.
- `Samen.Jobs.install_defaults/1` installs `Oban.Plugins.Lifeline` (one hour) unless the app has its own, and a workflow run whose job never came back is ended as failed after two hours, with its actions not repeated (`Samen.Automation.RunRecoveryWorker`).
- A saved schedule gets its next fire time, and a cron expression that cannot be read is refused.
- The workflow editor shows the settings of the chosen action kind, so webhook, email, reminder, escalation and record actions can be saved from it. A webhook's address is listed by its host only. A workflow without an owner gets the person who creates, edits or activates it. A draft offers "Activate". "Run now" on a draft, a paused or a stopped workflow says why nothing was run.
- driftwood writes the run log and has the reminder and escalation actions wired.
- Upgrading an app: step D51 of `docs/upgrade/from-v0.1.0.md`.

### Added: fields of your own on a framework resource

- `config :samen_core, :operator_fields` adds fields to any resource of the framework: money, text, number, date, yes or no, a closed list, and the other types of the generator's menu. Each has its own column, and its name starts with `x_`, a prefix no framework attribute may use.
- Every field says where its value is kept: `vault:`, or `not_personal:` with a reason. Without one of the two the resource does not compile. A vaulted field is masked per plane, is in the subject's export, and is unreadable after an erasure. An e-mail address, a phone number and a postal address are always vaulted.
- The primary create and update accept the fields. A resource that holds sign-in data takes none.
- A field says who writes it. Without `written_by:` it is the operator: the app's own code, or a console that passes `context: %{samen_operator_write: true}`. `written_by: :tenant` opens it to the people the resource's policies let write the record. A write by anybody else that sets an operator's field is refused, on the organisation itself too, whatever the role or the key.
- The record screen, the operator's record page, the CSV export and the company page of the CRM show the fields, with an input for each one people write; a CSV import takes those, and refuses a file with a value in an operator's field. A vaulted field is masked per plane on each of them. A clear text field can be registered for search; a vaulted one cannot. Other pages of the framework do not show the fields yet; `Samen.Web.OperatorFields` has the section and the inputs for a page of your own.
- `api: true` puts a field in the JSON:API, and with it in the API's help, the contract, MCP and webhooks. Without it a field is in none of them.
- `required: true`, on a field people write, makes the forms, the CSV import and API writes ask for it. The framework's own writes do not need it, and the column stays nullable.
- `mix samen.gen.operator_fields` writes the migration and prints the two-person clearance a clear text or date field needs. An app whose database lacks a declared column does not start; the message, `/readyz`, `mix samen.doctor --db` and `mix samen.schema.status` name the field and the column.

Upgrading an app: step D32 of `docs/upgrade/from-v0.1.0.md`.

### Added: names for the framework's suites

This is the groundwork for scopes that become domains of the framework (ADR-058). No scope has moved, and an app changes nothing.

- An app that already has a suite's tables keeps their names. `config :samen_core, <Suite>, adopted_from: MyApp.Operator, prefixes: [...]` says which module they came from and which abbrevs they use; the framework's resources compile against them. A map that leaves a resource out stops the build, and the error prints the block to write.
- A framework resource may use the abbrev of the app's module it was adopted from, or its reserved abbrev in an app that adopts nothing. Every other use of a registered abbrev is refused as before.
- The schema step that moves a suite records the map in `samen_schema_version`. An app whose build, config and database do not name the same tables does not start, and the message gives both values. `/readyz`, `mix samen.doctor --db` and `mix samen.schema.status` say the same.
- A row or an old migration that names a replaced module finds the framework's resource: search registrations, workflows and their queued events, embeddings, approvals of gated actions, record references and the catalog.

Upgrading an app: step D31 of `docs/upgrade/from-v0.1.0.md`.

### Added: a managed key store in the database

A second key store beside the file store (ADR-057): each person's key stays random and per person, is kept in the app's database, and is wrapped under a master key that is not. The file store stays as it is, and an app that does nothing changes nothing.

- `Samen.Kms.Wrapper` is what holds the master keys. `Samen.Kms.Wrapper.Local` reads them from `SAMEN_KMS_MASTER_KEYS` (`k2:<key>,k1:<key>`, the current one first); `Samen.Kms.WrapperCase` is the contract as tests, for a wrapper of your own.
- `Samen.Kms.Keyring` refuses a variable that is missing, malformed or holds a name or key twice, and quotes nothing of it. A production build refuses the published development key. The variable is removed from the running system once it is read, and no inspect output shows a key.
- Wrap format 2 ties a wrapped key to its subject and to the version of the master key. The file store keeps format 1.
- `mix samen.kms.generate_master_key` prints a new entry for the variable once.
- `mix samen.kms.rotation` changes the master key while the app serves: every live key is opened, wrapped under the new one, opened again and compared before it is saved. A run that stops is run again, and a person erased meanwhile stays erased. Two people each keep a full copy of the master key; both show that they stored the new one before the old one can be retired. Retiring waits for the declared backup retention, asks both to destroy the old copy, and says that the framework cannot check it. The tables have a version 2 for this (upgrade step D41, `docs/runbooks/secrets-rotation.md` section 5).
- `mix samen.kms.import` moves the keys of an app from its key directory into the managed key store, and `mix samen.kms.export` moves them back until the import is closed (upgrade steps D42 and D43). Both need a stopped app, print a dry run first, compare every key in both stores, and change nothing in the database when one does not match. While the key directory of an import exists, the erasure of a person counts as not complete (`Samen.Vault.backup_exposure/2` answers `:key_folder_open`) and `mix samen.doctor --db` says so. After the way back, database backups made in between still hold the wrapped keys until they expire.
- `Samen.Kms.DatabaseBacked` is the store itself: one row per person, a tombstone for an erased one, created and erased inside the caller's transaction.
- Its tables are a schema component of their own, `Samen.Kms.StoreSchema`, which only an app that chooses this store installs. The database refuses to change the row of an erased person or to delete any row, and a rollback never drops a key.
- An app on it starts only when its keys can be opened (`Samen.Kms.start_check!/1`), and so does a server command other than the key store commands. The refusal names what is wrong (a master key that is missing, another one than the recorded, or retired; tables that are not there; an empty store beside data whose keys are elsewhere), how many people it concerns, and what puts it right. Without a check of its own a key store starts as before; the file store has none.
- The destruction oracle asks a copy of the database for the person's wrapped key, not only the store in use: a copy made before the erasure is a violation.
- The store records which database it is in. A production app does not start on a restored database that it detects until `kms.after_restore` has run; elsewhere the log says it. A running app looks once a minute, says it in the log and in `/readyz`, and goes on. A disk snapshot put back in place and a dump loaded into the same database cannot be detected, and values that cannot be read are reported as "restore detection is not available": run the command after every restore. A replica that takes over and a move by the provider count as a restore.
- `config :samen_core, :kms_erasure_list_export` stores the erasure list outside the database on a schedule. It is off until it is configured.
- An erasure list also names a key that the managed store destroyed in an erasure without a completed report.
- Messages about a key store speak of the one in use. `mix samen.doctor --db` checks the managed store.
- `mix samen.verify.kms_store` checks that the tables are the committed shape and that no publication, catalog row or Ash resource names them.

### Changed: a change runs its own share of the break-the-code checks before the merge and the rest after it

- `scripts/ci pr` runs the sabotages and mutants that meet a function or block the change edits, the sabotages whose named test the
  change can alter, and every sabotage it adds or edits. What cannot be decided counts as the whole file. The other checks of the
  changed files are printed and recorded as deferred.
- `.github/workflows/after-merge.yml` replays every six hours, on `main`, everything selected by what was merged since the last
  green run (`scripts/ci merged`). The nightly still runs the whole corpus and the whole watch-list.
- `ci-pr` fails while the last completed `after-merge` or `nightly` run on `main` is not green, is overdue or cannot be read. A pull
  request that repairs `main` carries the label `repairs-main`, and the check names it as an exception. See `docs/ci.md` section 7b.

### Added: the gate refuses eight more wrong moves

Eight things that compile and work in an app, and leave the framework's guarantees behind, now fail its gate with the fix in the message.

- An Ecto query on a tenant table (`Repo.all(Invoice)`), and a write with `authorize?: false`: `mix samen.verify.read_scope` judges both when it is given `--max-sanctioned-writes N` and `--max-sanctioned-raw N`. Each such call needs a written reason, `# authz-scope: <why>` above it or `# authz-scope-file: <why>` once in a file made of them. A reason that covers no call fails too.
- A read whose `authorize?: false` sits on the query it is built from (`Ash.Query.for_read(…, authorize?: false)`) is judged like one with the option on the read.
- A clear-text or date column with an identifier's name (`email`, `phone`, `ssn`, …): `mix samen.verify.pii_classify` refuses it whatever `schema.dict.json` holds. The vault, or a clearance reviewed by two people, settles it. The task also starts the app's repo, so a clearance registered in `priv/ci_bootstrap.exs` is read.
- A plain Ash resource, one outside `:ash_domains`, one without policies or without an organisation scope, and one served without the API-key scope check: the new `mix samen.verify.resources`. An action open on purpose says why in its policy (`description "open: <why>"`); any other exception is a reason in `config :samen_core, :ungoverned_resources`. The gate prints both, and fails on one that excuses nothing.
- A table made with a plain `create table`, which no resource declares: `mix samen.verify.catalog_parity`. A table that stays outside takes a reason in `config :samen_core, :uncatalogued_tables`.
- A route that is open to somebody who is not signed in: the new `mix samen.verify.routes`. A public route takes a reason in `config :samen_core, :public_routes`, and a new app starts with the list of its own.
- An adapter whose callback answers a literal ok for work it did not do: the new `mix samen.verify.adapters`. Where ok is the truth, `# adapter-ok: <why>` above the clause says why.

Two generators keep what is there: `mix samen.gen.agent` refuses to write over an agent that exists, and `mix samen.gen.indexes` lists only the indexes the database lacks, under a file name no earlier migration has, so its rollback never drops an index of another migration.

A generated app runs the new steps. An app generated earlier follows step D28 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the checks of a pull request are divided over jobs of similar length

- The flagship probe runs as four steps (`gen_flagship_app`, `gen_flagship_prod`, `gen_flagship_release`, `gen_flagship_sabotage`), one part of
  its phases each. `scripts/ci pr --only gen_flagship_probe` runs all four.
- On GitHub Actions the `samen_core` and `samen_web` suites are each divided by test file over two jobs (`scripts/suite_shard.sh`), and
  `ci-pr` proves that every file ran once. On a machine they run whole, as before.
- `sabotage_changed` and `mutation_changed` are cut into jobs of about eight minutes of planned work, at most four each; short steps share
  jobs. An ordinary pull request uses at most 18 matrix jobs and runs the same checks (ADR-053 §8, `docs/ci.md` §10).

### Added: after a database restore, the erasures made since the backup are applied again by one command

- `mix <app>.kms.after_restore` (on a packaged release `<App>.Release.kms_after_restore/1`) finds the people who were erased after the backup was taken and runs their erasure again on the restored database. Their vaulted fields stay unreadable without it; columns registered `non_pii!`, declared custom fields, sign-in blind indexes and file records are cleared again by it. Run it after every restore, before the app serves people.
- It finds them in the key store's tombstones and in a second source, because a person with no vaulted data has no key: the database in use before the restore (`--from-database`, only read, its address in `SAMEN_ERASURES_DATABASE_URL`), a list (`--from-list FILE`), or none with a reason (`--no-other-source --reason TEXT`).
- It follows the other key store commands: without `--count` and `--set` it prints the set and the exact line and changes nothing; it holds the same lock; one audit event `erasures_reapplied` records who, how many were not completed, and the source. The attestation of the original key destruction is kept.
- `mix <app>.kms.erasure_list --out FILE` writes the erasures on record (ids, outcomes, times). A list that is not whole is refused.
- `kms.report` counts the subjects erased in the key store that the database holds no completed erasure of. `Samen.Kms` has the optional callback `list_shredded_subjects/0`; both shipped adapters answer it.
- An erasure of a subject whose id a file column cannot hold (a UUID column, an id that is not a UUID) completes: no stored file can be about that subject.
- The generated deploy runbook has a section for it. Upgrading an app: step D40 of `docs/upgrade/from-v0.1.0.md`.

### Added: one key for the app's repo

- `config :samen_core, :repo, MyApp.Repo` tells every part of the framework which repo to use, at compile time and at run time (`Samen.Repo`). The key of a part (`:reveal_grant_repo`, `:tnt_record_repo` and the others) stays valid and wins over it, so an existing app changes nothing.
- The framework's own resources (custom objects, the AI plane, session replay) compile for the app's repo. An app that names no repo at all does not compile, and the error prints the line to add.
- `:repo` switches nothing on: the model-call store, the retention of recorded sessions, the support drafts and the operator's agent page still wait for their own key. The key store's binding still reads `:vault_repo`.
- `mix samen.doctor` has a row for the repo and names each key that points at another one. Generated apps set the key.

Upgrading an app: step D30 of `docs/upgrade/from-v0.1.0.md`.

### Changed: what a workflow run and a saved workflow guarantee

- With a run log wired, one event runs a workflow's actions at most once. A job claims the run before its first action; a job delivered again finds the run taken or finished and does nothing. A run that stopped part way ends as failed and is not repeated.
- A run reads its workflow and its record in the organisation it was started for.
- Creating, changing and deleting a workflow takes the admin role; every active member reads them. The owner a person names is themselves or a member with a role no higher than theirs, and the same holds for changing what a workflow does. Any admin can pause one.
- Each action a save adds is checked by its own module, and a refusal says which action and why. Actions already stored are left alone; `mix samen.automation.check` lists the ones a save would refuse and changes nothing.
- A user named as a recipient is an active member of the organisation. An email action has the same `send_id` whenever the same run performs it, so a provider can recognise it.

Upgrading an app: step D50 of `docs/upgrade/from-v0.1.0.md`. There is no migration.

### Added: the key store commands for Docker, run on Linux in CI

- `docs/upgrade/from-v0.1.0.md` (steps A9, B23, B24) and the generated deploy runbook give the exact Docker commands for the key
  directory: prepare a volume, create the key, copy existing keys in, check, start, take a copy, bind.
- The CI step `kms_container_drill` builds the image of a freshly generated `--deploy` app and runs those commands as they are
  written (`docs/ci.md` 5d). It needs a container runtime and fails without one.
- The generated `Dockerfile` uses base images pinned by digest, with the toolchain of `.tool-versions` (Elixir 1.20.4, OTP 29.1.1),
  and compiles the hex dependencies in a stage of their own, which a rebuild reuses. An app generated earlier takes the new file
  by comparing with a freshly generated app (step A5).

### Added: the first generated agent sets up what it runs on

`mix samen.gen.agent` now leaves an app whose agent can run.

- An app's first agent registers `Samen.AI.Domain`, sets the seven repo keys, the `ai_agent_write` approval kind and `approver_membership`, and adds a two-line migration that delegates to the new `Samen.AI.Migration`. A second agent changes none of it. A config the command cannot edit is refused by the line to add, and nothing is written. The command prints the steps that remain.
- `mix samen.verify.agent_install` checks the domain, the repos, and every table and column behind an app's agents, and names each missing item with its fix. An app without an agent passes and the output says so. It is a step of both generated `ci.sh` files and of driftwood's.
- `Samen.AI.Agent.run/4` and `start/4` answer `{:error, :not_installed}` when the agent repo is not running or the kill table does not exist. A kill table that exists and cannot be read still answers `:killed`, and no run starts in either case.

- The tables and fields of `Samen.AI.Domain` have catalog descriptions, so an app that adds its first agent passes `mix samen.verify.catalog_meaning` without new baseline entries.

Upgrade guide: step D27.

### Added: a generated app serves its API over MCP

`mix samen.gen.app` (with the API, the default) mounts `POST /mcp` beside `/api/v1` and `/api/help`: the app's read routes are MCP tools (`record_index`, `record_get`) for the same API keys. A resource you route later is a tool without another change.

- The generated key plug puts the key's id on the key map, so the rate limit and telemetry count a key by its id.
- The app gets two more tests. `test/mcp_parity_test.exs` checks that a tool is listed exactly when help lists its route and the API serves it. `test/api_key_scope_guard_test.exs` checks that every exposed resource has the key-scope policy first and that no two domains share a scope family.
- Its `ci.sh` also runs `mix samen.verify.tool_actor_identity` and `mix samen.verify.tool_surface`.

An app generated earlier changes nothing unless it wants the mount: step D24 of `docs/upgrade/from-v0.1.0.md` says how to add it.

### Added: a members page, and a page to change one's own password

`samen_settings_routes` mounts both; the settings sidebar links to the first and the Security page to the second.

- `<settings>/members` (`Samen.Web.Settings.MembersLive`): an owner or an admin sees everyone in the organisation with their role, gives a role below their own to a person below it, and removes a person after a confirm step. Nobody changes or removes an owner here, or themselves. A member and a viewer are told that the page is an admin's. On the operator plane the page is read-only and names and addresses are `••••`.
- `Samen.Identity.Members.change_role/5` and `remove/4` are the core functions behind it: one transaction under the organisation's lock, which judges the stored roles of both people again, writes the governed update and its audit row, and keeps at least one active owner.
- A removal keeps the person's user row and records and sets the membership's `status` to `"removed"`. It revokes the API keys of the membership, withdraws the open invitations to their address, and disconnects their open pages. Their sessions stay, because the account can belong to other organisations. A removed person can be invited again and gets the same membership back with the invited role; the old keys stay revoked. Any other status that is not `"active"` refuses an invitation, as before.
- `<settings>/security/password` (`Samen.Web.Settings.PasswordLive`), mounted with `spine_sessions: true`: it asks for the current password, and for an authenticator or recovery code when two-factor is on. The change keeps the session it was made in, ends the others, and ends unused reset links. A person who signs in through an identity provider only is pointed to the emailed reset link. `Samen.Identity.PasswordChange.run/4` is the core function.
- Five attempts a minute with the current password per account (`:password_change_credential` in `Samen.Web.RateLimit`); codes count against the limit of the sign-in.

Every write is a plain form POST, the same with and without JavaScript. Upgrading an app: step D25 of `docs/upgrade/from-v0.1.0.md`.

### Changed: a change to two-factor asks for a current code or the password

- Turning two-factor off, asking for new recovery codes and enrolling another authenticator ask for a current authenticator or recovery code. Turning two-factor on asks for the current password. The attempts are limited as a sign-in is, and a change that is refused spends no recovery code.
- `Samen.Web.Auth.TotpEnrollLive` has no events: its three forms post to `Samen.Web.Auth.TotpEnrollController` with a `confirmation` field. The page shows what the account's state is, also when it is opened again later.
- A person without a password sets one through the emailed reset link before turning two-factor on.

Upgrading an app: step D25 of `docs/upgrade/from-v0.1.0.md`.

### Changed: a completed password reset ends the account's other reset links

Storing a new password through a reset link, an accepted invitation or the server command also ends the account's other unused reset links and its pending two-factor sign-ins, in the same transaction.

### Changed: a subject export names everything it leaves out and belongs to one organisation

`Samen.Dsar.export_subject/2` returns one record's vaulted fields with a statement of its own limits.

- `withheld` names every field in a secret-class vault (a TOTP secret, a webhook signing secret) with the reason. The value is never decrypted, on any plane.
- `not_included` names what lives outside the vault: clear columns, blind indexes, custom fields, files with a count, agent transcripts, and other records of the same person.
- The record is looked up in the registered domains. A record of another organisation answers `{:error, :subject_not_in_org}`. When no record says which organisation owns the id, the tenant plane gets every value masked and `organization` gives the reason.
- `records` says whether the record is archived. Each value says whether it is the current one or an earlier one that is still stored.
- A value the key store cannot open now reads `[unreadable]`; `[shredded]` means its key was destroyed.
- `mix samen.gen.app` and `mix samen.gen.resource` route the scaffolded sensitive field to the vault `:pii_sensitive`, a personal-data vault, so an export returns it. `:pii_secret` is for sign-in and signing secrets.

Upgrade guide: step D26. A field of an existing app can be moved with one documented statement; without it, the field is named under `withheld`.

### Changed: the MCP server serves the read routes of the JSON:API as tools

`Samen.AI.Mcp` generates its tools from the host's JSON:API (ADR-043 §9.1): `<type>_index`, `<type>_get` and one tool per related route. A host mounts it with the router and the key plug its API already has:

    samen_mcp_route(router: MyAppWeb.Api.Router, key_auth: MyAppWeb.Api.KeyAuthPlug)

- A key lists and calls a tool when its scopes and role allow the route over `/api/v1`; the list is what `GET /api/help` gives the same key. An API key's scopes apply to MCP as they do to the API.
- The server is read-only. `browse`, `search`, `drafts` and `action_proposals` are no longer MCP tools. `samen://help` and `samen://help/<type>` describe what the key may do.
- Every vault-routed field in an answer is `••••`, on the tenant plane too, and a reveal grant does not change that.
- `Samen.AI.Mcp.Endpoint` (in samen_core; it replaces `Samen.Web.AI.McpPlug`) answers `403` to an `Origin` that `allowed_origins` does not list, `401` without a key, `429` with `Retry-After` over `calls_per_minute` (default 60 for each key), `413` over 64 KB, and one fixed refusal for a tool the key may not call and for a name that is no tool. Answers are `private, no-store`. A batch is refused.
- A framework-internal resource (`internal: true`) is never a tool.
- `mix samen.verify.tool_actor_identity` and `mix samen.verify.tool_surface` check the generated tools and run in each reference host. A list that cannot be made is a violation.
- The demo and driftwood now serve `/mcp`; pawchart's `/mcp` takes the keys of its `/api/v1`.

Upgrading an app: step D24 of `docs/upgrade/from-v0.1.0.md`.

### Added: the CRM scope can publish a read-only JSON:API, and PawChart does

`Samen.Scopes.Crm` takes `json_api: true`, as the Identity, Billing, Support and Marketing scopes do. Company, person, pipeline, opportunity and attachment then get a `get` and an `index` route over a bounded, keyset-paginated read with a field allowlist. No write is routed. `notes`, the `custom` bag, an attachment's `storage_key` and a deal's `value` are not on the allowlist. A person's name, emails and phones follow the reading key's plane.

PawChart mounts `/api/v1` and `/api/help` over it (`PawChartWeb.Api.Endpoint`), with a key plug of the same shape as the demo's, a contract snapshot (`pawchart/api_contract.v1.json`) and the parity test between help, requests and generated MCP tools.

No upgrade step: without the option nothing changes. A host that adds `ash_json_api` for it recompiles `samen_core` once (`mix deps.compile samen_core --force`), because the kernel compiles its JSON:API parts only where that dependency is present.

### Changed: the Security page names the operator and the record of every reveal, and links the record

Settings, Security lists the latest 50 of the organisation's reveal requests, grants, denials, revokes and ended windows (ADR-056 D4).

- Each row names the operator who asked and, in a column of its own ("By"), who made the event: the approver of a grant, the person who denied, the system at the end of a window.
- The record is named by its id, never by a field value. Where the app mounts `samen_records_routes/3` the id links to the record on that screen; the approval queue has the same link. The pages find the screen in the router, so there is nothing to configure.
- A grant reads "all protected fields of this record, for 15 minutes, until ...", and the approval queue says so before the decision.
- `/records?focus=<id>` shows one record of the organisation above the table, archived or not. Another organisation's id, an unknown one and a malformed one get the same answer.
- The page stays read-only: no control on it changes anything.
- The generated app's signed-in journey passes every step, so its frontier file is gone and every step must pass from now on.

No upgrade step.

### Added: an operator asks for a record's protected fields from the console, with or without JavaScript

The operator's record screen (`/operator/records/:org_id`, ADR-056 D4) has a "Request reveal" form on every masked row. An owner or admin of that organisation decides it under Settings, Reveal approvals; the value is then shown to that operator for the approved window.

- `Samen.Web.Operator.RecordReveal.request/4` is the one function behind the page's event and `POST <operator>/records/:org_id/reveal`. It needs a role that may write through the console, a reason, an active impersonation session for the organisation and a record of that organisation. The requester and the organisation come from the session, never from the form. The request and its event on the organisation's audit chain are one transaction, and it grants nothing.
- One operator has at most one pending request per record.
- `POST <operator>/impersonation/:org_id` opens the audited session with a reason, so the whole path works without JavaScript. Both POSTs are CSRF-protected, resolve the operator from the signed-in session, and exist only where `samen_operator_routes/2` names `records:`.
- Limits (`Samen.Web.RateLimit`, tunable): `operator_session_open` and `operator_reveal_request`, 20 an hour per operator; `operator_session_open_org` and `operator_reveal_request_org`, 50 an hour per organisation. They apply to this screen's forms and events.

No upgrade step: the forms come with the `records:` option.

### Changed: activity counts for the person's own organisation, and a customer's contact is not a console operator

- The product event `session.signed_in` is recorded at a sign-in (password, second factor, OIDC) of a person with one organisation, and at a switch to an organisation the person belongs to (`Samen.Web.SignedInEvent`). An operator who acts in a customer's account does not count as that customer's activity.
- `samen_session_routes` takes `namespace:`, `repo:` and `labels:` (the generated router passes them); without them the switch works the same and records nothing.
- `Samen.Web.Operator.Authz.operator_org_member_role/3` gives no console role to a user row that stands for a customer's contact (an `acct:` handle), whatever role its membership has. The accounts list finds contacts by that handle and a membership of any role, and the reference apps seed them as `viewer`.

Upgrading an app: step D22 of `docs/upgrade/from-v0.1.0.md`.

### Changed: an API list refuses a filter it does not take

`Samen.Api.UnsupportedFilter`, mounted in the API endpoint ahead of the router, answers `?filter[...]` with a 400 `invalid_filter` when the route takes no filter. Such a parameter was dropped before and the whole list answered. A route whose action has an argument named `filter` still receives it. Upgrade guide: D23.

### Changed: checks and counts

- A count of 100 or more in the documents and on the landing page is stated rounded down (`2,400+`); `scripts/counts --list` prints the exact values. Two pull requests that each add a sabotage no longer rewrite the same lines.
- `scripts/ci resume` reaches a step longer than the budget even when a never-cached step runs first.

### Changed: the public portal and survey page have no operator plane

`samen_module_routes :kb` and `:csat` are pages for people with no session. A router that mounts one with `plane: :operator` does not compile; the message says to leave the option out.

### Added: an account's records in the operator console, masked and read-only

`/operator/records/:org_id` (`Samen.Web.Operator.RecordsLive`, ADR-056 D4) lists one organisation's records for an operator who holds an active impersonation session for it, opened with a reason and shown on the organisation's Security page.

- A protected field is `••••` unless a live reveal grant, approved by a different person, covers the record. A banner then names the record, the approver and when the window ends.
- Every read asks the session again: the first render, a patch, a filter, a page turn. An open page asks by itself when the session or a window ends, and every ten seconds while a value is shown in clear. A read that is refused or fails leaves no row on the page.
- No record can be changed from the page: it has no create, archive or restore control, and a crafted write event is refused.
- `samen_operator_routes/2` takes `records: [domain: MyApp.Vertical, resource: MyApp.Vertical.Record]`. Without it the route does not exist. A generated `--web` app names its `Vertical.Record`, and the account page links to the screen.
- `Samen.Web.Operator.Impersonation.open_checked/5` is the one function behind the drill-ins' "Start session": the operator's account scope, the role, the reason, the audit event in the same transaction.

No upgrade step: an existing app adds the option when it wants the screen.

### Fixed: a partial index builds as asked, the retention sweep reads in batches

- `concurrent_index/3` builds the condition of `:where`, and refuses an option it does not build by name.
- `Samen.Retention.sweep/2` reads expired rows 500 at a time (`config :samen_core, :retention_batch`), so a large backlog is not held in memory at once. A subject with rows in several batches is erased once.
- A generated `--api` app's tests check that a key reads records only when its scopes name them.
- `scripts/dep_audit` asks again, twice at most, when the network or the registry itself failed; an answer is judged once.

### Changed: a reveal request is decided by a different person, with or without JavaScript

A pending reveal request (`/settings/reveal-approvals`) is approved or denied only by an owner or admin of the request's own organisation who is not the same signed-in person as the requester (ADR-056 D4).

- `Samen.Web.Settings.RevealDecision.decide/5` is the one decision of the framework web layer. It resolves the plane, the role, the organisation's queue and the person again when the decision is made. A test reads every source file of `samen_web` and fails when another module calls the engine's reveal decision.
- A party is the signed-in person: the session's principal (the credential on the identity spine, or the host's own user id where the host brings its sign-in). `granted_by` on the grant, `decided_by` on the approval and the actor of the `granted` and `denied` audit events are that principal, so the engine's distinct-party check and the database constraints compare persons. A report of your own that joins one of these columns to a person accepts a credential id (`User.credential_id`) as well as a user id.
- Approve and Deny are real forms: `POST <settings>/reveal-approvals/:request_id/approve` and `.../deny` (`Samen.Web.Settings.RevealApprovalsController`, mounted by `samen_settings_routes/3`, CSRF from the host's `:browser` pipeline). With script the same submit is the page's event. The answer is a redirect with a fixed status code the page words, never a value.
- `Samen.Web.AI.AgentReads.decide/3` decides agent write proposals only; an approval of another kind answers `{:error, :not_an_agent_proposal}`.

No upgrade step: the routes come with the macro.

### Added: `member.add` on a packaged release

`<App>.Release.member_add/1` is the release form of `mix <app>.member.add`: `bin/<app> eval '<App>.Release.member_add(["linus@example.com", "--org", "<id or slug>", "--role", "member"])'`. An existing `--deploy` app copies the function from a freshly generated `lib/<app>/release.ex` (step B23 of `docs/upgrade/from-v0.1.0.md`).

### Changed: a module on the operator plane carries its own gate

On an armed host, a framework module mounted with `plane: :operator` asks for the operator role of the signed-in person and
for that operator's open impersonation session for the organisation it shows, whatever the router around it lists.

- `Samen.Web.TenantAuthz` runs `Samen.Web.Operator.Authz`'s `:require_operator` on such a mount; one with no
  `:operator_authority` label admits nobody.
- `Samen.Web.TenantActor.scope/3` answers there with the session's own actor (the operator's id and the session marker, so a
  read carries both), `:denied` without a session, and an error when the lookup failed. CSV, ICS and file routes ask the same.
- `Samen.Web.CurrentOrg.resolve/3` and `reresolve/2` give an organisation only while the session is open. A mount that names
  `target_org_id` shows that organisation and no other.
- The notification and AI pages are read-only there, and an open page is left at its next event or message once the session ends.
- The disarmed development posture is unchanged.

Upgrading an app: step D21 of `docs/upgrade/from-v0.1.0.md`.

### Changed: an account row stands for a tenant by id

- `Samen.Identity.AccountRef.of/1` is the one rule for which tenant an account in the operator console stands for: an organisation filed under none is its own tenant (its id); a filed one whose slug is a UUID stands for that tenant (the back-reference the operator's book writes); any other filed one is its own tenant. The console's billing, admin contact, ticket and activity joins, its act-as and impersonation links and the workspace directories (`Samen.Web.Operator.Reads.account_names/2`, driftwood's and pawchart's `Directory.orgs/0`) use it. A slug that is not a UUID is a display name.
- The slug of a filed organisation is written when the account is opened; `Org :update` refuses to change it, and refuses an unfiled organisation a UUID other than its own id.
- A tenant that signed up and that the book also has a filed row for is one account in the list, the page and the header tiles.
- `member.add --org` with a UUID names the organisation with that id only.
- "Open account" and "Impersonate" are offered on an account only when the host's router serves the page they lead to.

Upgrading an app: step F6 of `docs/upgrade/from-v0.1.0.md` (two read-only checks, and customers, handles or tickets that name a tenant by a text slug).

### Security: plug 1.21.0

Every lockfile that locks `plug` moves it from 1.20.6 to 1.21.0, the release the registry's advisory names as fixed
(EEF-CVE-2026-155471, the temporary directory of `Plug.Upload`). `samen_core` requires `plug >= 1.21.0`, so an app's lock
moves with it. Upgrading an app: the dependency step of `docs/upgrade/from-v0.1.0.md` names the floor.

### Added: the database and its key store belong together

The database records which key store it was bound to. On a bound database, a key directory that is a valid store of ANOTHER database (a fresh `create_master_key` directory, staging's directory, a laptop checkout) is refused by name before it can do harm. A database that is not bound yet compares nothing: it starts and serves as before until `kms.bind` binds it (or its first key does, when its vault holds no row). A copy of the bound directory is the same store: a stale copy refuses nothing, and the keys made after the copy was taken show in `kms.report` as missing, so compare with the current directory before you record a loss.

- `Samen.Kms.store_id/2` and the optional adapter callback `store_id/0`: a non-secret identity of the store, computed from its master key and revealing nothing of it. `Samen.Kms.FileBacked` implements it (the HMAC-SHA256 of a fixed label under `master.key`, hex). An adapter without it (`Samen.Kms.AwsKmsDynamo`, `Samen.Kms.InMemory`) has no binding, and every surface says "not supported".
- `Samen.Kms.Binding` and one row of the table `kms_store_binding` (the migration of a generated app and of the in-repo hosts; upgrade step B24 for an existing app). A database whose vault holds no row is bound by its first key, in the transaction of the write that makes it when there is one, provided the store holds `sys:bidx` when a blind-index value exists. Every key made for a bound database (the vault's subject keys, the blind-index key `sys:bidx`, the fleet keys) is made in the store the database is bound to: another store returns `{:error, :key_store_mismatch}` and makes no key, and a binding that cannot be read returns `{:error, :unavailable}` (so does a production build with no `:vault_repo`). The commands never change the row of a bound database; there is no re-bind and no master key rotation.
- A mismatch is refused where it matters: the production start (in `Samen.Schema.Status.checked`, after the supervision tree starts, which it stops) names the first 8 hex digits of both identifiers and the remedy (point `SAMEN_KMS_KEY_DIR` at the directory the database was bound to, or restore it); the account commands refuse in production; `kms.report` says `NOT USABLE` and lists nothing as lost, and `kms.accept_lost_keys`, `kms.reshred` and `kms.bind` refuse, in every environment. A node that has read the mismatch also writes nothing under a key it already holds: vault writes, the audit chain's subject payloads, the fleet handles and erasures (`Samen.Kms.shred/1`, `Samen.Erasure.shred/2`) return `{:error, :key_store_mismatch}` (a payload: `{:subject_key_unavailable, :key_store_mismatch}`). The node reads the binding at its start and again every `Samen.Kms.Binding.ttl_ms/0` (60 seconds) while the state can still change, with or without a probe, so a binding made after the start is learned within one TTL. Outside production a start warns, names the key directory in use and the development reset (`mix ecto.drop`, then `mix setup`). A database that cannot be read at start stops the start.
- A deployment that predates the binding (vault rows, no binding row) starts and serves as before. `/readyz` (a body line, never the status), `mix samen.doctor --db` (the row `kms_store_binding`) and the start-up log say "key store not bound"; the same places say the migration is not applied while the table is missing. Until it is bound, `kms.accept_lost_keys` and `kms.reshred` work as before with one added rule: the key store must show it holds this database's keys. A live subject's key must be present AND decrypt one of that subject's vault values (up to 1,000 live subjects are looked at; `kms.report` prints `keys present for X of N live subjects` first). With none present, `kms.accept_lost_keys` needs the extra consent `--store-holds-no-key` (a total loss); a present key that does not decrypt (another database's store) is refused with no consent that overrides it; `kms.reshred` has no total-loss form and, with no live subject, says to bind first. The order for a deployment that lost keys is `kms.report`, `kms.accept_lost_keys`, then `kms.bind`.
- `mix <app>.kms.bind` (or `<App>.Release.kms_bind/1`) without arguments is the dry run: it attests the key of every live subject and, when all are present, prints the line `--count N` with N the number of live subjects (exit 1 either way; it binds nothing). With `--count N` it binds, only when the key store is healthy, the key of every live subject is present, N is the number of live subjects (`--count 0` is refused while any subject is live) and one live value decrypts. The keys are attested page by page before the lock is taken; under the lock the ids of the live subjects are read again and must have the same digest and number (a subject written or erased meanwhile stops the run: run it again), and the row and its audit event (`key_store_bound`) are written in one transaction. With no live subject the store must also hold `sys:bidx` when a blind-index value exists, or when the database cannot say. The state is read at start and cached (a supervised refresh with a deadline and a statement timeout); no request path reads the vault.
- The test seams of the binding (`:kms_binding_reader`, `:kms_binding_before_write`, `:kms_binding_deadline_ms`, `:kms_binding_ttl_ms`) are read only where `Samen.Kms.Binding` is compiled for tests.
- The flagship probe checks that the first account binds, that another valid key directory is refused by `account.create`, the production start, `kms.report`, `kms.accept_lost_keys` and `kms.bind`, the order on an unbound database with one removed key file (report, accept, bind), and the same bind from the release binary of a `--deploy` app.

Upgrading an app: step B24 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the operator's account list shows every organisation, and "New account" works without JavaScript and invites the owner

- `/operator/accounts` lists every organisation but the operator's own: the ones the operator opened (filed under the operator's organisation) and the ones a person made by signing up (filed under none, because the `Org` `:create` action takes a name and a slug only). The list, the account's page (`/operator/accounts/:id`) and the header tiles take the same set through one filter in `Samen.Web.Operator.Reads`. `Samen.Web.Reads.page_operator!/3` reads the operator's book, plus the unfiled organisations when the console passes `include_unfiled: true`; an organisation filed under another organisation is in neither. The tenant plane's org directory (`Samen.Web.Operator.Reads.account_names/2`) lists the organisations the operator opened.
- The accounts page carries one form, "Open an account" (`<form method="post" action="/operator/accounts">` with the CSRF token), so a browser with no script opens an account; with script the same fields submit as the page's `save_new` event. Both run `Samen.Web.Operator.Accounts.open/4`, which owns the role check, the plan check, the mail check, the create and the owner invitation, and both show the message `Accounts.message/1` words. `POST /operator/accounts` (`Samen.Web.Operator.AccountController`, mounted by `samen_operator_routes/2`) derives the operator authority from the session itself: a visitor who is not an operator is sent to the sign-in path and nothing is written, an operator without a write role is refused, and the router's browser pipeline checks the CSRF token. A request with no operator person on record, a value that is not text (`form[owner_email][x]=1`), an owner address that is not an address, or an operator over the inviter limit is refused before any row is written.
- The form takes an owner email. The owner is invited by operator authority: `Samen.Identity.Invite.create_for_account/4` writes the invitation through the `Invitation` action `:create_for_account`, with the role fixed to owner. The operator person is the inviter of record (the `actor_id` of the audit rows). The write is refused unless the console vouched for the operator write role and the account is filed under the operator's organisation and has no membership of any status (`Samen.Policy.OperatorAccountTarget`). An account has one live owner invitation: the create takes the account's advisory lock, and the send's answer revokes the account's earlier live invitations. Everything after the row is the invitation flow above: the address is proved by the mailed link, the row is `pending` only after an answered send, and the operator is shown no link or token. The limits are the merged ones: `invite_inviter` (20 an hour) counts the operator person and `invite_org` (50 an hour) the invited account.
- An account whose owner invitation was not sent (the provider refused, the send was not recorded) stays, and its page (`/operator/accounts/:id`) offers "Invite an owner" while it has no member: `POST /operator/accounts/:id/owner`, or the page's `invite_owner` event, run `Samen.Web.Operator.Accounts.invite_owner_to/5`, which sends the invitation again and revokes the earlier one. Where no mail is sent the message names the server command `member.add`.
- Opening an account is audited in the transaction that writes it: `identity.account_opened` with the new organisation as subject and the operator person as actor (`Samen.Identity.AuditAccountOpened`; an account opened with no operator on record is refused), and the owner invitation's `invite_sent` row names the account.
- A deployment that sends no mail shows no owner field and says so, naming `member.add`; a posted owner address writes nothing there.
- The journey frontier of the operator strand is complete.

Upgrading an app: step B26 of `docs/upgrade/from-v0.1.0.md`.

### Changed: a new landing page

`index.html` is rebuilt around what a customer sees and what the operator's staff see: seven product screens drawn with `samen_ui.css`, a session replay that changes with who is watching, a playable reveal request, the tables that hold personal data, and a list of what Samen doesn't do yet. `site/landing/build.py` assembles it from `page.html`, `screens.css` and `screens.js`, and reads every count from the tree.

### Added: a record screen for a governed, organisation-scoped resource

`samen_records_routes(:records, <Domain>, resource: <Resource>, repo: <Repo>, labels: …)` mounts `GET /records` (`Samen.Web.Records.IndexLive`) and `POST /records` (`Samen.Web.Records.RecordsController`) in one line, on the tenant plane (naming another plane fails when the router compiles). The screen is a table of the resource's records (every public and vault-routed attribute, newest first, a keyset page of 25), a create form with the fields the resource's `:create` action accepts, and archive and restore for an archivable resource. The mount serves a resource only when it is a resource of the mounted domain, has an `org_id` attribute, is organisation-scoped, is not framework-internal and declares `keyset_sort: :inserted_at`; any other resource serves nothing. Every query of the screen carries the acting organisation (`org_id == <the organisation the sign-in resolved>`), whatever the resource's policy lets through. Reads resolve through `Samen.Api.PiiResolution` on the acting plane: clear for the organisation's own people; a read on the operator plane resolves the vault field masked (`••••`). The form is a real `method="post"` form with a CSRF token: the POST runs the same governed `:create` action as the LiveView event, the organisation comes from the sign-in (a posted `org_id` is dropped), a person below `:member` has no form and is refused on the page, the event and the POST, and a body that is not a map is an invalid-input answer. A generated app carries the line, and its authored `Vertical.Record` declares `keyset_sort: :inserted_at`. ADR-056. Upgrade guide step B25.

### Changed: a teammate joins by a mailed invitation, or by a server command when there is no mail

An invitation proves the address it was mailed to: the account goes to the person who holds the mailbox. Accepting one is one transaction with the membership, under the credential's claim lock:

- An address with no account gets a confirmed account with the password the person set. An address whose account is confirmed gets the membership and nothing else changes. An address whose account was never confirmed (with a password, or from an identity provider) is asked for a NEW password and the accept runs the reset path's own change: the password is replaced, every identity bound before is retired, every session and pending sign-in is revoked, then the membership is added. The earlier password never signs in again. The accept page says which case the link is in. Opening the link joins nobody: a confirmed account's page names the organisation and joins on its Join button (a POST), so a mail scanner that fetches the link changes nothing. An accept of an unconfirmed account also closes the LiveView sockets of the sessions it revoked.
- A send whose mail went out but could not be recorded answers `:sent_not_recorded` ("the mail was sent but could not be recorded; send it again"): the row stays `sending`, never acceptable, and can be sent again. Status writes of the invitation service (the settle of a send, the settle of a failed send, the revoke of an older row by a resend) read the row under `FOR UPDATE` and write only from the status they expect; the admin revoke is a conditional write (`status = 'pending'` in the UPDATE). A settle takes the organisation-and-address advisory lock before any row, so two resends of one address settle one after the other and exactly one token stays live; a settle that raises answers `:sent_not_recorded` like one that fails. So a settle cannot overwrite a row a resend revoked and a supersede cannot relabel an accepted row. Two creates for one address in one organisation, and two `member.add --role owner` for one organisation, run one after the other under advisory locks.
- The profile an accept writes for an account that already exists lists the registered address, so auth mail reaches the person in the new organisation.
- An invitation is pending only once its mail was sent. The row is written `sending` in the same transaction as the refusals that read the address, the mail is sent, and the row becomes `pending` (and `invite_sent` is audited) in one transaction when the send answered; a refused or failed send leaves `send_failed` and audits `invite_send_failed cause=<cause>`; a process that dies in the send leaves `sending`. Neither state can be accepted. The inviter is never shown the link.
- Each cause has its own message: no mail service declared, none configured, the provider refused, the rate limit, an address that already is a member, a suspended member, an address already invited (with a Resend button). Resend revokes every earlier live token of the address when the new send is answered. A suspended member is never put back by an invitation: it is refused at send and a token of such a person is refused at accept.
- Rate limit: 20 sends an hour per inviter (`invite_inviter`) and 50 per organisation (`invite_org`), counted on the shared `Samen.Web.RateLimit`.
- Two joins of one credential into one organisation, from an accept and a server command in any mix, write one membership: both take the claim lock a proof takes.
- A deployment that sends no mail (`:mail_declared_none`) shows no invitation form (settings and onboarding), the posted request does nothing, and the administrator adds people with `mix <app>.member.add <email> --org <slug-or-id> --role <role> [--password-stdin]`: a new address gets an account that belongs to that organisation only (a generated password printed once), a confirmed account gets the membership, an unconfirmed one is refused with the `account.password` line, a suspended membership is refused. It grants any role below `owner`, and `owner` only when given explicitly to an organisation with no active owner. The audit rows say `by=server_command`.
- Two tokens for one address that has no account yet are serialized on the address: the second finds the account the first made and joins it (its password is not used), or, if it read the address just before the first committed, is refused with `{:error, :address_taken}` (the page says to open the link again; nothing was written and the invitation stays pending).
- The invitation accept needs the identity resources `auth_token`, `user_identity` and `session` in its `mods` for the unconfirmed case (else `{:error, :identity_mods_missing}`, nothing written).

Upgrading an app: step B22 of `docs/upgrade/from-v0.1.0.md`.

### Added: the key store commands on a packaged release

A packaged release has no Mix, so the commands that record a key lost for good are functions of `<App>.Release` too.

- `<App>.Release` has `kms_report/1`, `kms_accept_lost_keys/1` and `kms_reshred/1`: `bin/<app> eval '<App>.Release.kms_report([])'`. Each takes the arguments of its mix task (`mix <app>.kms.report`, `.kms.accept_lost_keys --count N --set DIGEST`, `.kms.reshred --count N --set DIGEST`) as a list of strings and runs the same `Samen.Kms.Reconcile.command/4` after the same boot (`Samen.Identity.AccountBoot.run_command!/4`: a one-off `eval`, the repo and the key store only, a refusal on a node that serves). The exit codes are the mix tasks'.
- The next-step line a command prints is in the form of the command that printed it: the `mix <app>.kms.accept_lost_keys --count N --set DIGEST` line under Mix, the `bin/<app> eval '<App>.Release.kms_accept_lost_keys(["--count", "N", "--set", "DIGEST"])'` line on a release (`Samen.Kms.Reconcile.command/4` takes `form: :release`).
- The deploy runbook of a generated app shows the release form. The flagship probe runs `kms_report` from the built release of a `--deploy` app on a healthy key store and after one subject's key file was removed, and runs a wrong count, another set and a missing argument (exit 1, nothing written), the exact line and the same line again.

Upgrading an app: step B21 of `docs/upgrade/from-v0.1.0.md`.

### Changed: the slow CI driver self-test cases are several short cases

`scripts/ci_test.sh` runs the cases C1, C2, C7, SABNEW, RECHUNK, GENDEPS, KILLWAIT and GROUPKILL as 26 cases (C1INT, C1ORPH, C2DEF, C2MISC, C7B, C7DB, SABNEWREFUSE, SABNEWKEPT, SABNEWTREE, RECHUNKMOD, RECHUNKEMPTY, GENDEPSKEY, GENDEPSSTORE, GENDEPSCORRUPT, GENDEPSCORRUPT2, GENDEPSRACE, GROUPKILLRERUN, KILLWAITLOUD and the originals), each its own `Samen.Meta.CiDriverGuardTest` test, and each takes under 10 seconds on its own.

- A fake step that has to be running when the test acts on it waits for a file the test creates; the interrupted step of C1INT and the long step of C1ORPH release on that file.
- The driver's SIGTERM grace is the seam `SAMEN_CI_TEST_TERM_GRACE_S`, set once per case, and the bound the test waits for the driver's exit is derived from it.
- The per-item cost and the shard targets of the C1 re-chunk scenario are scaled by one factor.
- `scripts/sabotage_tooling_test.sh` takes `new-counts`, `new-refusals`, `new-refusals-b` and `new-tree` besides `new`; `scripts/sabotage_lanes_test.sh` takes `A` or `B`; with no argument each runs everything.

### Added: the first operator and the first account on a packaged release

A `--deploy` app built as a release (`MIX_ENV=prod mix release`) has a key store that can encrypt and one command per account action, so a person who deploys it makes the first operator and the first account without Mix and without mail.

- `config/runtime.exs` of a `--deploy` app selects the file-backed key store (`Samen.Kms.FileBacked`), whose directory is `SAMEN_KMS_KEY_DIR`. The app and every account command refuse to start while the variable is unset or the directory is not usable, naming `SAMEN_KMS_KEY_DIR` (`Samen.Kms.assert_prod_adapter_ready!/2`). `SAMEN_KMS_KEY_ID` and `SAMEN_KMS_REGION` are no longer read.
- `<App>.Release` has `account_create/1`, `account_password/1`, `demo_account/1` and `operator_create/1` next to `migrate/0`: `bin/<app> eval '<App>.Release.operator_create(["ada@example.com"])'`. Each takes the arguments of its mix task as a list, runs `Samen.Identity.AccountBoot.start!/3` and the same `Samen.Identity.AccountCommand` function, prints a generated password once to standard output, and ends the process with the command's exit code when it is not 0. A message that names a next step names the release form (`bin/<app> eval '<App>.Release.account_password([...])'`) there and the mix form for the mix tasks (`opts[:form]` of `Samen.Identity.AccountCommand`: `:mix`, the default, or `:release`). `Samen.AccountCreateReachTest` scans the release template with the task templates.
- A release command is run as a one-off `bin/<app> eval` (`RELEASE_COMMAND` is `eval`): `Samen.Identity.AccountBoot.run_command!/4` ends the VM with the command's exit code when it is not 0. Called any other way, or on a node where the host application is already started (`remote`, `rpc`), nothing runs and the VM is not halted: the refusal is printed through the caller's group leader and raised, so `rpc` shows it and exits non-zero while the node keeps serving.
- `Samen.Kms.KeyDir.check/2` refuses a key directory inside the application's code root (`:code.root_dir()` and `RELEASE_ROOT`; rule `:code_root`): a new release replaces that tree.
- The deploy runbook (`docs/runbooks/deploy.md` of a generated app) has a section "Make the first operator and the first account", the key directory as Operator TODO 1 (storage that outlives a redeploy, one directory per deployment, outside the release) and the key-store check `bin/<app> eval 'Samen.Kms.assert_prod_adapter_ready!()'` in "Verify fail-closed". `scripts/fleet-status.sh`, `docs/runbooks/alerts.md` and `docs/runbooks/secrets-rotation.md` describe the key directory.
- The flagship probe generates a `--deploy` app, builds its release and runs the commands from the binary against a throwaway Postgres cluster with TLS.

Upgrading an app: step B23 of `docs/upgrade/from-v0.1.0.md`.

### Added: the person who runs the deployment can sign in to the operator console

On a generated app with sign-in enforced (production), the person who runs the deployment makes the first operator with one command, signs in with the normal sign-in page and lands on `/operator/accounts`. Nobody else reaches the console.

- `mix <app>.operator.create <email> [--password-stdin]` makes the operator organisation when it does not exist (the id `config :<app>, :operator_org_id` names), then, for an address with no account, an account that is a member of the operator organisation (role owner) and of no other, with a generated password printed once or the first line of standard input. For an address that already has an account it adds the membership alone: the password and every other membership stay, and it says so. An address that already is an operator (an owner or admin of the operator organisation) is told so and nothing changes (exit code 0); an account whose address nobody proved (with a password or without one), and an account whose membership of the operator organisation is suspended, are refused with one line and nothing changed (exit code 1). The open sessions of an existing account reach the console at their next request, with no new sign-in. A bad address, a weak password and a missing operator organisation id are refused with nothing written (exit code 1). No invitation, no mail and no token are involved; the audit rows say `by=server_command`. It is the account commands' own mechanism (`Samen.Identity.AccountCreate` with `into: %{org:, role:}`, `ensure_org/3` and `join/4`, `Samen.Identity.AccountCommand.operator_create/4`, `Samen.Identity.AccountBoot`), runs from the app's checkout like them (on a `--deploy` app the key store must be in place first), and no web path calls it (`samen_core/test/account_create_reach_test.exs`).
- Operator authority is one function, `Samen.Web.Operator.Authz.operator_org_member_role/3`, wired as the generated `:operator_authority` (config and operator mount label). Armed, a person has it only through an active owner or admin membership in exactly the organisation `:operator_org_id` names; a membership in any other organisation, a role below admin, an operator organisation that is not configured and a session that carries only the legacy `samen_current_user` key give none. It is read at every request and again before each event, patch and server-driven message of an open console page, so a removed or demoted membership stops the next request or action (the page is redirected to sign-in and the event does not run). `Samen.Web.AuthGate` (the generated router's `namespace:` option) and `Samen.Web.Operator.Authz` read the same principal the tenant pages resolve (the framework sign-in session); a host that brings its own sign-in and names no Identity namespace on its operator mount keeps the legacy key it sets. Unarmed (development, test) the seam is the named dev grant.
- After sign-in a person whose only organisation is the operator organisation lands on `/operator/accounts`; a person with a tenant organisation too keeps their tenant landing and has an "Operator console" link on `/home`, and the console's sidebar has a "Your workspace" link back.
- The operator console's sidebar footer is `Samen.UI.account_footer/1` for a person signed in through the framework session: name (read on the plane of the actor: clear, `••••` on an operator plane), role, organisation and a Sign out form.
- The flagship probe's journey step O1 runs the literal command, signs in with the printed password and lands on the console (an owner of an organisation is refused); the operator's crawl (C3) starts at the console and passes. Step O2 fails as declared: the operator's account list does not show an organisation that signed itself up.

Upgrading an app: step B20 of `docs/upgrade/from-v0.1.0.md`.

### Added: record a lost key store key for good, and finish an erasure whose key is gone

`Samen.Kms.Reconcile` (server commands only; the reach scan `Samen.AccountCreateReachTest` refuses any web, API, MCP or automation source that names it) lets an operator see what the key store and the data disagree about, record keys as lost, and
re-shred a key that came back. A generated web app has three tasks, which start only the repo and the key store (`Samen.Identity.AccountBoot`) and refuse where the server's start check refuses:

- `mix <app>.kms.report`: read-only. Lists, by id only, the subjects whose vault rows are live while a healthy key store that is there has no key for them; the subjects the store could not answer for; how many subject keys are recorded lost;
  subjects recorded lost for which a key is present now (it does not say whether that key is the original or one made for new data); and erased subjects whose key file came back. It prints the number, a digest of the listed set and the exact
  command to run. A store that is unhealthy, unknown or not there (no `master.key` or `subjects/`, in any environment) lists nothing as lost and says so. A tombstoned key is erased, not lost.
- `mix <app>.kms.accept_lost_keys --count N --set DIGEST`: acts only when N and DIGEST equal the number and the digest of the set the command computes inside its run, under a transaction-level advisory lock; any other number or digest, or either
  missing, changes nothing, prints the computed number, digest and ids and the exact command, and exits 1; a second run at the same time changes nothing and writes no audit event. When it acts, in one transaction the live rows of those subjects
  become `key_lost` (ciphertext and every other column untouched; nothing is decrypted or re-keyed; a write that touches other subjects than the computed ones is rolled back) and one audit event (`keys_recorded_lost`, `by=server_command`)
  records the count and the ids. A second run computes 0 and changes nothing. A subject recorded lost for which a key is present later is listed as its own class and nothing acts on it.
- `mix <app>.kms.reshred --count N --set DIGEST`: the same consent rule; shreds again (tombstone first) the key of each subject whose erasure completed as `shredded` or `key_lost` and whose key file is present again, with one audit event (`keys_reshredded`).

A run reads, in keyset pages of 500 subject ids, every subject with live vault rows, every subject recorded lost and every subject with a completed erasure report (one `attest` each, plus a key-presence check and a vault-state query for the erased ones); it keeps at most 1,000 ids per class, stops reading a class when more exist, and the report says so. Both commands refuse on a key store that is not usable.

- An erasure of a subject whose rows are `key_lost` completes instead of staying refused: every arm that does not need the key runs, the vault rows are sealed, and the report outcome is `key_lost` (the `kms` tier state is `key_lost`, derived-summary
  invalidation is `unavailable` with the reason `key_recorded_lost`), never `shredded` or `absent`. When the app wrote new data for the subject under a new key in between, the new key is tombstoned and every row is sealed, and the outcome is still `key_lost`: the `kms` tier records the tombstone and `key_lost_rows` (how many rows were under the key recorded lost), and derived-summary invalidation is `partial` (withdrawn for the key that exists, not for the one recorded lost). A subject with any earlier `key_lost` erasure report stays `key_lost` on every later erasure, even when no row is left to count; `Samen.Erasure.erased?/2` stays `false` for it and `Samen.Erasure.key_lost?/2` (which reads every report, not the latest) is `true`. The post-shred oracle's `kms_attestation` check answers with one
  named violation ("key recorded lost on <date> ... not destroyed by this system") and no pass: a copy of the key may exist outside the store.
- `Samen.Vault.reveal/3` answers `{:error, :key_lost}` for a `key_lost` row and `{:error, :shredded}` for a sealed row before any key is touched, whatever the store answers (a restored key file does not read erased data); a PII write for a subject whose rows are all sealed is refused (`{:error, :shredded}`) even when its key file is back. Webhook delivery discards a signing secret whose key was recorded lost, and a data-subject export shows `[key lost]` for such a value; `Samen.Api.PiiResolution` shows the field masked, not as a failed read.
- `mix samen.doctor --db` shows a `kms_recorded_lost` row (`N subject keys recorded lost`), `/readyz` adds the body line `kms_keys: N subject keys recorded lost` (the HTTP status does not change; the probe reads a cached count that a background refresh with a statement timeout and a deadline keeps, so a slow or failing read never blocks or fails a probe, and the line says `UNKNOWN` after a failed refresh) and the server logs one
  line at start with the count (never ids), written from a background task. Each shows nothing while none is recorded.

Upgrade step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) B21.

### Changed: the key store says whether it is healthy, and when an erasure is complete with respect to its backups

The file-backed key store (`Samen.Kms.FileBacked`) pins what the start-up check verified: the directory and its `master.key`, compared by device and inode number for the life of the running node.
`Samen.Kms.FileBacked.store_status/1` (the optional `Samen.Kms` callback `store_status/0`) says whether the store can be vouched for: the directory and its master key are the pinned ones, `master.key` is a regular 32-byte file and
`subjects/` is a directory. The callback is read-only. A development store that does not exist yet is created by its first use, and a development store that holds subject keys does not get a new master key.

- An unhealthy store answers `{:error, :unavailable}` to `attest`, `shred`, `unwrap`, `generate_subject_key` and `list_active_subjects`, and `true` to `key_material_present?`: a store that cannot be vouched for does not report a
  key absent or destroyed. Causes: `:directory_replaced` (another directory, or another `master.key` file, is at the verified path), `:directory_missing`, `:master_missing`, `:master_wrong_size`, `:subjects_missing`, `:unreadable`.
  `generate_subject_key` and `shred` check the store's identity before and after the write, and answer `{:error, :unavailable}` when the second check fails. A verification that cannot read the identity of the directory or its
  master key does not pin and answers `{:error, :unreadable, message}`.
- `/readyz` answers 503 `kms: FAIL <cause>` when the running node finds its store unhealthy: an absent probe subject in a replaced or empty store is not reachable. `mix samen.doctor` runs in its own process, with no pin: its `kms` row
  says `NOT READY: <cause>` for a configured key directory whose `master.key` is not 32 bytes; in a production build also for one with no `master.key` or no `subjects/`; in development also for no `master.key` beside subject keys. A development directory with no subject key and no `master.key` reads as created on first use. It reads the directory without writing to it. A directory replaced or renamed under a
  running app is found by the running node (`/readyz`, the key store's own answers).
- A production `FileBacked` does not claim its backups are excluded: `backups_disabled?/0` is `true` outside production and `false` in production. `Samen.Vault.backup_exposure/2` says when an erasure is complete with respect to
  those backups, from the retention the operator declares with `config :samen_core, :kms_key_backup_retention_days` (a non-negative number of days): `:complete` once `destroyed_at` plus the retention has passed, `{:pending, expiry}` before
  it, `:retention_not_declared` when none is declared. Erasure is immediate for live decryption and complete at backup expiry. The post-shred oracle checks `backup_pitr` and `kms_attestation` pass once the retention has passed and
  otherwise report `not complete until <timestamp>` or `retention not declared`.
- An erasure whose key is missing from the key store while the person's vaulted data is live answers `{:error, {:kms_key_missing, live_rows}}`, in development as in production. When the key goes missing after the erasure recorded
  its resume marker, the marker stays and nothing is sealed. A subject with no vaulted data is erased and reported as `absent`.
- The wrong-key scan of the post-shred oracle answers `{:error, :unavailable}` (a violation) when a live key it must try cannot be read.

Upgrade step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) B18.

### Added: a generated web app mails sign-up, notice, reset and invitation mail through Postmark in production

A production build of a generated web app, given `POSTMARK_SERVER_TOKEN` (the Postmark server token) and `MAIL_FROM` (the "from" address), sends the sign-up code and link, the "account exists" notice, the password-reset link and the
invitation, as text and HTML, to the address the person registered with. `MAIL_PROVIDER=none` (exactly `none`, with neither Postmark variable set) starts the app with no mail provider instead: every send answers
`{:error, :adapter_unconfigured}`, no sign-up, reset or invitation mail is sent, `config :samen_core, :mail_declared_none, true` is set and `mix samen.doctor` reports `mail: declared none`. Exactly one of the two states is accepted;
nothing set, only one Postmark variable, `none` together with a Postmark variable and any other `MAIL_PROVIDER` value refuse the production start, each with its own sentence naming the variables at fault and both ways out
(`config/runtime.exs`; values are trimmed and a whitespace-only value is unset; an unknown `MAIL_PROVIDER` value is not printed). An app that configures a provider itself keeps it and does not add this block.
**`PHX_HOST`, the public hostname, is a production requirement of every generated web app** (every generated web app refuses a production start without it): it is the endpoint's URL and the base of every mail link (`https://<PHX_HOST>/verify/...`), and the
generated README lists everything a production start needs. Development and test keep the local sink.

- A send's content is separate from the provider's configuration. `Samen.Delivery.Chokepoint.send/2` takes `:content` (`:subject`, `:text_body`, `:html_body`, `:action_link`, `:resolve_recipient`) and merges it onto the provider it
  resolved, from `config :samen_core, :delivery_provider` or from the per-worker config alike. `AuthMailer`, the digest, the lifecycle mail, the CSAT survey and the sequence steps pass their rendered content that way; a provider that is not
  the local sink therefore receives it. An app that wired a provider through the per-worker `adapter:` / `adapter_config:` keys keeps working. A sequence step's plain-text body is sent as text, and as HTML escaped in paragraphs with line breaks.
- Auth mail goes to the registered address, read from the account's first profile that lists it (`Samen.Identity.MailRecipient`): the profiles of a credential are walked in order of creation, then id, one revealed at a time through
  `Samen.Api.PiiResolution` on the send plane, and the first address whose blind index is the credential's own `email_bidx` is the recipient, trimmed; a later profile is not decrypted. An account none of whose profiles lists the registered
  address receives no auth mail and each attempt leaves a warning for the operator (`{:error, :recipient_unresolved}`). For an invitation it is the invitation's own address, trimmed. A `:resolve_recipient` in a host's provider config does
  not apply to auth mail. `AuthMailer.dispatch/2` takes the identity modules as `mods:` (`Confirm`, `Reset`, `Invite` and the account controller pass theirs; `ConfirmCode.mods/2` and the reset request carry `:user`).
- The answer of a password-reset request, of a resend of the confirmation and of a sign-up (its verify mail and its "account exists" notice) has the same status, location and body whether or not the account exists, and does not wait on the mail provider: the mail is
  sent after the answer by a child of `Samen.Delivery.TaskSupervisor` (started by `samen_core`, at most 200 sends in flight; a send past that is dropped and reported; the raw token and code stay in that process's memory; a mail whose send is running when the node stops is not sent, and the person asks again). A send that fails, raises or exits reaches nobody and is reported by name
  (`:auth_mail_dispatch`, no address, token, code or provider text). Invitations are sent in the inviter's request, whose answer depends on the result. Every failed auth send leaves one warning with the context, the subject id and the
  failure's tag. `config :samen_core, Samen.Delivery.AuthMailer, async: false` sends inline (the test configs of this repository and of a generated app set it).
- `SamenPostmark.Provider` sends `HtmlBody` when the content has one, and a send with no subject or no text body is `{:error, :no_content}`: no placeholder text is mailed. Its errors are an allowlist: `{:postmark_error, status, error_code}`,
  `{:unexpected_response, status}`, `{:transport, reason_atom}`, `{:throttled, seconds}`; no provider text, request or recipient is in a returned term, and the adapter logs nothing.
- `mix samen.smoke.postmark` sends the rendered verify mail through the chokepoint with Postmark's test token (`POSTMARK_API_TEST`; nothing is delivered) and refuses to run where the app configures a delivery provider.
- A `--deploy` image copies every path dependency (`samen_postmark` included).
- `docs/guides/byo-esp.md` names only keys the code reads and has a "Postmark in production" section; the deploy runbook lists the variables.

The marketing send worker, the notification email worker, the send-email automation action, the chat escalation and the support reply handler hand the provider its configuration only. They mail through a provider once the app gives
them content and a recipient resolver: with no `:resolve_recipient` in the config `SamenPostmark.Provider` answers `{:error, :not_implemented}`, and with one but no subject and text body `{:error, :no_content}`. `samen_resend` and
`samen_ses` send plain text, with placeholder text for a send that has no content. Delivery to a real inbox is not tested (it needs a server token).

Upgrade step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) B16.

### Added: an account without a mail service, and a demo account

A person who runs the server makes a ready-to-use account, or sets a password, with a command, with no mail service and no code step. No web page, API route, MCP tool or automation calls these functions; a test scans the source for it (`samen_core/test/account_create_reach_test.exs`).

- `Samen.Identity.AccountCreate.create/3` writes the organisation, user, credential (the password hashed by `Samen.Auth.Hasher`), owner membership and the proof of the address in one transaction. The rows are `Samen.Identity.Register`'s own (`create_records/6`) and `verified_at` is set by `Samen.Identity.Confirm.prove/3`, the one proof, so the first sign-in asks for no code. The organisation is marked onboarded. An address that already has an account is refused and nothing is written. The audit row `identity.auth.account_created by=server_command` is written in the same transaction; the proof's own `identity.email_verified` row follows the commit.
- `mix <app>.account.create <email> [--name N] [--org ORG_NAME] [--password-stdin]` generates a password of 24 characters and prints it once with the email and the sign-in path, or reads the first line of standard input (pipe it in: there is no prompt, and never an argument) and applies the sign-up password rule. It exits with 1 and one readable line for an address that is taken, a weak password and a bad address.
- `mix <app>.account.password <email> [--password-stdin]` sets a new password for an existing account through `Samen.Identity.Reset.change_password/4`, the password change a completed reset ends in; the audit row is `identity.password_reset by=server_command` (the mail reset's own row has no detail). On an address that was not confirmed it confirms the address and removes its second factor, as a completed reset does (the administrator who runs it vouches for the address); a confirmed account keeps its second factor. Every session of the account is revoked; a page that is open stays connected until it next loads, because the command runs apart from the server. An unknown address is refused with exit code 1.
- `mix <app>.demo.account` is the create function with `demo@example.com`, "Demo Owner" and "Demo Company" and a generated password, printed once. A second run says the account exists; `--new-password` sets a new password through the same password change. It acts only on an account a server command created: an account that holds the demo address and was made another way is left alone (exit code 1). A generated app's `mix setup` creates and migrates the development database and runs `mix <app>.demo.account --setup`, which acts in development only (the environment is read through a reader seam, and counts as production when Mix is absent). In a production build the command runs only when it is called, and prints one more line: the account is a normal owner account, to remove or re-password before real use. No password is written in the repository, the templates or the seeds.
- The three commands start only the repo and the key store (`Samen.Identity.AccountBoot`), never the application's supervision tree, endpoint or job queues. The tasks read `config/runtime.exs` and refuse where the server's boot would refuse (`Samen.Kms.assert_prod_adapter_ready!/2`); a packaged release runs the same commands as functions of `<App>.Release` (see "Added: the first operator and the first account on a packaged release").
- `config :samen_core, :mail_declared_none, true` (a generated app sets it with `MAIL_PROVIDER=none`) (default `false`; `Samen.Delivery.MailDeclaredNone`): the sign-up page and the "forgot password" page say that this deployment sends no mail and that the administrator sets accounts and passwords, and show no form; the sign-up page and the code page offer no new link or code; `POST /signup`, `POST /reset`, `POST /verify/resend` and `POST /verify/code/resend` create, mint and send nothing. With the flag false every page and answer is unchanged. Invitations are not covered.

Upgrading an app: step B19 of `docs/upgrade/from-v0.1.0.md`.

### Added: the framework's signed-in pages show who is signed in and can sign out; navigation links only pages the router serves

On the sidebar of the framework's signed-in pages the footer now shows the person's name, their role and their organisation, with a **Sign out** button. The pages are the CRM, billing, support, marketing, notifications, files, work,
flags, automation, settings, search, csv import, AI, chat and analytics pages, driftwood's broker page and pawchart's clinic page, and a generated app's `/menu`. The button is a `POST` form that carries the CSRF token (a `POST` without it is
refused with 403 and changes nothing; a `GET /logout` still changes nothing) and posts to the router's own sign-out route, so auth routes mounted under another path are followed. The home page and the setup wizard, which have no sidebar, carry the same form
(`Samen.UI.sign_out_form/1`). The operator console's sidebar shows the same footer for a person signed in to it (see "the person who runs the deployment can sign in to the operator console" below).

The old static user chip is gone from those sidebars; they all render `Samen.UI.account_footer/1`. The values are the signed-in person's own: the role is resolved through the same membership resolver the write scopes use (`CurrentOrg.resolve_actor/3`), the
organisation comes from the Identity `Org` row, and the name from the person's own `User` row through the settings read layer, so it is clear on the tenant plane and `••••` on an operator plane. They are read once when a page mounts and when the
organisation or the person changes (a hook `Samen.Web.Live.assign_mount/2` attaches), never on an unrelated re-render; a failed read leaves "Signed in". A person invited into an organisation has no name on record, so the footer says "Signed in" for them. A host
that does not enforce sign-in has nobody to sign out: it shows the chip the host labels (`user_name`, `user_role`, `user_initials`) and no form.

Navigation names only what the page's router serves, at the path its route really has. The sidebars, the search box and the home page read one table per router (`Samen.UI.Routes`, built from the router's routes once and kept until the router is recompiled): a surface is mounted when the router routes its page, and is linked at that route's path, so a surface mounted under `/app/...` is linked there. The sign-out form posts to the router's own sign-out route, and a router with none gets the footer without a form. A render that has no router (for example a view `live_render`ed from a controller) shows no module links and no form. The search box shows only when `/search` is routed. `/home` lists every mounted framework surface (the eight navigation groups, and files, work, flags, AI, chat and analytics), so a person reaches the product from the page sign-in lands on. The billing usage and settings pages derive their link prefix correctly when the billing mount has a multi-segment path. The generator emits `spine_sessions: true` beside `spine_totp: true`, so
the Settings page's sessions section and its copy are true for a generated app. The flagship probe's journey now passes the whole tenant strand (step T14: sign-out needs the CSRF token, ends the session, the old cookie is refused, a `GET /logout` changes nothing) and
crawls from `/home` as the owner and the teammate (step C1: a redirect chain is followed for up to three hops, and a redirect to sign-in, a 404 or 500, a loop or reaching the page cap fails); the operator's crawl is a separate step (C3), which starts at the operator console. An upgraded app takes the change with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step B17.

### Changed: an identity provider's unverified email holds no address

A new sign-in through an identity provider takes an address only when the provider confirmed it (`email_verified` is `true` or `"true"`), or when the provider is declared `trust_email`. Otherwise it provisions and links nothing: no
organisation, user, credential, membership or identity is written, and the browser goes to `/login?error=email_unverified`, which says "Your identity provider did not confirm your email address. Sign up with a password, or ask your
administrator." The answer is the same whether or not an account holds the address and whether or not the provider may sign people up. "Confirmed" means `verified_at` is set, by mail or by a provider's confirmed claim.

- A provider entry takes `trust_email: true` (the boolean; default `false`; `"true"`, `1` and every other value are off) for a directory the operator controls that never sends `email_verified`: its absent or null claim counts as confirmed,
  for linking and for provisioning alike; an explicit `false` never does. `signup:` is read the same way. Both options are read where the provider config is read: the mount's `oidc_config:`, else `config :samen_web, Samen.Web.Auth.Oidc,
  providers: ...` (`Samen.Web.Auth.Oidc.provider_option/3`).
- An account created earlier without a confirmed address keeps signing in through its identity until the address is proved. A proof (the mail link, the code, a completed password reset, or a sign-in through a provider identity that is not bound to the account yet and whose claim is confirmed) is one event, `Samen.Identity.Confirm.verify_credential/3`: it runs once per credential and retires, in one transaction, every identity bound before it, every session and pending second-factor sign-in that has not been completed, and, for an account
  without a password or on a reset, the second factor. A proof by the code or the link on an account with a password keeps its second factor. API keys an account created are not touched. The socket notice of the revoked sessions goes out
  after the transaction commits. One audit row, `identity.address_proof_retired`, records what went.
- A verified claim on an account with no password and no confirmed address proves the address, replaces the earlier identity with the new one and signs the person in. An account with a password that is not confirmed is still not linked.
- A session or second-factor step for an identity sign-in starts only while the identity row still exists (read again under a share lock in the transaction that starts it).
- The confirm page of an account with no password says: Sign in with your identity provider, or set a password with "Forgot password". The code page of a marker whose account is already confirmed sends to sign-in.
- `Samen.Identity.Confirm` and `Samen.Identity.Reset` options require `:user_identity` and `:session` (the mount's resources) besides `:credential`, `:auth_token` and `:repo`; without them the call answers `{:error, :identity_mods_missing}` and
  changes nothing. The optional `:on_sessions_revoked` hook receives the digests of the revoked sessions.

Upgrade step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) B15.

### Security: decimal 3.2.1, hpax 1.1.1, mint 1.12.0

`decimal` moves from 3.2.0 to 3.2.1 in all 16 lockfiles that lock it (the release that carries the fix for EEF-CVE-2026-137152), `hpax`
from 1.1.0 to 1.1.1 in the 7 that lock it (EEF-CVE-2026-144493, EEF-CVE-2026-139970, EEF-CVE-2026-129527) and `mint` from 1.11.0 to
1.12.0 in the 5 adapter packages that lock it (EEF-CVE-2026-144982, EEF-CVE-2026-144881, EEF-CVE-2026-143856, EEF-CVE-2026-142018,
EEF-CVE-2026-140329, EEF-CVE-2026-134902). No other package changes. The floors are `decimal >= 3.2.1` in `samen_core`, `hpax >= 1.1.1`
in `driftwood`, `pawchart`, the five adapters and the generated-app `mix.exs` templates (and their golden files), and `mint >= 1.12.0` in the
five adapters. `scripts/dep_audit` passes for all 17 mix projects (671 locked packages, no advisories, no retired packages). An app built on
Samen takes the releases with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Changed: a new person confirms the email by a six-digit code before the first sign-in

After `POST /signup` the browser goes to `GET /verify/code`, a server-rendered page (plain forms, CSRF tokens, no JavaScript needed) that says "We sent a code to" the address typed in that session, takes the code
(`inputmode="numeric"`, `autocomplete="one-time-code"`), and offers "Send a new code" and "Use a different email". The one mail carries the code and the `/verify/<token>` link, and says the code is valid for 15 minutes; its subject does not
contain the code.

- The code is six decimal digits from the system's cryptographic random source (every code equally likely), minted with the link by `Samen.Identity.Confirm.mint/3` and stored only as the SHA-256 digest of the credential id and the code. A code
  lives 15 minutes and takes at most 5 attempts per row, counted atomically in the durable `Identity.LoginFailure` table; the 5th wrong attempt revokes the row. An account also takes at most 50 comparisons of a guess with a live code per
  24-hour window (a fixed window; kind `:confirm_code_account`, kept under the credential id and the password fingerprint of the marker the browser holds, for real and decoy markers alike, so a new password starts a fresh budget): once those
  are spent nothing is compared until the window ends, whatever is typed. That is at most 50 wrong guesses per window per account, by a browser that proved the password. The link in the mail is not counted against this limit.
  When a row or the account is locked the code page says "Too many tries. Use the link in the mail we sent you, or ask for a new code." and carries a "Sign in" link.
- Using the code or the link ends the other. A new code or link ends the pairs minted before it, in the order of the mint instant (microsecond precision) and then the id: of requests made at the same instant exactly one pair works.
  `Identity.AuthToken.inserted_at` is now `:utc_datetime_usec`; an existing app runs one migration (upgrade step C12).
- Sign-up and a wrong password give the same answer for a new address, a confirmed account and an unconfirmed account: the same page, status codes, redirects, wording and 5-attempt cap, and only the credential a sign-up created gets a marker in
  the session that can verify. That marker is bound to the password it proved: after a password reset it no longer verifies. The right password of an unconfirmed account is described next.
- A right code signs the person in through the same step a right password takes (two-factor step-up, landing path, remember-me); the link opened on another device confirms and signs in nobody.
- An account with a password whose address is not confirmed has no session: its right password sends the person to the code page and mails a new code; a session or remember-me cookie it already holds is treated as signed out until the
  address is confirmed (an earlier session on another device works again once it is), so the person signs in through the code page; the OIDC sign-in of such an account starts no session and shows what to do. An identity-provider identity is not
  linked to such an account. Accounts created through an identity provider (no password) are not changed by this.
- An API key authenticates by the key itself: a key an account created stays valid, whether or not the account's address is confirmed, until an administrator of that organisation removes it on the organisation's API-key page
  (`Samen.Web.Settings.ApiKeysLive`, administrators only).
- The erasure purge of an account also removes its compare counters.

Upgrade steps: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) B14 and C12.

### Security: nimble_csv 1.3.1 in the vault spike

`spikes/s05_vault` moves `nimble_csv` from 1.3.0 to 1.3.1, the release that carries the fix for EEF-CVE-2026-143855, with the floor
`>= 1.3.1` in its `mix.exs`. No other project locks the package and no other package changes. `scripts/dep_audit` passes for all 17 mix
projects.

### Security: Phoenix 1.8.18

Every lockfile that locks `phoenix` moves it from 1.8.17 to 1.8.18, the release that carries the fix for EEF-CVE-2026-121807. No other
package changes. The floor is `>= 1.8.18` in `samen_web`, `samen_core`, `demo`, `driftwood`, `pawchart` and the two generated-app `mix.exs`
templates (and their golden files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen takes the release with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Changed: ash_phoenix 2.3.27

Every lockfile that locks `ash_phoenix` (`samen_web`, `driftwood`, `pawchart`) moves it from 2.3.25 to 2.3.27, the release the registry's advisory for ash_phoenix names as fixed (EEF-CVE-2026-149224). Nothing else in any lock moves. `samen_web` requires `ash_phoenix >= 2.3.27`, and the hosts take it through `samen_web`. `scripts/dep_audit` passes for all 17 mix projects. An app that uses `ash_phoenix` moves its lock with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Changed: Postgrex 0.23.1

Every lockfile that locks `postgrex` moves it from 0.22.4 to 0.23.1, the release the registry's advisory for postgrex names as fixed (CVE-2026-151446, "Enforce require channel binding"; 0.23.0 is retired for security). Nothing else in any lock moves. `samen_core` and the six spikes pin `postgrex == 0.23.1`, and the generated apps and the hosts take it through `samen_core`. `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen moves its lock with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Changed: Ash 3.42.1

Every lockfile moves `ash` from 3.40.1 to 3.42.1, the release the registry's advisories for Ash name as fixed, and `phoenix_live_view` moves from 1.2.16 to 1.2.17 for the same reason. Ash 3.42 needs Ecto 3.15, so `ecto` and
`ecto_sql` move to 3.15.0 (`samen_core` pins `ecto_sql == 3.15.0`), and the packages that ride along (`plug`, `yaml_elixir`, `phoenix`, `websock`, `websock_adapter`, `bandit`) move to their current releases in the projects that lock them. The exact Ash pin is
`== 3.42.1` in `samen_core`, `samen_web`, the spikes and the three generated-app `mix.exs` templates, and the `phoenix_live_view` floor is `>= 1.2.17` (and their golden files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen updates its
own Ash pin and floor with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Security: phoenix_live_view 1.2.16

Every lockfile that locks `phoenix_live_view` moves it from 1.2.15 to 1.2.16, the release that carries the fix for EEF-CVE-2026-144442. No other
package changes. The floor is `>= 1.2.16` in `samen_web`, `demo`, `driftwood`, `pawchart` and the two generated-app `mix.exs` templates (and
their golden files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen takes the release with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Changed: the double sweep extracts its baseline from an archive file

`scripts/double-sweep.sh` writes the archive of the base commit to a file (`git archive --format=tar -o`) and then extracts it, so each of
the two commands has its own exit status. `scripts/sabotage new` reports a double sweep that could not run (exit 2) as that, with the
sweep's own reason, separately from a patch that does not anchor (`scripts/sabotage_tooling_test.sh` case N13).
### Security: Ash 3.40.1

Every lockfile moves `ash` from 3.40.0 to 3.40.1, the release that carries the fix for EEF-CVE-2026-118894. No other package
changes. The exact Ash pin is `== 3.40.1` in `samen_core`, `samen_web`, the spikes and the three generated-app `mix.exs` templates (and
their golden files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen takes the release with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Added: after sign-in a person lands on a page of their own

`samen_home_routes/2` (`Samen.Web.Router`) mounts `GET /home` (`Samen.Web.Home.HomeLive`) behind the tenant gate every tenant mount carries: with sign-in enforced, a signed-out
request is a redirect to `/login` and reads nothing. Signed in, the page shows the person's own organisation, their name and their role (the name is the vault-routed `full_name`, resolved on the plane of the
scope: clear on the tenant plane, `••••` elsewhere). With sign-in enforced, `?org=` only selects among the organisations the person belongs to; in the development posture (sign-in not enforced) `?org=` chooses the organisation.
An administrator of an organisation whose setup is not finished (`Samen.Web.Onboarding.needed?/3`, which reads `Org.onboarded_at`) is sent to `/onboarding?org=<that organisation>`; a member below admin rank is not.
A host's own `:onboarding_path` label (or the `:onboarding_path` option) names where the wizard is mounted.
A generated app's sign-in lands on `/home` (`tenant_landing: "/home"` on `samen_auth_routes`), its onboarding mount carries `@current_org_labels` (with sign-in enforced, `/onboarding` without `?org=` is the signed-in owner's own
wizard and a wizard save names the owner's own organisation), and `/` is a signed-out page (`Samen.Web.Home.RootPage`: the app's name, "Sign in", "Create account") that redirects a signed-in person to `/home`.
A `--modules` app serves its `Samen.UI` menu at `/menu`, with the organisation id URL-encoded in every nav href. The generated layout title is the app's name.
One rule, `Samen.Web.ReturnPath`, decides which `return_to` is kept, for sign-in, the sign-in 2FA step-up and the workspace switcher (`POST /session/org/:org_id` and its stale `GET`): a same-site path is kept; a
path with a backslash or a tab directly after the slash, a path starting `//`, and an absolute URL answer the default (the landing, or `/crm/contacts` for the switcher) with a 302.
`Samen.Web.CurrentOrg.resolve/3` in the development posture resolves, in order: an explicit `?org=`, the session's organisation, the signed-in person's own first organisation, the mount's default organisation, the first listed
organisation. Signing in through the framework (password, 2FA and OIDC sign-in without 2FA, all through `Samen.Web.Auth.start_signed_in_session/2`) clears the session's organisation and the legacy user key, so a person signing in starts in their own. "The person's first organisation" is, for `Samen.Auth.OrgActor`, the one whose membership was created first (to the second; then by membership id): `authorized_org_ids/2` and `authorized_org_ids_result/2` return that order, on the enforcing path too. A host that answers through its own `:authorized_orgs` function decides its own order.
`Samen.Web.CurrentOrg.list_orgs_result/1` answers `{:ok, []}` for a tenant module mount (billing, CRM, ...) whose namespace has no `Org` and no `:org_directory`, and `{:error, :unavailable}` (reported) for an operator or aggregate mount
whose namespace has none. On an enforcing tenant mount, `/home` and the no-organisation card say "No workspace is linked to this account yet" only when the read of the person's organisations (`Samen.Web.CurrentOrg.authorized_orgs_result/2`) succeeded and answered an empty list; a failed read, or a person who holds organisations the mount cannot resolve, gets the error state.
A person's name that came back unresolved (the vault token as a plain string) renders as no name on `/home`, in object cards and on the operator pages: `Samen.Web.Settings.Profile.name_text/1` is the one reading they share.
An app takes this with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step B13. The generated app's signed-in journey runs sign-in to the wizard, the invite and the teammate's sign-in for real.

### Added: sign-up mail is produced and can be read in development

Registration hands the verification email to the Delivery chokepoint in the same request: `Samen.Web.Auth.AccountController.register/2` passes the raw verify
token from `Register.register/3` to `Samen.Delivery.AuthMailer` (`:email_verify`). The token is never logged, persisted, redirected or
flashed; in development and test the local sink keeps the message, with its link, in memory.
A registration for an address that already has an account is answered exactly like a new one (`?registered=1`, same page, same cookies) and
sends that address an "account exists" notice (`AuthMailer` context `:account_exists`, rendered by
`Samen.Delivery.Rendering.account_exists_content/1`) with a sign-in link and a reset link and no token; no verify token is minted for it. The
notice goes out at most once an hour per address (`Samen.Web.RateLimit` key `:account_exists_notice`, on the email blind index); a second
sign-up inside the hour gets the same answer and no second mail. `Register.register/3` now returns
`%{status: :duplicate, credential_id: id}` for a known address. Both paths do one mail dispatch (a limited duplicate does none). A dispatch
that is blocked or fails, or an exception in it, leaves the answer unchanged and is reported through `Samen.Observability.Failure`
(`write=signup_mail_dispatch`, with the exception module or cause, naming no address, no token and no message text).
`POST /verify/resend` (`resend[email]`, a CSRF-protected form on the "check your inbox" page) answers a known, an unknown and an
already-verified address with one redirect to `?resent=1`. It shares the per-address `:token_request_account` bucket with reset requests
(3 per 15 minutes per address; the limited answer is `?throttled=1` for every address). A resend that was sent makes the unused
verify links minted before it unusable (`Samen.Auth.TokenConsume.revoke_unused/4`, which orders by the microsecond `inserted_at`
and then the id), and only after the dispatch answered `{:ok, _}`. A blocked resend revokes nothing, and of requests made at the same
instant exactly one link works. A revoke that
fails is reported (`write=verify_token_revoke`) and the answer stays uniform.

`Samen.Delivery.LocalSink` stays the one "captured, not delivered" adapter and now also keeps the rendered content a send carries (subject,
text body, HTML body, action link) in `Samen.Delivery.LocalSink.Ring`: the newest 50 messages, in memory, in a protected table owned by a
process `SamenCore.Application` supervises, written only through that process; content is never logged and never persisted. The delivery
envelope carries no recipient address, so a kept message shows the opaque ids the sink's log line already names, not an address. The receipt
says whether the content was kept (`content_kept`). `samen_dev_mailbox_routes()` (`Samen.Web.Router`) mounts `GET /dev/mailbox` and
`GET /dev/mailbox/:id` (`Samen.Web.DevMailboxController`: plain HTML, newest first, each message with its subject, text body and action link
as an anchor for an http(s) address or a site path only; its own links follow where it is mounted); it expands to no routes unless
`config :samen_web, dev_mailbox: true` is set when the router compiles. Every generated web app's `config/dev.exs` and `config/test.exs` set
that flag and name the sink as the delivery adapter (`config :samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter:
Samen.Delivery.LocalSink`), and every generated browser router mounts the macro; the demo's `config/dev.exs` names the sink. The `decide(nil, _, :test)`
fallback in `Samen.Delivery.Chokepoint` is unchanged.

In a production build, classified as the key-store guard classifies it, the sink is not configured and answers every send with
`{:error, :sink_in_production}`: nothing is captured and nothing is logged as captured, whichever sender reached it (a configured adapter, a
`:fallback_adapter`, or the `:test` delivery env fallback). `Samen.Delivery.ProdGuard.assert_prod_ready!/1`, called in the generated, demo,
driftwood and pawchart `application.ex` beside the key-store guard, is the early refusal at boot for the places it reads: the sink named as the
host default provider, a per-org override, or the adapter of the lifecycle or marketing worker, `:delivery_env` set to `:test`, or
`config :samen_web, dev_mailbox: true`. See upgrade step B12.

### Changed: a missing vault subject key or the blind-index key is refused, never replaced

A subject with active rows in the vault table (`pii_vault`) never gets a new key: a write for it whose key is absent from the key store is
refused with `{:error, :key_missing}`; a subject whose rows are all erased gets `{:error, :shredded}`; a key store or vault that cannot be read
gives `{:error, :unavailable}`; none of these creates a key. The vault layer reports each refusal (`write=vault_subject_key`, with its cause),
naming the resource and the canonical record id when the write came through a resource, and never a field value; when the key store itself
could not be read it reports that read as well. A new subject still gets a key. The file-backed key store looks at every key and tombstone
name with `lstat`: only `:enoent` is "not there"; any other answer (another error, a directory, a link, an unreadable or undecodable
tombstone), and in a production build a missing `subjects/` directory, is `{:error, :unavailable}`, and `key_material_present?/1` reads it as
not proven destroyed. `Samen.Vault.vault_state/2` reads the state of a subject's rows with one query served by the `subject_id` indexes of
`pii_vault` (the `key_lost` row state is recognised).

The reserved blind-index key is created only while no registered blind-index column holds a value. With the key absent and a value stored,
`Samen.Auth.BlindIndex.compute/1` answers `{:error, :key_missing}`, registration fails and creates no account, and sign-in keeps its generic
message. Each registered column is read on its own resource's write repo. A production build that cannot tell whether a value exists (the
app's list of domains registers no blind-index column, or a registered column's resource has no repo) answers
`{:error, :blind_index_columns_unknown}`; development and test create the key. A failed read is `{:error, :unavailable}`. The blind-index
reports (`write=blind_index_key`) name no record. With the key present nothing is queried. See upgrade step D20.

### Changed: a generated headless app and the demo keep their development key store in the project

A generated headless app and the demo keep their development key store in `priv/dev_keystore` inside the project, as a generated web
app, driftwood and pawchart already do: `config/dev.exs` sets `config :samen_core, :kms_key_dir` to that directory and the ignore
file lists `/priv/dev_keystore/`. Each development project has its own master key and key files. To adopt it in an existing headless app
or demo copy, add the line and the ignore entry and copy the old development key directory once, or reset the development database
(upgrade step A10).

### Changed: the file-backed key store creates a key once and writes whole files

The key store creates a subject's key once and never replaces it; a key and a tombstone are written whole, with owner-only
access; an erased subject never gets a new key. `generate_subject_key/1` returns the stored wrapped key when the subject has one
(concurrent first calls for one subject, including the blind-index subject, all end with the same key) and `{:error, :shredded}` for a
subject with a tombstone. Each key and tombstone file is written to a temporary file in `subjects/` (mode 0600 from the first byte,
synced), then hard-linked to its final name, so it appears complete or not at all; the key directory is on a file system that
supports hard links, as local disks and standard block volumes do, and the start check confirms it with a small probe file in
`subjects/` (the rule `no_hard_links` names the directory and the requirement). `shred/1` writes the tombstone first, then removes the key, then
confirms it is gone; a later `shred/1` of a subject whose key file survived completes the removal and returns the attestation already
recorded. The development key store gives its directory and `subjects/` mode 0700. `Samen.Kms.InMemory` follows the same two rules, and
the `Samen.Kms` behaviour documents them. A subject id is a plain file name (no `/`, `\` or NUL, no leading dot, not ending in `.dek`,
`.tombstone` or `.tmp`, at most 200 bytes); any other id is `{:error, :invalid_subject}` from every callback. The adapters that
store keys (`FileBacked`, `InMemory`) record the tombstone before they remove the key, and this order is part of the adapter contract
(`Samen.Kms`). A store that starts again finishes any erasure that stopped half way (a tombstone beside a key) and syncs the directory
after every key removal. Existing keys and subjects need no step; an existing deployment whose key directory is on a file
system without hard links, or on one that folds case (`case_insensitive`; macOS is not judged), is refused at start and moves the
directory (upgrade step A9).

### Changed: the upgrade guide marks the steps a person does on the running deployment

[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) marks each step that is done on the running deployment (its environment, its key
store, its database) with one line under the heading, `**Operator step.**` or `**Operator part.**`, and lists them in order in the section
"Steps a person does on the running deployment", with the standing rules for key material and production secrets. The agent prompt
[docs/upgrade/prompts/from-v0.1.0.md](docs/upgrade/prompts/from-v0.1.0.md) tells the agent to do the code and config part of each step, to
hand every operator step back in the order it must happen relative to the deploy, to leave key material and production secrets to the person
who operates the deployment, and to report a refused production start verbatim. `scripts/docs_check` keeps the markers, the index and the
prompt in step with each other, and fails when a step that names a deployment-side term carries no marker.

### Added: the generated app's signed-in journey is walked over HTTP with sign-in enforced

The flagship generated-app probe boots the generated web + API app a second time with the tenant-auth gate armed and walks
its signed-in journey over real HTTP (`samen_core/priv/gen_app_journey.exs`): anonymous, owner, teammate and operator, each
with its own cookie jar, every request asserting status, `location` and page text. No kernel auth function is called to get
past a step. `samen_core/priv/gen_journey_frontier.exs` records how far each strand passes today (sign-up passes; the steps
after it are listed as "not yet reachable"); a step that passes where the frontier says it fails, or fails for another
reason, fails the probe, a ratchet test refuses a frontier that moves backwards, and `JOURNEY_STRICT=1` requires every step
to pass. See [docs/ci.md](docs/ci.md) section 5c. No product behaviour changed.

### Changed: a production build keeps its master key in a directory you configure

A production build keeps its master key in a directory you configure, and refuses to start without it. The directory is
`config :samen_core, :kms_key_dir`, else the `SAMEN_KMS_KEY_DIR` environment variable. `Samen.Kms.assert_prod_adapter_ready!/1`
checks it at boot (`Samen.Kms.KeyDir.check/2`): an absolute path on durable storage (not the system temporary directory, not a
tmpfs, ramfs, overlay or aufs mount, no world-writable parent), owned by the user the app runs as, mode 0700, with `subjects/` and a
32-byte `master.key` (mode 0600) that opens the wrapped keys it holds. A production start creates nothing in that directory: create the
key once with `MIX_ENV=prod mix samen.kms.create_master_key --dir /path` (a release: `bin/<app> eval
'Samen.Kms.KeyDir.create_master_key!("/path")'`); the key file is created exclusively and never replaced. `Samen.Kms.InMemory` is
refused in production. `demo`, `driftwood` and `pawchart` call the boot guard like generated apps, the generated `fly.toml` carries a
commented `[mounts]` example, and the deploy runbook and launch checklist describe the volume, the modes and the backup. Development and
test keep working with no configuration. Back up `master.key` together with `subjects/` and the database. An existing app takes one step before it deploys:
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) A9. The key directory check samples wrapped keys in name order,
so the same directory always gets the same verdict, whatever order the file system lists its files in.

### Changed: a production build takes its endpoint secret from the environment

A production build takes its endpoint secret (`SECRET_KEY_BASE`) from the environment and refuses to start without one;
development and test carry fixed local values. Every generated web app, with or without `--deploy`, has a
`config/runtime.exs` whose prod block requires `SECRET_KEY_BASE`, sets the endpoint's `secret_key_base` from it and derives the
keyset signing key from it; `--deploy` adds its database, host and KMS parts to the same block. The endpoint's local
`secret_key_base` is in `config/dev.exs` and `config/test.exs` of every generated web app, `driftwood` and `pawchart`, and in no
file a production build reads. `driftwood`, `pawchart` and `demo` have a `config/runtime.exs` with the same prod block.
`Samen.Web.TenantGate.assert_prod_armed!/2`, which every web host already calls at boot, also stops a production start whose
endpoint `secret_key_base` is missing, shorter than 64 bytes or one of the generator's local values, with a message naming
`SECRET_KEY_BASE`. An existing app takes the same step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) A8. Sessions
issued before the change end and users sign in again.

### Changed: a vault-routed field is never a sort or filter key

Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter keys.
Every `pii_attribute` is now `sortable?: false` and `filterable?: false`, so Ash refuses it as a sort key (`Ash.Query.sort/2`,
`sort_input/2`, `distinct/2`, a relationship-path sort) and as a filter key (`filter/2`, `filter_input/2`, a
relationship path). On the API a request that names one in `?sort=` answers `400` with `code: "invalid_sort"` and a fixed message
that names neither the field nor the value.

- API list filters are declared explicitly, per resource: a resource exposed over JSON:API must declare `derive_filter?(false)` in its
  `json_api` block (`Samen.Transformers.ApiKeyScopePolicy` raises otherwise; the Identity mount, the generated app and the reference
  verticals declare it), and `?filter[...]` is then not applied, so the list answers unfiltered. A filter on a field stored in clear is
  offered as an argument of a read action and a route for that action; none is offered on a vault-routed field.
- A public aggregate over a vault-routed field, and a public expression calculation that references one, must declare
  `sortable? false` and `filterable? false`. A chain over its own resource's vault-routed attribute (a calculation over calculations over it) stops the build
  (`Samen.Transformers.VaultDerivedUnsortable`). One through a relationship (an aggregate over a destination's field, `owner.dob`, an
  inline `first(contacts, field: :dob, query: [filter: ...])`, or anything reached through them) is reported after compilation (`Samen.Verifiers.VaultDerivedUnsortable`, a warning) and fails
  `mix samen.verify.vault_declared_parity`, for a build that does not turn warnings into errors.
- A resource exposed over JSON:API declares its `show_fields` (one without them does not compile: AshJsonApi serves every public field of a
  resource that does not), and the `custom` field bag is not a `show_fields` entry.
- `Samen.Api.CursorGuard`, a read preparation added to every JSON:API resource, checks the pagination cursors of a page, in both
  cursor formats: they hold only values stored in clear. A masked value, or a vault-token-shaped string at a derived position, answers
  `400` `page_refused` (`Samen.Api.PageRefused`).
- `Samen.Api.QueryErrors` gives these answers their JSON:API shapes, as ordinary source compiled with `samen_core` when `ash_json_api`
  is in the host's build (`samen_core` lists `ash_json_api` and `phoenix` as optional dependencies), and `mix samen.verify.api_contract`
  fails for a host without them.
- `Samen.MaskingCase.refute_token_in_cursors!/1` and `assert_cursor_leak_detected!/1` check the pagination links of a JSON:API body.
- The generated app's `test/record_api_test.exs` gains the sort and filter tests.

Upgrade step: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) D19.

### Fixed: a revoked reveal grant is recorded in its organisation's audit chain

Revoking a reveal grant (`Samen.Reveal.Grants.revoke/2`) and the automatic expiry at the end of its window now write
their `revoked` / `expired` event into the audit chain of the organisation the grant belongs to, so the organisation's
"Reveal access" ledger shows the revocation next to the request and the grant, and the chain verifies after request,
approval and revoke. The organisation is read from the request the grant was approved from, not from the caller, and the
`requested`, `granted` and `revoked` events of a grant are all written under that one stored organisation on every path,
however the caller spelled its id. A caller that names a different organisation gets `:not_found` from a revoke and
`{:error, :org_mismatch}` from an approve, and nothing is written. A grant whose request has no organisation is
recorded in the operator chain, and says so in the failure report.

The revoke commits in a transaction that does not touch the audit chain (the grant update and its reveal audit row); it
changes nothing else on the grant. Its event is then written to the grant's organisation's chain in a transaction of its
own, exactly once, at once when the chain is available. Otherwise `Samen.Reveal.ExpirySweepWorker`, a cron worker that
runs every 15 minutes, chains every revoked grant whose event is missing, within `:reveal_chain_sweep_window_days`
(default 30; older ones are reported), and also revokes any expired grant that is still unrevoked; a failing grant never
blocks the ones after it. A revoke made inside the caller's own transaction leaves its chain event to the sweep. Revoking
a grant that is already revoked returns it and writes nothing, and when the grant's row is locked by another transaction
and a lock timeout is set, a revoke answers `{:error, :unavailable}`. `Samen.Reveal.Grants.chain_lifecycle_event/2` is
the one call that chains the event.

A request filed with no organisation (a row from before requests stored one) is approved in the organisation that
already holds its approval: the caller naming any other organisation gets `{:error, :org_mismatch}`, and the request then
stores that organisation, so its `granted` and `revoked` events and every later read agree on it.

New apps get three indexes the sweep reads (`rvg_reveal_grant_unrevoked_expiry_idx`, `rvg_reveal_grant_revoked_idx`,
`rvl_reveal_audit_grant_idx`). An existing app adds them with the migrations `20261201200000_reveal_grant_expiry_index.exs`
and `20261201300000_reveal_chain_sweep_indexes.exs`, copied from `driftwood/priv/repo/migrations/` (each is built
concurrently; the table in `docs/upgrade/from-v0.1.0.md` C2 lists them). After upgrading, the sweep records in each
organisation's chain the revocations of the last `:reveal_chain_sweep_window_days` days.

Upgrading an app built on `v0.1.0`: [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md), with a prompt for an AI coding agent in
[docs/upgrade/prompts/from-v0.1.0.md](docs/upgrade/prompts/from-v0.1.0.md).

### Changed (breaking): one framework-owned, versioned kernel schema (ADR-055)

**An app generated before this release must add the kernel delegate migration and the boot check to its `application.ex` (the upgrade
step, [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) C11, sub-steps 1 and 2); with both it refuses to boot against a
database that lacks the kernel schema.** Run `mix samen.schema.status` first: it
is a dry run that reads the database and prints, per group of kernel tables, whether the migration would create, adopt, converge
or refuse it, and exits non-zero when it would refuse.

What happens on the first `mix ecto.migrate` with the delegate:

- every group of kernel tables is **created** (absent), **adopted** (present and equal to the framework definition) or
  **converged** (a known historical shape), and the version `samen | 1` is stamped in the same transaction; a table that differs
  in any other way stops the migration, listing every difference, with nothing changed or stamped;
- **reveal grants that are already approved, unexpired and not revoked take effect**, because the operator-suspension table the
  reveal check reads now exists: review them before migrating (the upgrade step has the query);
- **the audit chain starts from that point**: `aud_chain` is created empty, so events written before have no chain entry.

What changed:

- **A generated app gets every kernel table through one delegate migration.** `mix samen.gen.app` emits
  `priv/repo/migrations/20260705120000_samen_kernel.exs`, two lines calling `Samen.Schema.up/2`, which creates the operator-suspension
  flag (`osp_operator_suspension`), the tamper-evident audit chain (`aud_chain`), the aggregate query ledger (`aqb_query_ledger`),
  the break-glass ledgers (`brl_reveal_ledger`, `brc_break_glass_anchor`), impersonation sessions (`imp_impersonation_session`),
  the webhook event store (`whk_event`), the deliverability tables (`dlv_email_event`, `dlv_suppression`), the two rollups the
  operator revenue and analytics panes read (`mrr_revenue_rollup`, `paf_product_event_rollup`) and the version table
  `samen_schema_version`, which also records per group whether it was created or adopted.
- **Reveal and the audit chain work in a generated app.** After a grant is approved `Samen.Reveal.reveal/5` returns the
  plaintext, `Samen.AuditChain.verify_chain/2` verifies the org's chain and `reveal_events_for_org/2` lists the grant. The
  generated-app flagship probe proves it end to end in the app's own database: a denied reveal before the grant (for the grant's
  reason, with the suspension table present), the plaintext after approve, the chain's entries counted around the probe's own
  actions, a denied reveal again after revoke, and the operator revenue and analytics panes rendering a data state.
- **An app whose `start/2` ends with `Samen.Schema.Status.checked/3` (every newly generated app; upgrade step C11 adds it to an older
  one) refuses to boot when its database lacks the kernel schema**, in every environment and with no setting that skips it, with the component, the version the
  database has and the version the code needs, `mix samen.schema.status`, `mix ecto.migrate` and the upgrade step. `/readyz` has a
  gating `schema` component carrying the same message; `mix samen.doctor --db` (config-only without the flag) adds the same row.
  The audit writer's missing-chain report names the fix, and looks the table up in the current schema.
- **Adoption compares what makes a table trustworthy**: columns, indexes, constraints, triggers (enabled or not, and the
  trigger function's normalised body, with the changed lines printed when it differs), persistence (an UNLOGGED chain is refused),
  row-level security, and the privileges of the app role. The app role's privileges are compared separately from the table owner's:
  holding UPDATE, DELETE or TRUNCATE on `aud_chain` is refused, every other grantee is listed in the adoption report, and an app
  role that owns the table (directly or by membership in the owning role) or is a superuser is reported as one the append-only REVOKE
  cannot bind: the adoption report, a warning logged once at boot and `mix samen.doctor --db` say so, and no HTTP response carries the
  role. Privileges are read as the fixed set SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, so Postgres 17's MAINTAIN
  does not change a table's shape; a rewrite rule on a kernel table is refused.
- **`aud_chain` is guarded against TRUNCATE**: a BEFORE TRUNCATE statement trigger refuses it (for the owner too) and TRUNCATE is
  revoked from the app role along with UPDATE and DELETE.
- **Known historical shapes converge instead of being refused**: the samen_core test host's Ecto-DSL `aqb_query_ledger` and an
  `aud_chain` built before the TRUNCATE guard are converged in the migration's transaction, rows kept, and the result is checked
  against the definition before the stamp. The delegate adopts databases built by the old copied migrations of demo, driftwood,
  pawchart and the samen_web and samen_core test hosts, all of which now carry the delegate themselves.
- **Rolling back drops only what the migration created**: an adopted table, with its rows, stays and the host's own older `down`
  still works; a created table that holds rows needs `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` in the environment of the rollback (never the
  migration file: the `allow_data_loss:` option is removed), a non-empty `aud_chain` is never dropped, each table is locked and read
  with row-level security off while it is checked, the tables a consented drop removes are logged, and the version table keeps
  other components' rows. A released step is never edited. The app role named for the audit chain's REVOKE is an unquoted lowercase
  identifier.
- **`Samen.Reveal.reveal/5` uses the configured vault repo** (`config :samen_core, :vault_repo`) when `:repo` is not passed, and
  answers `{:error, :not_configured}` when neither exists.
- **A missing `aud_chain` is an error from the audit writer**: `Samen.AuditChain.Writer.write/2` returns
  `{:error, :audit_chain_unavailable}`, writes nothing and reports `audit_chain_absent` (value-free), instead of landing an
  unchained event as a success. Operations that audit through the writer are refused on a database without the chain (the
  boot check above is what stops such an app from running); sample-data load returns `{:error, :audit_unavailable}` and rolls its rows back.
- **`Samen.Schema.TableCoverage`**: every table `samen_core/lib` and `samen_web/lib` define (an Ecto `schema`, an AshPostgres
  `table`), read through a module attribute interpolated into SQL, name as a literal after `FROM`, `JOIN`, `INTO` or `UPDATE`, or
  name as an Ecto string source (`from(r in "abc_thing")`) is created by the `samen` schema component, or is a substrate table, a
  suite table (joins the component later), a runtime table, or listed optional with its behaviour when absent.
- The DDL of the suspension flag, break-glass ledgers, impersonation sessions, query ledger and the two rollups has framework
  modules (`Samen.BreakGlass.Migration`, `Samen.Impersonation.Migration`, `Samen.Aggregate.QueryLedgerMigration`,
  `Samen.Revenue.RollupMigration`, `Samen.Analytics.ProductEventRollupMigration`,
  `Samen.OperatorPlane.Migration.create_operator_suspension/0`), as the audit chain, webhooks and deliverability already had.

Upgrade: an existing generated app adds the kernel delegate, [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step C11.

### Security: dependency advisories cleared, and the gate now audits them

Every lockfile in the repository (the apps, the adapters and the spikes) holds no package with a published security advisory
and no retired package. Ash moves from 3.37.2 to 3.38.1 (EEF-CVE-2026-124283, EEF-CVE-2026-120299; the exact pin, in
`samen_core`, `samen_web`, the generator `mix.exs` templates and their golden files), `ash_sql` from 0.8.4 to 0.8.9 (0.8.4
is retired), `db_connection` from 2.10.2 to 2.10.3 (EEF-CVE-2026-133555), `plug` from 1.20.3 to 1.20.4
(EEF-CVE-2026-120287), `phoenix` from 1.8.15 to 1.8.17 (EEF-CVE-2026-129344, EEF-CVE-2026-128361), `phoenix_html` from 4.3.0 to
4.4.0 (EEF-CVE-2026-117645), `phoenix_live_view` from 1.2.12 to 1.2.15 (EEF-CVE-2026-126334), `assent` from 0.3.1 to 0.3.2
(EEF-CVE-2026-117656) and `bandit` from 1.14.0 to 1.15.0 (EEF-CVE-2026-116078). Their resolved dependencies moved with them:
`phoenix_pubsub` 2.4.1 (Phoenix 1.8.17 requires it) and, in the hosts that locked older ones, `reactor`, `crux`, `multigraph`
and `splode`. The five spikes that locked Ash 3.31.2 now lock the versions the kernel locks (Ash 3.38.1, AshPostgres 2.15.2,
Spark 2.7.6, Ecto SQL 3.14.0, Postgrex 0.22.4, StreamData 1.3.0, Reactor 1.0.7), pinned exactly in their `mix.exs`, and set
`default_string_length_count: :codepoints` as every app does.

Version floors keep every previously allowed range and add the first release without an advisory (`"~> x.y and >= x.y.z"`):
`samen_core` requires `ash_sql >= 0.8.6`, `db_connection >= 2.10.3`, `plug >= 1.20.4`, `plug_crypto >= 2.2.1`, `phoenix_html >= 4.4.0`,
`ecto >= 3.14.3`, `decimal >= 3.1.2` and `ymlr >= 5.1.6`; `samen_web` requires `phoenix >= 1.8.17`, `phoenix_live_view >= 1.2.14`,
`phoenix_html >= 4.4.0`, `assent >= 0.3.2` and `ash_phoenix >= 2.3.25`; `demo`, `driftwood` and `pawchart` require `phoenix`,
`phoenix_live_view` and `phoenix_html` at the same floors; `driftwood`, `pawchart` and the web and API generator `mix.exs` templates
also require `bandit >= 1.14.1` and `hpax >= 1.0.4`; the five adapters require `req >= 0.6.1`, `mint >= 1.10.2` and `hpax >= 1.0.4`. The generators emit
no lockfile, so a generated app resolves within those floors and the exact Ash pins. A test keeps the Ash and AshPostgres pins of the
kernel, `samen_web`, the templates and the golden files equal.

A new gate step, `dep_audit` (`scripts/dep_audit`), reads every `mix.lock`, fetches the signed Hex registry entry of each locked
package, verifies its signature, and fails on any advisory or retired release, on any package it could not get fresh verified data
for (unreachable registry, an error status, a bad signature, an unreadable response), on a lock that is not the file Mix writes, and on
a package that has an advisory in the registry but no requirement that keeps it above its first fixed release. It needs no fetched
dependencies, and it is never cached, because the list of advisories changes without any change to the repository. An app built on
Samen takes the same releases with [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

Keyset cursors can be signed: `config :ash, :keyset_signing_secret` is set in `config/dev.exs` and `config/test.exs` of `samen_core`,
`samen_web`, `demo`, `driftwood`, `pawchart` and every generated app, and the `--deploy` template's `config/runtime.exs` derives it from
the required `SECRET_KEY_BASE`. It is not set in `config/config.exs` or `config/prod.exs`, so a production build without a
`runtime.exs` issues unsigned cursors. A test over the generator templates and golden files keeps it out of every config file a
production build reads. Cursors issued before an app sets the key stop working; a client restarts paging from the first page. An
existing app sets it too: step A7 of the upgrade guide. A test over the demo's JSON:API `/contacts` route pins that a server-issued
cursor pages, and that a changed cursor is refused with a 4xx.

### Security: Ash 3.39.2, ash_sql 0.9.2 and yaml_elixir 2.13.0

Every lockfile moves `ash` from 3.38.1 to 3.39.2, `ash_sql` from 0.8.9 to 0.9.2, `yaml_elixir` from 2.12.2 to 2.13.0 and `reactor` from
1.0.7 to 1.0.8 (the release Ash 3.39 needs). The three packages carry upstream advisories published on 2026-12-03 to 2026-12-05: Ash
EEF-CVE-2026-126333, EEF-CVE-2026-135701, EEF-CVE-2026-137159, EEF-CVE-2026-137446 and EEF-CVE-2026-140867 (fixed in 3.39.0, 3.39.1 and
3.39.2), `ash_sql` EEF-CVE-2026-128360 (fixed in 0.9.1) and `yaml_elixir` EEF-CVE-2026-140436 (fixed in 2.13.0). `samen_core` states
the floors `{:ash_sql, "~> 0.9 and >= 0.9.1"}` and `{:yaml_elixir, "~> 2.12 and >= 2.13.0"}`, so they reach every host and generated app;
the exact Ash pin is `== 3.39.2` in `samen_core`, `samen_web`, the spikes and the three generated-app `mix.exs` templates (and their golden
files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen takes the same releases with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

Ash 3.39 checks the sorts a request supplies and the fields a sort names; an expression sort written in host code
(`Ash.Sort.expr_sort/2`) is the host's own. Requests, field-name sorts and filters keep refusing a vault-routed field (step D19).

### Security: Ash 3.40.0

Every lockfile moves `ash` from 3.39.2 to 3.40.0, the release that fixes EEF-CVE-2026-141127 (published 2026-12-07). No other package
changes. The exact Ash pin is `== 3.40.0` in `samen_core`, `samen_web`, the spikes and the three generated-app `mix.exs` templates (and
their golden files). `scripts/dep_audit` passes for all 17 mix projects. An app built on Samen takes the release with
[docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md) step A6.

### Security: Ecto 3.14.3

Every lockfile moves `ecto` from 3.14.2 to 3.14.3, the release that fixes CVE-2026-118391, and `telemetry` from 1.4.2 to 1.4.3
with it. An app built on Samen should run `mix deps.update ecto` to take the same release.

### Added: the building blocks of MCP tools generated per caller

Nothing is mounted yet: no endpoint, no protocol change and no host serves these tools. The pieces exist and are tested.

- **`Samen.AI.Mcp.Tools`** generates one read-only tool per read route of the JSON:API resources a router serves, from the same
  source `/api/help` describes. `vocabulary/1` is router-wide and the same for every caller (names are `<type>_<route type>`,
  for example `contact_index`; a colliding name gets `_<action>`); `list/3` is that vocabulary filtered by
  `Samen.Api.Help.allowed/2`, so a tool is listed exactly when help lists its route; `lookup/2` finds a tool by name. Write
  routes produce no tool. A domain whose resources cannot be listed makes the vocabulary an error, never a shorter list. The
  vocabulary holds only routes help can ever list: a related or relationship route to a destination with no JSON:API type
  has no tool. It is cached once per router under a fingerprint of the router, its domains, resources and relationship
  destinations, and a recompiled resource replaces the term.
- **`Tools.omitted/1`** names every route left out with its reason (`:name`, `:destination`, `:primary_key`,
  `:argument_type`, `:argument_name`, `:attribute_type`, `:attribute_name`, `:tenancy`, `:page_shape`, `:path`), and each is
  reported once (`Failure.report(:mcp_unrepresentable_input | :mcp_tool_name, ...)`).
- **`Samen.AI.Mcp.Schema`** derives each tool's input schema from the action over a closed type table, with default
  `maxLength` (1024), `maxItems` (100) and cursor (255) bounds that validation enforces. An argument named `id`, `limit` or
  `after`, a shown attribute no JSON value comes from, or a tenant other than the organization makes the tool unrepresentable. So does a read whose row cap
  is visible when the tool list is built (a limit or offset its preparations set): it has no tool. A read whose cap appears
  only at call time answers the fixed `service_unavailable` error (reported once per tool) and is never widened.
- **`Samen.AI.Mcp.Call.run/5`** first surveys `Samen.Api.Help.allowed/2` for every name, known or not, and answers one fixed
  refusal unless the name is in the vocabulary and help lists its route for the caller; an unknown name, a hidden tool, and a
  hidden tool with bad arguments or a bad cursor are one answer and the same work. Only then are the arguments validated and
  the read run through Ash with the key's own actor, with authorization on and never `authorize?: false`, for the caller's
  organization as the tenant of an org-tenanted resource. A list pages through the action's own pagination (a required page,
  a largest page, never asking for a count) with a cursor that is the id and nothing else; a to-one related route reads at most
  two destination rows and serves one. Values reach the wire through each attribute's Ash type; a shown string that carries a
  vault token (the vault's own grammar, so an `evt_123` is not one) is masked in its field and reported once while the rest of
  the page is served.
  A failure answers `forbidden`, `not_found`, `invalid_argument`, `required`, `service_unavailable`, `key_has_no_scopes` or
  `generic` with the fixed hint of `Samen.Api.Help.ErrorHints.hint_text/2`, never a reason or client input.
- **`Samen.AI.Mcp.Parity.report/3`** compares, per read route, whether the tool is listed, help lists the route, a real JSON:API
  request is refused, the tool call is refused, and the read under Ash's authorization alone is refused; `mismatches/1` returns the rows that disagree.
- **Vault-routed values are masked on every plane in a tool.** A read whose Ash context carries `samen_pii_egress: true` makes
  `Samen.Api.PiiResolution` resolve in egress mode (`••••` even for a tenant key over its own organization); a request cannot set
  it. An `:mcp` or `:embed` seal admits only a mask, a forbidden-field marker or `nil` in a vault-routed field and refuses any
  other shape. `Samen.Api.Help.resource/4` takes `delivery: :mcp`, which describes every PII field as `"masked"`.
- `Samen.Api.Help.allowed/2` and `Samen.Api.Help.shown_attributes/1` are public.

### Added: model-call traces

- **Every model call is traced.** `Samen.AI.Chokepoint` wraps each provider call it dispatches (`:complete` and `:embed`) in a
  `[:samen, :ai, :model_call]` telemetry span (`:start`, `:stop`, `:exception`) and a `samen.ai.model_call` OpenTelemetry span.
  Both carry one call id, the org (from the scope, also for embeddings, where an `:org_id` option no longer overrides a scope's org; `nil` for a call with no scope, and a scope-less re-embedding job names its own, accepted only as a UUID), the agent definition's name when the agent loop
  made the call (a caller of `Samen.AI.complete/4` cannot set it: `trace_agent:` is ignored, and the loop uses a private path), the provider module's name, the model requested and the model that answered (each only if it matches the
  bounded model-identifier pattern, else `nil`: letters, digits and `. _ : -`, up to four `/`-separated segments such as
  `anthropic/claude-haiku-5-5`, and a trailing `@<8 digits>` or `@latest` pin; an `@` anywhere else, so an email address, is refused), three token counts, the duration, and the closed-set `outcome`, `error_kind` and
  `simulated`. The event adds `Samen.AI.MaskedPayload.summary/1` (counts, never text). A failed call that spent tokens is counted.
  No prompt, completion, actor id, user id or vault token is ever in a trace (ADR-043 §3.2c). A call that raises, exits or throws
  reaches its caller unchanged; the `:exception` event carries the kind (`exception_kind`) and no reason or stacktrace.
- **One row per call, where the host mounts it.** `Samen.AI.ModelCall` (table `ai_model_call`, in `Samen.AI.Domain`) holds the same
  fields. It is written after the call returns, best-effort, only when `config :samen_core, :samen_ai_model_call_repo` names the
  host's repo; unset, the telemetry and the span are still emitted and no row exists. A failing write never changes the call's
  result, and a call made inside a database transaction is traced by event and span and writes no row
  (`[:samen, :ai, :model_call, :row_skipped]` counts each one). Reads are org-scoped and need an admin; the
  resource is declared `internal: true` (`Samen.Info.internal?/1`), so the MCP `browse` tool neither lists nor reads it. Creating or destroying a row is refused for any actor. Rows are deleted by the retention sweep after `config :samen_core,
  Samen.AI.Trace, retention_days: n` (default 30; boot raises outside 1..365).
- **A provider callback outside the chokepoint is detected.** `Samen.AI.ProviderCallbackBypassProbeTest` scans every app's `lib/`
  for a `complete/2` or `embed/2` called anywhere but `Samen.AI.Chokepoint` on a variable of any name, a module attribute or
  expression, a capture, an implementing module (aliases resolved), or through `apply/3`, `Kernel.apply/3` or `:erlang.apply/3`
  (a literal module that is not a provider passes; a small explicit allowlist holds any other).
- **`Samen.AI.Trace.cost/2`** prices a call from `config :samen_core, Samen.AI.Trace, prices: %{"model-id" => %{input_per_mtok:,
  cached_input_per_mtok:, output_per_mtok:}}`: `{:ok, Decimal}`, or `:unpriced` for a model with no entry (tokens are kept either way). It never raises: a bad price map is
  `{:error, :invalid_prices}`, a priced call with a nil or negative count is `{:error, :invalid_tokens}`, and a bad
  `retention_days` is not read at all.
- **Host action (hosts that mount `Samen.AI.Domain`).** Add the migration (`Samen.AI.ModelCall.Migration`, a two-line delegate) and
  set `config :samen_core, :samen_ai_model_call_repo, <App>.Repo`. Without them the host still gets the telemetry event and the
  span. See step C10 of [docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md).

### Fixed: the Automation engine's guards, owner role, schedule scan, escalation advance and webhook delivery ids

- **Loop and depth guards see the cascade.** A write made by a workflow's action (create, update, or the undo of a
  create) carries the run's `{depth + 1, chain ++ [workflow id]}` in its changeset context
  (`Samen.Automation.Actions.Support.write_context/1`). The event it captures is dispatched at that depth with the workflow
  in its chain, so a workflow whose action re-triggers it is recorded as a skipped `:loop` run, and a chain deeper than
  `:automation_max_depth` as `:depth_exceeded` (ADR-039 §4.7).
- **A workflow runs with its owner's real role.** The run resolves its owner through the host's membership seam
  (`Samen.AI.Agent.Approver.resolve/2`, config `approver_membership`) and acts with the role that membership holds now, so an
  owner who is a viewer cannot make member-only writes and an admin keeps admin. A workflow whose owner has no active
  membership in its org stops with `owner_unavailable`. Host-visible: check your workflow owners (a person who left the org,
  or was suspended, owns workflows that now stop); a host that runs the engine must wire `approver_membership`, and one that
  has not retries the run and ends it as an internal error instead of running it under an unchecked role (ADR-039 §4.5).
- **A due scheduled workflow is dispatched once.** The schedule advance applies only while `next_fire_at` is the value the
  scan read, so of two scans of one workflow one advances it and enqueues the dispatch and the other gets a stale-record
  error and its job ends cancelled (`:trigger_no_longer_applies`, AshOban's mapping), without a retry. A scan that did not
  read the fire time is refused rather than advanced unguarded. The dispatch `event_id` is derived from the workflow id and that fire time (ADR-039 §4.1).
- **An escalation step is advanced once.** `:advance_step` is guarded in SQL on `current_step`, so two advances of one step
  apply once and notify once; the losing advance ends as a cancelled job too, and one that did not read the step is refused
  (ADR-039 §7.3).
- **Each webhook action of a run has its own `delivery_id`.** The first action keeps the id it always had; the action at
  index `n > 0` appends `:n`. A retry of the run gives each action the same id again.
- **A write nested inside a run's write keeps the run's provenance.** The `{depth + 1, chain}` provenance is set under the
  changeset's `shared` context, the part Ash hands on to nested actions, so a second captured record written from a host
  action's `after_action` is dispatched at the same depth and chain and the loop and depth guards still see the cascade. The
  agent's `assign_record_owner` write carries it too.
- **An agent run acts with its owner's real role.** Each turn re-resolves the run's owner through the same membership seam
  (`Samen.AI.Agent.Approver.resolve/2`) and acts with the role that membership holds now: a viewer's run cannot read or write
  what only a member can, and an admin's run keeps admin. An owner who left the org, was suspended or never belonged stops the
  run with `owner_unavailable`, as does a host whose seam is unwired or failing. Host-visible: a host that runs agents must
  wire `approver_membership`, and check that the people who start agent runs hold an active membership.
- **Sabotages 1612 to 1620** name the tests that prove these.
- **ADR text matches the code.** ADR-040 §4.6 states that approval expiry is enforced at decision time and that a host adds
  its own expiry trigger; ADR-039 §4.2 states that capture queries active workflows in the write's transaction.

### Changed: an API key's scopes are enforced, and a key with no scopes is refused

- **A key acts with the lower of its scopes and its role.** Every resource exposed over JSON:API (it carries
  `AshJsonApi.Resource`) gets a policy added FIRST by `Samen.Transformers.ApiKeyScopePolicy`, so a `bypass` the resource
  declares cannot skip it: `policy Samen.Policy.ApiKeyScopeRefused do forbid_if always() end`. The condition is true only
  for a key request whose scopes do not permit the action, so that request is answered with the API's ordinary 403, and for
  every other request the policy does not apply. It never authorizes: the resource's own policies alone decide whether an
  action is allowed, an action none of them covers stays forbidden, and a key can do what both its scopes and those policies
  allow. A resource with `AshJsonApi.Resource` and no `Ash.Policy.Authorizer` no longer compiles. A signed-in person, a system
  actor and any actor with no `:api_key` are not affected. A host with no JSON:API (pawchart) is unchanged; its MCP endpoint
  builds an actor with no `api_key` map, so scopes are not enforced there.
- **The scope grammar.** A scope key is `"all"`, `"<family>"` or `"<family>.<type>"` (atoms or strings), its value a list of
  `"read"` and `"write"`. The family is the underscored last segment of the resource's domain (`Demo.Crm` is `crm`,
  `Driftwood.Freight` is `freight`), or what the domain's `samen_api_family/0` returns; the type is the resource's JSON:API
  type (`contact`, `driver`). A read action needs `read`; a create, update, destroy or generic action needs `write`, and an
  update or destroy by id reads the row first, so it needs `read` as well. `Samen.Scope.ApiKey.permits?/4` is the predicate.
  An empty scope map authorizes nothing.
- **A key that already holds scopes acts within them.** Before, the scopes of a key were stored and never consulted, so it acted
  on its minter's role alone. The API-keys page used to tick `read` only by default, so a key minted there with that default
  reads and no longer writes until it is re-minted. A write route that reads the row before it writes
  (an update or destroy by id) needs both `read` and `write`.
- **Minting a key with no scopes is refused.** `Samen.Web.Settings.ApiKeys.mint/3` returns `{:error, :no_scopes}` when the
  requested scopes, after the trim to the minter's role (a viewer's `write` is dropped), leave none, and the API-keys page
  says "Choose at least one scope". Scopes may now be a family or `family.type`, not only `all`.
- **The scopes a key is created with are checked.** The `ApiKey` resource's own `:create` refuses an empty scope map and any
  scope key or value outside the grammar (`Samen.Scope.ApiKey.Grammar`: lowercase names, one optional dot, `read` and
  `write`). The resource cannot know a host's router, so `Samen.Web.Settings.ApiKeys.mint/3` also refuses a family or
  `family.type` the app does not expose over JSON:API, returning `{:error, {:invalid_scopes, reason}}` (`known_scopes:`
  overrides the families it derives from the app's domains). A domain whose `samen_api_family/0` returns a name containing a
  dot makes its JSON:API resources fail to compile, because `family.type` is split on the dot.
- **`mix samen.gen.api_key_scopes`** writes the data migration for keys that already exist with empty scopes: an owner,
  admin or member key gets `{"all": ["read", "write"]}`, a viewer key `{"all": ["read"]}` (what their minter's role already
  allowed), in batches of 5,000 rows. A key with scopes, or with no known role, is not touched; the statements only match
  rows that are still empty, so a second run changes nothing and the generator itself skips a table a migration already
  backfills. Committed for demo, driftwood (both key tables), pawchart and samen_web.
- **Upgrading a host.** (1) Run `mix samen.gen.api_key_scopes` in the app and commit the migration; (2) run
  `mix ecto.migrate`, before or with the deploy; (3) re-mint any key that should be narrower or wider than its
  minter's role allows, including a key minted with the page's former default of `read` only that needs to write; (4) a script or test that creates a key with `%{}` scopes now gets an error: give it
  `%{"all" => ["read"]}` or the family it uses (`%{"crm" => ["read"]}`); (5) a resource of your own with
  `extensions: [AshJsonApi.Resource]` needs `authorizers: [Ash.Policy.Authorizer]`.
- Proven by `api_key_scope_enforcement_test.exs` in demo and driftwood (through the real router and key plug, with a fixture
  domain for the write route and a `bypass`), the guards `api_key_scope_guard_test.exs` in demo, driftwood, pawchart and
  samen_core, `scope_api_key_permits_test.exs`, `api_key_scopes_gen_test.exs` (the migration run against a scratch database),
  and sabotages 1584, 1586 to 1592, 1594 to 1601 and 1603 to 1611. ADR-029 records the amendment.

### Added: `/api/help`, what a key can do, and hints on API errors

- **`GET /api/help` describes the caller.** `Samen.Api.Help.Endpoint` answers, for the key that made the request, which resources it can use over the JSON:API, with each resource's actions (route, method, path, the scope
  it needs, whether it is conditional, required arguments), its fields (name, label, type, `required`, `read_only`, `pii` and `delivery`), its relations,
  and who the caller is (plane, role, scopes). `GET /api/help/<type>` describes one resource. The answer is JSON, or HTML on
  `Accept: text/html` or `?format=html`. A request with no valid key gets `401` with `WWW-Authenticate: Bearer` and no
  description, and so does an actor that something other than the key plug assigned (the answer is the key's, so
  an actor without the key map is not described); a key lookup that could not be checked gets the key plug's `503`.
- **It shows only what the caller can do, from the policies that enforce it.** For each JSON:API route the description asks Ash
  the question the request itself would meet (`Ash.can` over the resource's policies, including the key-scope policy, with no
  tenant row read). An action Ash does not allow is not listed; a resource with no allowed action is not listed; an update or
  destroy route is listed only when the read that loads its record is allowed too; a route that names a relationship is listed
  only when the caller may read the destination too; a relation is listed only when both ends are listed. "Listed" means Ash
  answered "allowed" or "allowed for some records" (`"conditional": true`: a filter, the caller's own org included, or a row-dependent policy narrows which
  records) to every question the route meets; an action Ash refuses (including a filter on a write, which Ash cannot check without the record) and one whose
  check raises are not listed (a raise is also reported once per description). Only a public attribute is shown as a field.
- **`scope` is the key grammar.** Each action's `scope` is the narrowest grant that permits it, as a map you can mint a key
  with (`{"crm.contact": ["read"]}`; an update or destroy needs `["read", "write"]` because the request loads the record first),
  and `also_granted_by` lists the wider names that grant it when they list the same classes (`["crm", "all"]`). Both come from
  `Samen.Scope.ApiKey` (`scope_names/2`, `grant_for/3`), the code `permits?/4` enforces with, so there is no second list.
- **A type the caller cannot use looks like a type that does not exist.** `/api/help/<hidden>` and `/api/help/<unknown>` answer
  the same `404` body, byte for byte. Help never says what would unlock an omitted action and never names another role.
- **No value reaches it.** A PII field appears by name, type and `pii: true`, with `delivery` `"clear"` (a tenant key over its own
  org) or `"omitted_without_grant"` (an operator-plane key: the HTML page shows `••••` and says the value is withheld). No tenant
  row is read, so no field value, vault token or tenant custom object can be in the body. The HTML page also carries
  `frame-ancestors 'none'; base-uri 'none'; form-action 'none'`. Every help response is
  `Cache-Control: private, no-store` and `Vary: Authorization, Accept`.
- **API errors point at `/help`.** `Samen.Api.Help.ErrorHints` adds `meta._hint` (a fixed sentence chosen by the error's `code`,
  never built from its `detail`), `meta.help` and `links.about` to each error of a `4xx` or `5xx` JSON:API response, and leaves
  every other response untouched. The link names a resource only when the caller may use it, otherwise it is `/api/help`. An error
  hint asks about the one resource the request addressed. A key with no scopes is told so; that refusal is counted
  (telemetry `[:samen, :api, :help, :key_has_no_scopes]`) and not logged, since such a key meets it on every request. An error
  whose `meta` or `links` is not an object keeps it as it is.
- **`plug` is now a dependency of samen_core** (`~> 1.18`; the hosts already lock 1.20.3).
- **Mounting.** The generated app mounts both. A host adds `plug(Samen.Api.Help.ErrorHints, router: MyWeb.Api.Router)` as the
  first plug of its API endpoint and `forward("/api/help", Samen.Api.Help.Endpoint, router: MyWeb.Api.Router, key_auth:
  MyWeb.Api.KeyAuthPlug)` beside its `/api/v1` forward ([docs/upgrade/from-v0.1.0.md](docs/upgrade/from-v0.1.0.md), D18). Demo and
  driftwood have them; pawchart has no JSON:API.
- Proven by `api_help_test.exs` and `api_help_endpoint_test.exs` in demo and driftwood (through the real router and key plug,
  with a fixture domain for the write route, the relation and the `bypass`; masking per plane with seeded canaries; the guards
  that an owner key's help types are the contract's routed types and that help lists a route exactly when a real request is not
  refused, over every role, plane and scope set, for reads and for the write route), fixture resources for each shape (filter
  policy, strict policy, a check that raises, a related route to an unreadable destination, an attribute that is not public),
  the generated-app flagship probe, and sabotages 1621 to 1652.

### Fixed: the flag-taking mix tasks refuse an unknown flag

- **A guessed or misspelled flag on a generator or verifier is refused, not dropped.** The generated `AGENTS.md` says every
  generator refuses unknown flags; `samen.gen.indexes`, `samen.gen.reveal_requests`, `samen.gen.api_key_digest_unique` and
  `samen.gen.csat_token_digest_unique` did not, and neither did 18 other tasks: `samen.verify.{fleet_wire, signals_no_pii,
  vault_declared_parity, agent_coverage, catalog_parity, metric_labels, vault_token_binding, tnt_catalog, no_pii_columns,
  aggregate_privacy, indexes, prefixes, no_pan_columns, same_org_fk, ai_prompt_masking, tnt_boundary, api_contract}`,
  `samen.audit.freeform_projection` and `samen.ai.smoke`. They now parse through `Samen.Gen.Args.parse!/3`, which raises
  `Mix.Error` ("mix <task>: unknown flag --x ... Valid switches: ...", a non-zero exit) before the task does anything; a
  positional argument is refused too. Every flag the repo's own CI steps, templates and probes pass is a declared switch. The
  eight tasks that already refused through `OptionParser.parse!/2` (`samen.verify.{migrations, read_scope, pii_classify,
  never_read_current, catalog_meaning, no_plaintext_pii, pii_reads}` and `samen.catalog.dump`) are unchanged. Proven by
  `mix_task_unknown_flags_test.exs` (each family through the task's `run/1`, with a child-process positive control) and
  sabotages 1581 to 1583.

### Fixed: the broker console acts as the signed-in person

- **Driftwood's `/broker` page resolves who acts through `Samen.Web.TenantActor`.** The console built its actor with a fixed
  `:member` role (`BrokerLive.broker_scope/1`), so a signed-in viewer wrote like a member. The page now acts with the role of
  the person's active membership, re-resolved before every event; a viewer's page renders no write control and a crafted
  write event is answered with a flash and writes nothing; a person with no membership gets the denied state, and an open
  form is closed when the role changes. `BrokerLive.dispatch_decision/2`, `create_load/2`, `update_load/3` and
  `delete_load/2` take the acting scope in place of an org id, and `broker_scope/1` is gone. Sabotage 1579 removes the viewer
  refusal and flips the broker role test.

### Fixed: the clinic page acts as the signed-in person

- **PawChart's clinic page resolves who acts through `Samen.Web.TenantActor`.** The page and `PawChartWeb.ClinicReads` used a
  synthetic actor with a fixed `:member` role, so a signed-in viewer wrote like a member. The page now acts with the role of the
  person's active membership, re-resolved before every event; a viewer's page renders no write control and a crafted write
  event is answered with a flash and writes nothing; a person with no membership in the clinic gets the denied state.
  `ClinicReads.create_owner/2`, `update_owner/3`, `create_pet/2` and `update_pet/3` take the acting scope in place of an org
  id, and `ClinicReads.tenant_scope/1` is gone. Sabotage 1578 removes the viewer refusal and flips the clinic role test.

### Fixed: the operator joins read every row

- **Accounts, platform billing and the help desk read their joins to the end.** The tenant-admin, membership, user, customer,
  subscription, plan, price, invoice, ticket, agent and conversation reads behind the Accounts header, the per-account health
  rows, platform MRR and the desk used to stop at their first 200 rows, oldest first, so the numbers were wrong from the 201st
  tenant. `Samen.Web.Operator.Reads` now reads each in keyset pages on `id` until the end (the page bounds a read, not the set)
  and orders the result in memory where order matters. Sabotage 1577 proves the account count, the platform billing
  rows and the desk list past one page.

### Fixed: the contact and company pages render on a host without the Work scope

- **The log-activity composer is built only when the host mounts the Work scope.** The contact and company detail pages wrote a
  logged activity through a Work task form built on every load; on a host with no Work scope that form was built over no
  resource. They now build no composer there, render without it, and answer a composer event with a flash naming the Work scope.
  Sabotage 1576 restores the unconditional build and flips the contact-page test.

### Fixed: the fleet kill switch asks before it publishes

- **`FleetDirectivesLive`'s "Kill switch — all products" carries the confirm interlock and a disabled-while-running state.** The
  button renders `data-confirm` and `phx-disable-with` (and still only for a fleet admin); the handler publishes one directive
  for an admin and none for a read-only role. Sabotage 1575 removes the interlock and flips the render test.

### Fixed: a `data-confirm` control asks before it acts

- **The served client script confirms every control that carries `data-confirm`.** The kit renders the attribute on each
  destructive control (delete, workflow kill, agent stop, approve an AI write), and `app.js` now asks the attribute's text with
  `window.confirm` from a capture-phase `click` and `submit` listener on `document`, so it runs before LiveView's own listeners:
  on refusal the event is stopped (`preventDefault` and `stopImmediatePropagation`) and no `phx-click`, link or form submit
  follows. The listeners are delegated, so elements patched in later are covered, and a form is asked once on submit. Hosts and
  generated apps serve the same file at no authored code. `Samen.Web.ConfirmInterlockTest` runs the file against a DOM stub under
  node and checks that every layout and host endpoint that serves the LiveView client serves `app.js` with it, and
  `Samen.EndpointTemplateServesAppJsTest` checks the generator's endpoint template the same way; sabotages 1573, 1574 and 1580
  prove them.

### Changed: loading sample data is an admin's and runs as the person

- **`SampleData.load/3` takes the acting person's scope.** Loading the sample records is an admin's (it writes org-wide through
  resources whose kernel policy only checks the org): a scope below `:admin` is refused before anything is written, and the
  seed and its audit line run as that person. The Contacts page offers it to an admin only (`:can_admin`), and the first-run
  probe (`FirstRun.first_run?/3`) reads with the acting person's scope. **Upgrade note:** a member no longer loads sample
  data, and host code calling `SampleData.load/2` or `FirstRun.first_run?/2` passes the acting scope as a third argument.
  Sabotage 1419 (which removed the earlier member check on the Contacts page) now removes this admin check and flips the
  same test; sabotage 1569 proves it through the page.

### Changed: no write helper hands an admin role to the operator plane

- **The tenant-admin write helpers answer a read-only scope where the elevation is not theirs.** `Billing.Reads.write_scope/3`,
  `Marketing.Reads.write_scope/3` and `Support.KbReads.write_scope/3` answer `TenantActor.read_only_scope/2` (the plane's actor
  with the lowest role and `read_only: true`) on an operator-plane mount; `Flags.Reads.write_scope/3` elevates only the
  operator workspace's own mount (`Samen.Web.Operator.FlagAdminLive`) and answers the read-only scope on every other mount. A
  tenant page writes with `TenantActor.write_scope/3`. `close_edit`, `dismiss_key` and `dismiss_token` join the read events an
  operator-plane mount of a tenant page may send (they persist nothing).

### Changed: the settings pages and the onboarding wizard act as the signed-in person

- **The API keys, invitations, reveal approvals and security pages and the onboarding wizard resolve their actor** through
  `Samen.Web.TenantActor`: no active membership is the denied state (a failed lookup the unavailable state) and reads
  nothing, an open page re-resolves before every event, and their lists read as that person. The pages
  are readable by every active member; minting and revoking a key, inviting and revoking an invitation, deciding a reveal
  request and every write of the onboarding wizard (including its no-JS form posts) are an admin's, checked by the handler
  against the role resolved for that event and offered to an admin only. The security page reads the person's own account and
  writes nothing.

### Changed: the automation builder acts as the signed-in person; every write is an admin's

- **The automation builder resolves its actor** through `Samen.Web.TenantActor`: the role comes from the person's active
  membership, no active membership is the denied state (a failed lookup the unavailable state) and reads nothing, and an open
  page re-resolves before every event, closing an editor opened under a role the person no longer holds. The workflows are
  readable by every active member; every write (author, edit, pause or resume, run now, add or remove a condition or an action)
  is an admin's, checked by the handler itself, offered to an admin only, and run as the person (`TenantActor.write_scope/3`).

### Changed: the file upload and preview pages act as the signed-in person

- **The file upload page and the file preview page resolve their actor** through `Samen.Web.TenantActor`: the role comes from
  the person's active membership, no active membership is the denied state (a failed lookup the unavailable state) and reads
  nothing, and an open page re-resolves before every event. Listing and previewing files is a read open to every active
  member; uploading is a member's, checked by the handler and offered to a member only. The per-plane masking of the filename
  and the byte gate of the preview are unchanged.

### Changed: the chat inbox and room act as the signed-in person

- **The chat inbox and the chat room resolve their actor** through `Samen.Web.TenantActor`: the role comes from the
  person's active membership, no active membership is the denied state (a failed lookup the unavailable state) and reads
  nothing, and an open page re-resolves before every event and before every realtime delivery, so a person suspended while the
  room is open receives no further message. Reading the inbox and a room is open to every active member; starting a
  conversation and posting a message are a member's, checked by the handler and offered to a member only; flipping the
  org-wide identity disclosure is an admin's and `Chat.set_disclosure_setting_as/3` runs it with `TenantActor.write_scope/3`, so
  the person's own role is what the kernel judges. The operator desk keeps its impersonation gate and masked reads.

### Changed: the feature-flags settings page and the calendar export act as the signed-in person

- **The feature-flags settings page and the `.ics` export resolve their actor** through `Samen.Web.TenantActor`: the role
  comes from the person's active membership, no active membership is the denied state (an export answers 403, a failed lookup
  503), and an open page re-resolves before every event. The flags page is readable by every active member; every flag write
  (enable or disable, ramp, add or remove a rule) is an admin's, checked by the handler itself, offered to an admin only, and
  run as the person (`TenantActor.write_scope/3`). The export is a read open to every active member and records the role it
  ran as.

### Changed: the analytics and search pages act as the signed-in person

- **The own-org analytics page and the ⌘K search page resolve their actor** through `Samen.Web.TenantActor`, as the earlier
  families do: the role comes from the person's active membership; no active membership renders the denied state (a failed
  lookup the unavailable state) and reads nothing; an open page re-resolves before every event, and a navigation (`?org=`)
  reloads. Both are reads open to every active member; the analytics read keeps its own rank gate, which now judges the real
  role and admits an owner (it used to see every signed-in person as a member). The notification inbox unfurls a subject with
  the recipient's own scope. `TenantActor.user_scope/4` is the scope of a user a page already resolved (the inbox,
  preferences, profile).

### Changed: a tenant page on the operator plane is read-only

- **A tenant page on the operator plane is read-only; impersonation is the route for acting in a tenant.** An operator who
  opens a tenant's pages reads them, masked per the plane's masking rules, and offers no write control (`:can_write` and
  `:can_admin` are false). For a page that calls `TenantActor.assign_actor/2`, the refusal is the default:
  `TenantActor.recheck_event/3` halts, on an operator-plane mount, every event that is not a read event (the list's own sort,
  filter, paginate, select and archived toggle, a retry, a tab, a form validation or cancel) and puts the page's own flash on
  the socket. The onboarding wizard's no-JS POSTs are checked by the handler itself: it refuses a person who is not an admin
  before `Onboarding.*` is reached. `TenantActor.write_scope/3` on the operator plane returns the plane's actor with the lowest
  role and `read_only: true`, never an admin elevation. Operator-plane pages proper (`Samen.Web.Operator*`) and the disarmed
  dev posture are unchanged. Proven by `tenant_actor_operator_read_only_test.exs` (plans toggle and delete, invoice, segment
  and campaign delete, a ticket status change and a list restore, each with a tenant admin's positive control) and by
  sabotages 1548 and 1549, the wizard controller's own check by sabotage 1570 and the chat disclosure context by sabotage 1571.

### Fixed: a form built before a demotion or an organisation switch is never submitted with the authority it was built with

- **A navigation on an open page now follows the person acting, as an event does.** `Samen.Web.TenantActor.assign_actor/2`
  used to replace the held scope silently when `handle_params` ran again (a `live_patch`, back/forward, an `?org=` switch), so
  the next event's recheck saw no change and the page's `actor_changed/1` never ran. It now runs when the person acting is
  another id or role, or the organisation changed, exactly as on the event path. **Billing plans:** the edit form was kept
  across loads, so an admin demoted to member (or switched to another organisation where they are a member) could still save
  it with the admin scope it was built with, including into the organisation it was opened in; it is now built again on every
  load from the plan the page reads, with the scope of the person acting, and closed when the plan is not on the page. The
  other converted pages already built their forms again on every load; a test per family (Work, Support) and for the
  two-organisation case pins it. The earlier entry's claim that a demotion takes effect while a page is open held for events
  only until this fix.

- **`TenantActor.write_scope/3` fails closed.** On an armed tenant mount anything that is not a `%Samen.Scope{}` (a `nil`, a
  map) raises `ArgumentError`; it used to be handed to the dev elevation, which on an armed host with no principal answers a
  `:member` scope. It accepts any `%Samen.Scope{}`: that the scope is the page's own acting one is what the guard ratchet
  below checks at the call sites. Only the disarmed dev posture and the operator plane keep the posture's admin elevation, as
  before. (Superseded: the operator plane now answers a read-only scope there; see
  "Changed: a tenant page on the operator plane is read-only" above.)

- **`admin?/1` is false on the operator plane.** It was true there, so the campaign page's send handler, whose page-level
  check is `admin?/1`, accepted a forged send event on an operator socket (the composer was already hidden); the send control
  and that check now refuse there. The disarmed dev posture keeps `admin?/1` open. `member?/1` is left a rank check on
  purpose: the operator's synthetic scope carries `:member`, and an operator's reply is refused by the kernel's
  plaintext-PII `WriteGuard`, which the operator red paths drive the write through to.
- **The guard ratchet sees `write_scope`.** `Samen.Web.TenantActor.Guard.foreign_write_scopes/1` counts a
  `TenantActor.write_scope(` call whose third argument is not the page's own acting scope (a literal `nil`, another scope,
  a capture, `apply`, an `import`); the baseline is empty and `Billing.Reads.restore_admin_scope/2` passes the socket's
  acting scope instead of the list's. The by-name non-vacuity check names the Billing, Marketing and Support pages too.
- **Flake: the abbrev prefix property generated an attribute name the catalog refuses (`:ct26vt_454`).** The generator's domain
  now excludes a name carrying the vault-token sentinel, asking the same `Samen.AI.VtSentinel.in_string?/1` the meaning
  transformer calls; the prefix assertions are unchanged and a deterministic test pins both sides of the generator's boundary.
  A second test compiles a resource whose attribute NAME carries the sentinel and pins that `MeaningDeclarations` refuses it
  with its message (a pin of existing behaviour: it passed before the round).
- **The guard ratchet resolves `alias … TenantActor, as: X`.** `foreign_write_scopes/1` counts `X.write_scope(…)`, a
  `&X.write_scope/3` capture and `apply(X, :write_scope, …)` like the unaliased spellings. **Billing plans:** `toggle_feature`
  no longer builds the edit form itself; it names the plan and lets `load/2` build the form from the current acting scope,
  so a role that changed between the event guard and the handler's own load cannot leave a form with the earlier scope.
- Sabotages 1539 to 1542 (a navigation that does not follow the person acting, the Plans edit form kept for a plan that is not on
  the page, `write_scope/3` falling back on an armed mount, `admin?/1` open on the operator plane) and 1543 to 1547 (the
  driver honouring a test seam without the self-test marker or with a malformed value, a leader that outlives SIGKILL not
  reported, the guard ratchet not resolving `alias … TenantActor, as: X`, `toggle_feature` building the form with the held
  scope). No migration.

### Tooling: the driver waits for a killed process group to be gone

- **After SIGKILL the driver waits until the whole group no longer exists before it returns or exits.** It used to reap
  only the leader (and, in `terminate_all`'s last loop, nothing): a SIGKILLed grandchild is a zombie until launchd reaps
  it, so under load an interrupted driver exited with a group member still visible (the `GROUPKILL` flake). The wait is
  bounded (10 s); past it the driver says so on stderr naming the group and keeps it recorded in `state.json`, so the
  next invocation still refuses to overlap. The leader is reaped on the same bound (a leader that never dies is reported
  and recorded, not waited on forever). The `KILLWAIT` case proves both through test-only seams (docs/ci.md).
- **No test seam reaches a real run silently.** Every `SAMEN_CI_TEST_*` variable is honoured only with the marker
  `scripts/ci_test.sh` sets (`SAMEN_CI_SELFTEST`, stripped from every step); set without it, or with a value that is not
  a finite number of seconds >= 0, the driver exits 2 at startup naming the variable (`SEAMGUARD`). docs/ci.md says
  what to check and remove when a "still running" refusal is a reused process-group id.

### Tooling: a sabotage refused at build time is killed by that refusal

- **A sabotage whose mutation a named compile-time rule refuses is recorded as killed by that refusal, and only when it
  is listed.** `scripts/sabotages/BUILD_REFUSED.tsv` lists the patch, the required substring of the compiler output (the
  rule's own message) and the reason; `scripts/sabotage.sh` reports a listed patch whose build is refused with that
  message as `KILLED (build refused: …)` and counts it as a pass. Refused without the message, or built successfully (a
  stale entry), fails; an unlisted patch whose build is refused fails as before; a bad entry fails the preflight.
  Sabotages 1491 and 1492 (a reveal probe taking a caller-supplied `actor_id`, refused by `Samen.Reveal.ProbeGuard`) are
  back to their original mutation and listed; 1522-1527 prove the ledger rules.

### Fixed: flakes and guards round 5 (review of the flakes round, 2026-11-25; includes the `:host_domains` rename)

- **Upgrade: rename `config :samen_core, :ash_domains, [...]` to `config :samen_core, :host_domains, [...]`.** samen reused
  Ash's own key for the `:samen_core` application as its host-domain registry, so `Ash.Resource.verify` read the host's
  not-yet-compiled domains while samen_core compiled as a dependency and printed `Demo.Crm is not a Spark DSL module` (nine
  warning blocks per host build, and the inclusion check skipped there). Every reader (catalog, MCP, data map,
  no_plaintext_pii, pii_reads, `samen.verify.*`, erasure) now goes through `Samen.HostDomains.registry/0`. Your own
  `config :my_app, ash_domains: [...]` is unchanged, and so is Ash's check on samen_core's own build. For this release the
  old key is still read when `:host_domains` is not configured, with a deprecation warning, so an un-renamed host never
  sees an empty registry (the verifiers that fail on zero resources still do). `mix samen.gen.app` / `samen.gen.scope`
  emit and edit the new key; the five config goldens moved with it. Measured: demo `MIX_ENV=test mix deps.compile samen_core
  --force` went from 9 such warnings to 0.
- **`Samen.OrgIdPinnedGuard.walk/3` (host-visible).** `repos:` is no longer what turns the query watch on: the watched repos
  are derived from the walked resources (read and mutate repo), united with any you pass, and a Postgres-backed resource
  whose repo cannot be resolved fails the walk by name. A query issued by a process the build started (`$callers`, a `Task`)
  counts. An action that takes `org_id` as an argument and sets it in a `before_action` hook (`Marketing`'s `Send`) is no
  longer counted as exercised: the report has `hook_set`, `hook_set_unlisted` and `hook_set_unproven`, and a host lists each
  such action in `hook_set:` with a reason and the named behavioural test that proves a foreign org is refused (the walk
  checks the test is in the file). The three host guards assert both lists are empty. Hosts that pass `repos:` keep working.
- **`Samen.VaultTokenAssert` takes only text (host-visible).** `refute_vault_token/3`, `assert_vault_token/2` and `leaks/2`
  accept a binary or iodata and flunk, naming the input, on `nil` or anything else (they used to `to_string/1` it, so
  `refute_vault_token(nil)` passed). No call site in the five suites passed one. The `phx-` blanking is anchored to an
  `id="phx-..."` attribute.
- **Marketing `Send :create_checked`:** an authorized org-A actor passing `org_id: B` for a subscriber in B is a tested
  refusal that names the pin that refused it (it depended on `before_action` hook order only); a subscriber lookup that
  FAILS is reported (`Samen.Observability.Failure`, `marketing_send_subscriber_lookup`) and refused with its own message
  instead of "subscriber not found". **Freight `ApiKey :create`:** the minter is checked against the org the row is created
  in, not the one the changeset was built with.
- **Vault-token bare guard** now sees assertions that span lines, pipes, captures, `Regex.match?` / `String.match?`, every
  regex delimiter, `String.contains?` with a list and module-attribute patterns; an exemption is a trailing
  `# bare-vt_-ok: <why>` and the exact set is pinned per file. The generated `record_api_test` checks the body with
  `refute_vault_token(boundary: true)`.

### Fixed: authorization and honesty round 5 (evaluation 2026-11-24; tenant roles, authorization and honest reads)

- **Fixed: a signed-in `:viewer` acted as a `:member` on the tenant list surfaces, CSV export, file bytes and the profile
  page.** `Samen.Web.Plane.scope/2` (through `Mount.scope/2`) gave every tenant actor a fixed `role: :member`; since a real
  spine login can pass an armed host, a viewer could create and delete companies and contacts (and, where a policy reserves
  it, anything else a member may) through the generic CRM list screens, and CSV export and file bytes ran as a member. A
  new shared resolver, `Samen.Web.TenantActor.scope/3` (over the same `Settings.Reads.actor_in_org/3` +
  `Samen.Auth.OrgActor` the notification pages use), builds the scope from the person's ACTIVE membership: the role and the
  per-org user id. On an armed host a person with no active membership is refused (the denied card, or 403 on CSV and
  bytes) and a failed lookup is an error state (the unavailable card, or 503). A refused list page takes its list context
  away (`Samen.Web.ListLive.refuse/1`): a later `toggle_archived`, `restore` or any other list event reads nothing and
  writes nothing, including after a suspension or after `?org=` moves to an org the person holds no membership in. Nothing
  ever falls back to a default role: on an armed mount a socket that never ran the tenant gate (no pinned principal) and a
  `{:dev, _}` principal are refused too. The disarmed dev posture and the operator plane are unchanged
  (`TenantActor.system_scope/2` names the fixed `:member` scope where it is really meant). Converted:
  `CRM.ContactsLive`, `CRM.CompaniesLive`, `CRM.ContactLive` (the detail page: edit and delete), `Csv.ImportLive`,
  `Marketing.LeadsLive` (the list scope its restore runs under), `Csv.ExportController`, `Files.BytesController` and
  `Settings.ProfileLive` (CSV and bytes expose the role they acted with as the `:samen_acting_role` conn assign;
  `ProfileLive` refuses a save when nobody is acting instead of rebuilding a scope from a nil role). A session carrying
  both the legacy `samen_current_user` key and the spine token acts as ONE person everywhere: `CurrentOrg.principal_key/2`
  is the single order (the legacy key when the host's `:authorized_orgs` seam grants it an org, the spine credential
  otherwise) and `principal_id/2`, `Settings.Reads.principal_ref/3` and `authorized_orgs/2` all follow it, so CRM, files,
  CSV and profile, Billing elevation, AI agent consent and audit attribution name the same person. **A new framework
  sign-in drops the legacy `samen_current_user` key** (it used to survive `finish_login`, so signing in over another
  person's legacy session kept acting as them); logout clears both keys.
  **Generated `--live` screens** (index, show, form) read the role from the same resolver instead of
  `TenantRole.membership_role/3` (whose fallback for "no membership" was `:member`) and show the same two states. The shared
  pieces the remaining conversions use are `TenantActor.assign_actor/2`, `TenantActor.Components.actor_refused/1` and
  `TenantActor.refuse_events/0,1`. `Samen.Web.TenantActorGuardTest` holds per-file ratchets over the `Mount.scope/2` /
  `Plane.scope/2` calls in samen_web that are not converted yet (every spelling: the `&Mount.scope/2` capture, an `as:`
  alias, an `import`, `apply/3`), over literal tenant actor maps, and over callers of `system_scope`, `admin_scope` and a
  role-less `user_scope` (a literal `nil` role included); its baseline total is pinned, and driftwood and pawchart ratchet
  their own request-path sites. The literal-role detector counts an id-less `%{org_id: o, role: :admin}`, a nested map, a
  `%{actor | role: :admin}` update and `Map.put`/`Map.merge` of a literal role; `except: [scope_kind: 1]` no longer reads as
  excluding `scope`, and an `alias ...,` split over two lines is seen. The hosts' seeds, workers and game days that spell a
  role are listed by file and count.
  **Upgrade notes:** (1) an ARMED host whose signed-in users have no active `Identity.Membership` row in the org they act in
  (a legacy `samen_current_user` host that never created one) now gets the denied state on those screens, and 403 on CSV
  export and file bytes, instead of acting as a member; create the membership rows. (2) A CRM, CSV or files mount now
  needs the `:identity_namespace` label (the host's Identity namespace, as driftwood and pawchart set it): without it the
  membership lookup cannot resolve `<namespace>.User`, so every armed user sees the unavailable state (or 503) and the
  failure is logged on each request. (3) `socket_scope/2` on an armed mount refuses a socket the tenant gate never ran on:
  mount `ContactsLive`, `CompaniesLive` and `ProfileLive` only in a `live_session` carrying
  `{Samen.Web.TenantAuthz, :require_tenant}` (the router macros do). Sabotages 1402 to 1430 and 1436 to 1446.

- **Fixed: the file-bytes and CSV-export routes answered 503 "no mount" on every host.** `samen_files_routes/3` and
  `samen_csv_routes/3` emitted `GET <path>/:id/bytes` and `GET <path>/export/:resource` without
  `assigns: %{samen_mount: mount}` (the ICS route has it) and no host pipeline sets it, so through any real router every
  request was a 503, including the `/files/<id>/bytes` links the files UI renders; the tests that said "via the mounted
  route" set the assign by hand. Both routes now carry the mount and work: a member downloads an active file's bytes and
  exports a CSV, a viewer gets what the policies give a viewer, a person with no active membership gets 403, and a
  quarantined file is not served (tests drive the real router with a real login, in samen_web, driftwood and pawchart). Now that
  they are reachable they are hardened: uploaded bytes are sent with `X-Content-Type-Options: nosniff` and, unless the
  type is a safe inline one (png, jpeg, gif, webp, pdf, plain text), as an attachment under `Content-Security-Policy:
  default-src 'none'; sandbox; frame-ancestors 'none'`, so an uploaded HTML file can neither run as a page on the app's origin
  nor be framed; a CSV export is refused with 413 above `Samen.Web.Csv.max_export_rows/0` rows (`config :samen_web,
  Samen.Web.Csv, max_export_rows: n`, default 100,000) by a scoped count BEFORE any row is read or vault-resolved (an
  org above the limit costs one aggregate, not a full scan; a count that fails refuses too), and an export that fails
  answers with fixed copy rather than the reason term. **Both are audited** (`Samen.Web.AccessAudit`, through
  `Samen.AuditChain.Writer`, the sink the sample-data load and the DSAR export use): a `csv_export` line (actor, org,
  resource, row count, outcome) and a `file_download` line (actor, org, file id, byte size, outcome), refusals
  (403, 413, 422, quarantined) included. Like the DSAR export, a delivery is gated on its line: if the line cannot be
  written the response is 503 and nothing is sent. Sabotages 1414 to 1417 and 1431 to 1435.

- **Fixed: a `:viewer` could create, edit and delete CRM contacts.** `CRM.Person` create, update and destroy (archive and
  restore included) were `OrgScope` only; they now carry the member-or-above gate `Company` has. Reads and `reveal_person`
  are unchanged. The in-app sample-data offer is pinned to the same bar by a test. Every screen that writes a Person now
  acts as the signed-in person, so the gate holds end to end: the contacts list, the contact detail page (edit, delete),
  the CSV import (Person and any other member-gated resource of the mounted domain) and the leads lens. Tests log in
  as a real viewer and a real member and assert the database. Sabotages 1418, 1419 and 1427 to 1430.

- **Fixed: the Support, Billing and Marketing pages acted as a fixed `:member` (so a `:viewer` created and changed tickets,
  authored knowledge-base articles and created customers), and a billing page opened by an admin kept its admin actor after a
  demotion.** These pages now act as the signed-in person (their membership role), show the denied or the unavailable state,
  reading nothing, when there is no active membership or the lookup fails, and re-resolve who acts before every event, so a
  member suspended or demoted while a page is open is judged by the membership as it is now: the ticket inbox, ticket page
  (status, conversation, reply) and knowledge base; billing overview, invoices, plans, dunning, usage and settings; marketing
  campaigns, campaign (compose and send) and segments. **Roles:** ticket, conversation and status writes are member-or-above
  (the kernel already said so); a reply, authoring or editing a KB article and creating a billing customer are member-or-above
  (the message, article and customer resources only check the org, so the page now checks the role); publishing a KB article,
  every subscription, plan, price, invoice and entitlement write, every campaign and segment write, subscribing and opening
  the payment portal are admin-or-above, and so is sending a campaign to a segment (consent and suppression are still
  enforced). The pages offer a write control only to a role that can use it (`:can_write` for member-ranked controls, the new
  `:can_admin` for admin-ranked ones); reads stay open to every active member. **Upgrade notes:** host code and tests that
  drove these pages without a signed-in person on an armed host now get the denied state; log in as a real person with the
  right role. A host that called `Samen.Web.Support.KbReads.publish_article/3` with an org id is unchanged; it also takes a
  `%Samen.Scope{}` now, which the page passes so a member's publish is refused. `Samen.Web.TenantActor` gains
  `write_scope/3` (the acting scope on an armed tenant plane and nothing else: anything that is not a `%Samen.Scope{}` raises there; only the disarmed dev posture and the operator plane get the posture's admin elevation (superseded: the operator plane now
  answers a read-only scope; see "Changed: a tenant page on the operator plane is read-only")),
  `administrable?/2`, `admin?/1` and `member?/1`. No migration. Sabotages 1528 to 1536.

- **Fixed: the rest of the CRM pages and the Work pages acted as a fixed `:member`, and a `:viewer` could enroll contacts into
  email sequences.** These pages now act as the signed-in person (their membership role), and show the denied or the
  unavailable state, reading nothing, when there is no active membership or the lookup fails: the CRM company detail page
  (edit, delete, billing link, log activity), pipeline, calendar, dashboard, mailbox, contacts gallery and sequences (enroll),
  and the Work tasks list, task detail (status), projects (create, archive), timeline and task tree. A viewer could create and
  archive tasks and projects and edit and archive companies through them; they now get a refusal. **Policy gate added:**
  Outreach `Enrollment` `:enroll`, `:pause`, `:resume` and `:stop` had no role rule (org scope only) and are now
  member-or-above, like the other CRM and Work writes (`Sequence` writes and `Enrollment` destroy stay admin; reads are
  unchanged; the system actions are closed to actors in the next entry). **Upgrade note:** a host that enrolls or pauses enrollments with a `:viewer` actor (or with
  an actor carrying no role) now gets a forbidden error; run those as a member or above, or with `authorize?: false` in a job.
  No migration. Sabotages 1470 to 1478.

- **Fixed: an open page kept the role it had at its last navigation.** A member suspended or demoted while a converted page was
  open could keep sending write events (create, delete, enroll, status change, restore, CSV import) and they ran with the old
  role: every handler reused the scope resolved at the last `handle_params`, and so did the list context and any form built at
  load. `Samen.Web.TenantActor.assign_actor/2` now attaches a `:handle_event` lifecycle hook (once, ahead of the `ListLive` hook
  and the view's own `handle_event/3`) that resolves the person again for the page's org before EVERY event. Still acting:
  `acting_scope`, the list context and the forms built at load follow the current role, so a demotion takes effect on the very
  next event. Denied or unavailable: the page switches to the refused state and the event is halted. The refused state carries
  no data: the list context and page are cleared and the view runs the same load a refused navigation does (an optional
  `actor_lost/1`), so a record's name in a topbar (the company, the contact's full name, the task title), the forms, the tiles
  and the profile are dropped, and the profile shows the refused card for the unavailable state too. This covers the tasks, task, projects, company, contact, contacts, companies, sequences and CSV import pages and the
  other converted pages through the same call; the notification inbox (events and realtime messages) and preferences resolve the
  recipient their own way and carry the same guard. Cost: two identity queries per event (the user, then the membership),
  re-read every time, never cached across events. The refused card gains a "Check again" button (`retry_actor`) that resolves
  the person again and reloads the page when they act; a page with no URL to go back to (an embedded view, or one whose org
  resolved late) reloads in place (`actor_regained/1`) instead of doing nothing. A view that builds something from the scope
  exports `actor_changed/1`. The Edit contact button follows the write role like the other pages' controls. The generated
  `--live` index and form screens had the same bug (they submitted a form built at load with the role of that moment) and now
  attach the same guard; **upgrade note:** re-generate (`mix samen.gen.resource --live`) to get it, an already generated
  screen keeps the old behavior. No migration. Sabotages 1479 to 1483 and 1502 to 1507.
- **Fixed: viewers were offered write controls, a refused request still wrote, and a missing company crashed its page.**
  The create, edit, delete, enroll and status controls of the company, contact, companies, contacts, tasks, task, projects,
  sequences and import pages are shown only to a person who may write (`Samen.Web.TenantActor.writable?/2`: the plane AND at
  least the member role, assigned as `can_write` so a replay shows the controls its person saw); what the pages allow is
  still the kernel policy. A viewer's billing-link request no longer registers
  the org's custom field before the update policy refuses it (`link_billing_customer` asks the policy first). `edit_company`,
  `validate_edit` and `save_edit` (and the contact twins) for a record that was not found are no-ops instead of a crash.
  Sabotages 1493 to 1495 and the viewer tests for the forms built at load (1484, 1485; 1473 is the event-time mutation alone).
- **Fixed: Outreach system actions were open to every actor, and Mailbox rows to every tenant actor.** `Enrollment`
  `:advance_due`, `:due_scan` (an unfiltered cross-org read) and `:system_advance`, and `StepSend` `:queue`, `:mark` and
  `:requeue`, were `authorize_if(always())`. The four internal ones (`:system_advance`, `:queue`, `:mark`, `:requeue`) are forbidden to every actor and keep working as the
  `authorize?: false` calls `Samen.Sequences` and the send worker make; `:due_scan` and `:advance_due` are authorized only for
  AshOban's own interaction (the `:sequence_step_due` trigger). Mailbox `Connection` and `MailMessage` writes were org scope
  only; the sole writer is `Samen.Mailbox.Sync` (`authorize?: false`), so create, update and destroy are now forbidden to every
  actor. `reveal_connection` and `reveal_mail_message` checked the reveal grant for a caller-supplied `actor_id`, so any actor
  could name an operator who holds a grant and ride it: the argument is gone and the grant is checked for the actor that runs
  the action. **Upgrade note:** a host that wrote Outreach system actions or mailbox rows with a tenant actor, or passed
  `actor_id` to a Mailbox reveal action, gets a forbidden or an unknown-argument error; run those as the system
  (`authorize?: false`) or as the actor that holds the grant. No migration. Sabotages 1486 to 1492.

- **Fixed: every generic `reveal_*` probe action trusted a caller-supplied identity and answered anyone.** The 19 probes
  ("does that id hold a live reveal grant on this subject?": CRM `reveal_person`, Identity `reveal_user` and
  `reveal_invitation`, Billing, Marketing, Support (2), Automation, Primitives (2), AI `reveal_agent_run`, Chat (2), the
  `demo`, `driftwood` and `pawchart` hosts, and the three generator templates) took an `actor_id` argument and were
  `authorize_if(always())`, so any code path, with any actor or none, could ask about anyone's grants. They are now one
  implementation, `Samen.Reveal.GrantProbe` (the Mailbox pair uses it too): the grant is checked for the actor that RUNS the
  action, a missing actor is denied, there is no identity argument, and the policy is `authorize_if(actor_present())`. A
  declared reveal action (`reveal :name` in `pii do`) now fails the build unless it has exactly this shape:
  `run({Samen.Reveal.GrantProbe, _})`, arguments exactly `[:subject_id]`, and a `policy action(:name)` whose only check
  is `authorize_if(actor_present())`; any other `authorize_if` or `authorize_unless` that can apply to it (`always()`,
  `expr(true)`, a custom check, in a `policy`, a `policy_group` or a `bypass`) and any `bypass` other than AshOban's own
  interaction are refused. `Samen.Transformers.RevealActions` enforces it at compile time on every resource that
  declares a reveal action, so hosts and
  generated apps get it with no CI step (`Samen.Pii.Info.reveal_probes_examined/1` records what it examined). **Upgrade
  note:** drop `actor_id:` from any call to a reveal probe action (it is now an unknown-argument error) and run it with the
  actor that is asking; a reveal action of your own that is not of that shape stops compiling,
  so give it `run({Samen.Reveal.GrantProbe, label: :field})`, the one argument `subject_id`, and `authorize_if(actor_present())`; **re-generate** (or
  copy) the `vertical.ex` / `--api` / `--live` resource templates. No migration. Sabotages 1508 to 1511 and 1517.

- **Fixed: the Automation and AI-agent system actions were open to every actor.** Workflow `:scan_due` and `:dispatch_due`,
  Reminder `:due_scan` and `:fire`, Escalation `:due_scan` and `:advance_step`, and the agent Run `:due_scan` and
  `:resume_due` were `bypass … authorize_if(always())`, and each `due_scan` is a read with no org filter, so any actor could
  read every org's due rows and run the trigger's write. They are now authorized only for AshOban's own interaction (the
  triggers keep working) and forbidden to every actor. Workflow `:operator_kill` and `:operator_rearm` were open to every
  actor too; they are forbidden, and both callers (`Samen.Automation.Health`, after its operator-role gate, and the rate
  breaker) already run `authorize?: false`. The automation Run log's `:create` and `:update` bypass is forbidden to actors
  (the kernel pipeline writes it as `authorize?: false`). The agent Run's `:expire_due` (the `:agent_proposal_expiry`
  trigger) is the scheduler's like its siblings, and every other agent Run write (`:advance`, `:park`, `:cancel`, …) is
  forbidden to actors: `Samen.AI.Agent` runs them all as `authorize?: false`. Escalation's `:open`, `:refresh`, `:resolve` and `:cancel` were open to every actor with
  no org check; they are forbidden too (`Samen.Automation.Escalate` runs them as `authorize?: false`). **Upgrade note:** a host that ran these actions, or wrote Run rows,
  with a tenant actor gets a forbidden error; run them as the system (`authorize?: false`) or let the trigger run them.
  No migration. Sabotages 1512 to 1516 and 1518 to 1521.

- **Fixed: `Samen.Webhook.deliver/4` raised `FunctionClauseError` on any non-empty endpoint list, discarded the `:multi` it
  was given, and answered `{:ok, 0}` when no `:endpoints` were passed.** It now enqueues one job per active, subscribed
  endpoint. With `:multi` it returns `{:ok, count, multi}`: **upgrade note:** run the RETURNED multi (`Ecto.Multi` is
  immutable, so the multi you passed in never held the jobs). Without `:endpoints` it reads the record's org rows from the
  `:webhook_endpoint_module` on `:webhook_repo` (or `:repo`); with neither configured it returns `{:error, :not_configured}`
  and a failing lookup returns `{:error, :endpoint_lookup_failed}`, where it used to claim `{:ok, 0}`. The lookup reads only the
  org's UNARCHIVED rows (a raw query does not get Ash's archive filter, and archiving leaves `status` alone, so an archived
  endpoint still `:active` would otherwise have received payloads). A failed enqueue is
  `{:error, reason}`. Nothing in the framework or the three hosts calls `deliver/4` today. Sabotages 1387 and 1388.

- **Fixed: a member could un-quarantine a File.** `status` was an input of the generic `File` `:create` and `:update`, so
  `%{status: :active}` from any member skipped the scan that `Samen.Files.promote/3`, `previewable?/1` and `fetch_bytes`
  rely on. `status` is no input of any actor write now (a new row is `:quarantined`); the scan-gated `Samen.Files.promote/3`
  sets `:active` through a new system action `File :promote` that no actor, an admin included, may run. `archived_at` is no
  input of `File :create`/`:update` either (use `:archive` and `:restore`). `File :update` takes `filename` and `metadata` only (plus
  `storage_key` and `org_id`, which `ChokepointGuard` and the org pin still refuse to change): `content_type`, `size_bytes` and
  `uploaded_by_id` are facts the upload records, and the byte route serves with the stored content type, so a writable one let a
  member turn a scanned text file into `text/html` or javascript and skip the type and size checks. **Upgrade notes:** code that
  rewrote `content_type`, `size_bytes` or `uploaded_by_id` through `File :update` must go through `Samen.Files.upload/3`; a host or test that wrote
  `status:` through `File :create`/`:update` must use `Samen.Files.promote/3`; to archive or restore a file use the
  archive and restore actions, not `archived_at`. Sabotages 1371, 1372, 1392 and 1393.

- **Fixed: notifications were readable and writable across recipients.** `Notification` and `NotificationPreference` were
  `OrgScope` only, so a viewer could create, update or destroy any recipient's notification, any member could read every
  notification of the organisation, and any member could write another user's `NotificationPreference` and switch their alerts
  off. New check `Samen.Policy.RecipientOnly`. Now: a user reads and marks read only their own notifications (and, for a
  member or above, the rows the engine addresses to the organisation, `recipient_id == org_id`); the operator plane still reads
  the org's rows, masked; no actor creates a notification (`Samen.Notifications.Engine` creates them with `authorize?: false`);
  only the recipient or an org admin destroys one (a row addressed to the ORGANISATION is one shared row: destroying it needs an
  admin; marking it read stays a member's, as before, and is shared state); nobody edits another recipient's notification, and
  an update takes only `read_at` and `status`, with `status` only ever set to `:read` (the one transition the inbox performs). A user creates, updates and destroys only their own `NotificationPreference` (an admin included
  gets no exception: no screen needs one), and its `recipient_id` is not editable. In `samen_web` the inbox and the settings
  panel act as the signed-in user, derived from the SESSION: the framework login (`POST /login`, which writes
  `samen_session_token`) or the legacy BYO session user resolves, through `Samen.Auth.OrgActor` (`Samen.Web.Settings.Reads.actor_in_org/3`),
  to the per-org `Identity.User` id AND the member's real role (so a viewer is a viewer there, not a member). A principal with no
  ACTIVE membership in the org gets no access, and a failed lookup is an error state on the page, never an empty inbox: a realtime
  notification on such an inbox reads nothing and sets no unread count. The
  `:recipient_id` mount label no longer names a recipient, the `:current_user_id` label and the `?recipient=` and `?user=`
  parameters are dev legs honoured only in the disarmed posture, and a session that resolves no user (a disarmed dev host) sees
  the org-addressed rows only and says so. The other settings screens (profile, security, API keys, invitations, reveal
  approvals, billing settings, onboarding, replay) now find the framework-login user too, through `Settings.Reads.current_user_id/3`,
  and when `?org=` switches them to another org they re-derive the user for THAT org (`Settings.Reads.reresolve_user/3`; no active
  membership there is the no-user state), never keeping the id of the org they mounted on.
  Chat @-mentions are addressed to the mentioned participant's per-org user (`principal_id` of a `:user` participant, which
  `Chat.start_conversation/3` takes from the session), not to the participant row: a participant with no per-org user (an
  operator-staff participant, or one added without a `principal_id`) is not notified, and the mention preference is keyed on the
  user id, so its owner can manage it. **Upgrade notes:** a host that created notifications or preferences with an actor must
  use the engine or `authorize?: false`; a host that showed the whole org's notifications to every member now shows each
  member their own plus the org-addressed ones; a host that wired the `:recipient_id` or `:current_user_id` mount label must sign its users in through the
  framework login or the legacy session user (the labels are dev-only now); code that added a chat participant meant to be
  mentioned must pass `principal_id` (the per-org user id); code that destroyed an org-addressed notification as a member needs
  an admin, and code that wrote a `status` other than `:read` through `Notification :update` must use the engine. Sabotages 1373 to 1376, 1384 to 1386, 1389 to 1391 and 1398 to 1401.

- **Fixed: an armed host redirected every framework login to `/login`.** The host `:browser` gates `DriftwoodWeb.Auth` and
  `PawChartWeb.Auth` admitted only the legacy `samen_current_user` session key, but the framework login (`POST /login`) writes
  only `samen_session_token`. A live spine session is now an authenticated principal there too; an unknown, revoked or expired token is
  not. **Upgrade note:** a host that copied these gates must add the same clause. Sabotages 1396 and 1397.

- **Fixed: a Tagging accepted any subject, including an id from another organisation.** `subject_key` and `subject_id` were
  plain scalars checked only by `Samen.Web.Tags.attach/5`, so a direct `Ash.create`, the automation `add_tag` action or a
  host's own code could anchor a tag to a nonexistent object or to another tenant's row. New change
  `Samen.Policy.SubjectInOrg` on `Tags.Tagging`: `subject_key` must resolve (the `Samen.ObjectKey` rule, under the Tagging's own
  host namespace) to a compiled resource with an `org_id`, and the row must exist in the write's organisation, read on the
  write repo; a lookup that cannot run refuses the write. It holds on `authorize?: false` writes too. **Upgrade note:** code
  or seeds that tagged a made-up subject (a key no resource answers to, or an id with no row) now get an error; tag a real row
  of the same organisation. An ARCHIVED subject row is refused too, as `Samen.Web.Tags.attach/5` always did (its resolve reads
  through Ash, which hides archived rows), and a client-supplied key never creates an atom (`Module.safe_concat`). The check is
  existence in the organisation, not the subject's own read policies: the web helper still resolves the subject under the
  viewer's scope first, but a direct write or the automation `add_tag` action is not held to the subject's read policies.
  Sabotages 1377, 1378, 1394 and 1395.

- **Fixed: an admin's direct `Analytics.ProductEvent :append` bypassed every gate `Samen.Analytics.track/1` applies** (registered
  event name, catalogued prop keys, no PII-shaped `entity_ref` or value). `:append` is now the system door only: no actor, an
  admin included, may run it, and `track/1` (which writes with `authorize?: false`) is the one way a `pae` row is written.
  **Upgrade note:** code that appended product events with an actor must call `Samen.Analytics.track/1`. Sabotage 1379.
- **Fixed: `Primitives.SearchIndex` could register a vault-routed field.** The create never ran `SearchIndexGuard` (only the
  query path did). Create and update now refuse a `resource_name`/`field_name` that names a `pii_attribute` of the resource
  (or its storage column), and refuse a `resource_name` that is not a loaded Ash resource, on every path including
  `authorize?: false`: a resource whose PII declarations cannot be read is never registered. **Upgrade note:** a search index
  row naming a resource module that does not exist is now an error. Sabotages 1380 and 1381.
- **Fixed: a calendar event could end before it starts.** `Calendar.Event` create and update refuse `ends_at` earlier than
  `starts_at` (equal instants are allowed; no end is allowed). On an update that changes only one of the two, it is compared
  against the stored other; a stored value that cannot be read refuses the write. **Upgrade note:** an existing event whose
  stored end precedes its start can still be edited in other fields, but an edit that touches either instant must leave
  them ordered. Sabotage 1382.
- **Fixed: a saved view could store typed filter-box text for a vault-routed field, and its documentation overstated what is
  refused.** `Samen.Web.SavedViews.Params.serialize/4` now refuses (`{:error, {:vaulted_field, field}}`) a non-empty
  filter-box text when any of the surface's `filter_fields` is vault-routed, and `restore/2` drops such a stored text. The
  moduledocs now say exactly what is stored: the filter-box text of a surface whose filter fields are all non-vaulted, and
  structured predicate values on non-vaulted fields, are stored as typed; no PII detection is attempted on them. Sabotage 1383.

### Security: identity authorization, round 3 (role management, sessions, invitations, org slugs and API keys)

- **Fixed: an admin could demote, suspend or re-role an owner or a peer admin.** `Samen.Policy.ManageRole` judged only the
  role a membership write was SETTING, so `%{role: :member}` (or `status: "suspended"` together with a lower role)
  passed for an admin against an owner's or another admin's row. A write on an existing membership (update, destroy) must
  now out-rank BOTH the role the row holds in the database and the role being set. The stored role is read by primary key
  on the write repo, never from the record in hand (which may be stale or carry `%Ash.NotLoaded{}` for `role`); a row it
  cannot read refuses the write. `Samen.Scope.Role.may_manage?/2` is strict, so an owner cannot demote, suspend or remove
  another owner either: no update or destroy of an owner's membership passes `ManageRole`. A caller that relied on an admin
  editing an owner's or a peer admin's membership now needs an owner (for an admin) or no longer can (for an owner).
  Sabotages 1322 and 1323.
- **Fixed: an admin could demote an owner or a peer admin by adding a second, lower membership row.** The session resolver
  takes a user's lowest-ranked active membership in an org, so `Membership :create` for an existing member's `user_id`
  with role `:viewer` made that member resolve as a viewer, and the member could not remove the row (that needs an
  admin). `Membership :create` now refuses when a row for the same `org_id` and `user_id` exists, on every path including
  `authorize?: false`, and refuses when that check cannot run. Registration, OIDC link, invitation accept and the operator
  seeds each create the user and its one membership together and are unaffected. **Upgrade notes:** code that created a
  second membership for a user in an org now fails with `already has a membership in this org`; change the existing
  row's role or status instead. Sabotages 1334 and 1335.
- **Fixed: `ManageRole` did not see a role set through `Ash.Changeset.atomic_update(:role, …)`.** An admin could make a
  member an owner that way. The check now refuses (errors) any write that sets `:role` through the changeset's atomics.
  Sabotage 1336.
- **Fixed: a suspended member kept their role and their org in an existing signed-in session.** A membership whose
  `status` is not `"active"` (suspended, invited) now confers no role and no org access, the rule an API key's acting role
  and the settings role lookup already applied. `Samen.Auth.OrgActor.active_membership/3` (the
  lowest-ranked ACTIVE membership of a user in an org, `:none` otherwise) now decides `resolve/3` and `resolve_result/3` (the
  session actor's role), `Samen.Scope.ApiKey.membership_for_user/3` (an API key's minter), `authorized_org_ids/2` and `authorized_org_ids_result/2` (the orgs a session may act in, so the org
  switcher and `?org=` no longer reach an org the member is suspended in; it reads every active membership of the
  credential's users in one query), and `Samen.AI.Agent.Approver` (a suspended
  member can no longer approve an agent action). `PawChart.Auth.authorized_org_ids/1` filters on `status == "active"`.
  A suspended user whose only org is the suspended one resolves no org, the same answer as a credential with no
  membership. `Samen.Policy.ManageUser` still ranks a suspended target by its role, on purpose: an admin cannot suspend
  an admin to get around the rank rule. **Upgrade notes:** `authorized_org_ids/2` now needs an active membership as well
  as a `User` row in the org; a host seam that lists orgs from its own membership table must filter on
  `status == "active"` too.
  `ManageRole` returns an error tuple (not `{:ok, false}`) when it cannot read the stored role. Sabotages 1324 to 1327.
- **Fixed: the session cap evicted a live session because of an abandoned expired one.** `Samen.Auth.SessionCreate`
  counted every unrevoked session toward `Org.max_concurrent_sessions`, expired ones included, so with a cap of 2 an old
  session still in use plus a newer expired one made the next sign-in revoke the in-use session. Only sessions that can still
  resolve (unrevoked and not past `expires_at`) count toward the cap now. **Upgrade notes:** none; a credential that sat at its
  cap with expired sessions now keeps its live ones. Sabotage 1328.
- **Fixed: a direct `Invitation` create could set any `status` and left no expiry.** The default `create: :*` accepted the
  public `status` (an admin could create an `"accepted"`, `"revoked"` or junk row) and left `expires_at` empty. `Invitation :create` now accepts `org_id`, `role` and `email` only, and
  every create is `pending` with the 14-day expiry (`Samen.Identity.Invite.ttl_seconds/0`); `Samen.Identity.Invite.create/3`
  keeps setting only the credential-class columns (`token_digest`, `email_bidx`) on top. The default create does not set
  either of them. **Upgrade notes:** code that created
  an invitation directly with a `status:` input now fails with a no-such-input error; use `Samen.Identity.Invite.create/3`.
  Sabotages 1329 and 1330.
- **Fixed: an org admin could set its slug to another org's slug or id.** `Samen.Identity.SlugFree` guarded only
  `Org :open_account`, yet the operator console joins an account's admins, customer, subscription and tickets by
  `org.slug`, so two orgs sharing a slug (or one org's slug equal to another's id) each showed the other's admins, customer, subscription and tickets. `Org
  :update` and `Org :create` now apply the same rule: a slug being set must not be another org's slug or id (an update never collides with the org's own row; slugs are compared trimmed and case-insensitively, so `Acme` and
  ` acme ` collide with `acme`; a check that cannot run refuses the write). **Upgrade notes:** a rename or create onto a
  taken slug now fails with `slug is already taken`. Sabotages 1331 and 1332.
- **Fixed: `ApiKey :mark_used` could be written by an authorized admin.** The action stamps `last_used_at`, the evidence that
  a key was presented, and the admin-gated update policy let an org admin or owner set it to any time. It is now a
  system action: no actor may run it, and the key check's internal `authorize?: false` call (the demo plug, the hosts'
  tests) is unchanged. **Upgrade notes:** a host that stamps `last_used_at` for an actor must do so from its key check
  with `authorize?: false`. Sabotage 1333.

### Security: authorization and erasure, round 4

- **Fixed: an in-org actor could move a row into another organisation, or file one under a foreign `org_id`, on any
  resource.** `org_id` is a public, writable core attribute and `Samen.Policy.OrgScope` filters the pre-image of an
  update only, so every resource whose actions accept `org_id` (every `defaults([update: :*])` resource: CRM, billing,
  support, CMS, work and the host-written ones) let an authorized update write the row into another tenant, and a
  resource whose create policy did not bind `org_id` let an actor create into one. `Samen.Transformers.OrgIdPinned`
  now adds `Samen.Policy.OrgIdPinned` to every resource that has an `org_id`: an authorized update cannot change it
  (an input, or any change an action makes), and an actor's create must carry the actor's own `org_id`. Code running
  with `authorize?: false` (seeds, `Ash.Seed`, `force_change_attribute` in a system path) is unaffected.
  **Upgrade notes:** an update that sent `org_id: <the same org>` as input now fails (`org_id cannot be changed`): drop it.
  An update that needs `org_id` on the record (custom-field validation) loads it with `Ash.load!(record, :org_id)`.
  `Samen.Policy.SameOrgFk` now reads a record's stored `org_id` when the record in hand has it unloaded, where it
  previously skipped the check. It does so only on an update that actually writes a foreign key (any other update
  costs no query), through the WRITE repo (`:mutate`, the caller's transaction, never a read replica), matching every
  primary-key column (a composite key reads exactly its own row). A row whose stored `org_id` cannot be found refuses
  the foreign-key write (`same-org FK check could not read this record's org_id`); it never skips the check.
  Sending the value a row already has as `org_id` passes only when the record in hand has `org_id` loaded; with it
  unloaded the write is refused, because the pin cannot tell the value is unchanged (load it with `Ash.load!/2`).
  `Samen.OrgIdPinnedGuard.walk/2` is the walk the per-host guard tests use.
- **Fixed: `Samen.Web.Settings.Profile.update/4` took the identity of whatever user id it was passed.** It rewrote the
  scope's actor to that id, so a viewer's scope plus another user's id passed `ManageUser`'s own-row branch. It now
  refuses (`{:error, :forbidden}`) unless the scope's actor IS the user being edited; `ProfileLive` builds that scope
  from the session-resolved user (`Samen.Web.Settings.Reads.user_scope/3`), and an operator-plane scope is never given a
  user identity. The profile masking proofs again reach `Samen.Pii.WriteGuard`: they use an operator-plane actor
  that is the edited row, which `ManageUser` allows, so only WriteGuard can refuse the vaulted write, and they assert
  its error. Sabotages 1312 and 1313; 11 re-anchored.
- **Fixed: the `org_id` pin was decided once, when the changeset was built.** A changeset built with `authorize?: false`
  and then run authorized moved a row to another org. `Samen.Policy.OrgIdPinned` now also re-checks in a
  `before_action`, from the authorization the action actually runs with. A changeset built normally and run with
  `authorize?: false` (the notification digest's pattern) is system code at run time and is not re-checked then; an
  `org_id` change on it is still an error from the build, so that pattern behaves exactly as before. An authorized
  upsert that would rewrite `org_id` on a conflicting row, on an identity that does not include `org_id` (an action
  declared `upsert?`, or a run naming `upsert_identity:`), now carries an upsert condition `org_id = <actor's org>`:
  it still updates a row of the actor's own org, and no longer updates another org's row that merely shares the key.
  A run-option upsert on the primary key alone is indistinguishable from a create and is not covered. An atomic
  update whose own change writes `org_id` after the pin looked is refused too (a guard test, not a fix: it already
  was). Sabotages 1317, 1318.
- **Fixed: `Samen.Policy.ManageUser` passed an admin for a target with no id** (the template record of a bulk or
  query-based write), reading it as a membership-less viewer. It now refuses. No bulk User write exists today.
- **Fixed: a viewer could edit another user's handle, name and emails, suspend an admin, or reactivate themselves; any
  in-org actor could create or destroy a user row.** `Identity.User` writes rested on `OrgScope` alone. A user now edits
  their own profile fields; changing another user's row, anyone's `status`, or destroying a user needs the rank rule
  membership updates use (`Samen.Policy.ManageUser`: at least `admin` and strictly above the target's highest membership
  role in the org; nobody changes their own `status` or destroys themselves), and creating a user row needs `admin`.
  **Upgrade notes:** `Samen.Scopes.Identity.Blueprint.define_user` takes the membership module (the `use
  Samen.Scopes.Identity` mount passes it, so mounts are unaffected). A screen that edits a profile must act as the user it
  edits: `Samen.Web.Settings.Profile.update/4` refuses (`{:error, :forbidden}`) any scope whose actor is not the user
  being edited, so build the scope with `Samen.Web.Settings.Reads.user_scope/3` from the identity the session resolved
  (`ProfileLive` does). It never rewrites the actor itself. A test that
  changes a user's own `status` as that user must act as an admin over a lower-ranked user instead.
- **Fixed: erasing a principal account could leave a keyed hash of the erased person's email in place.** The blind-index
  arm only ran for specs a host had installed (`Samen.Erasure.install_default_specs/1` at application start), so a host
  that did not call it reported a successful erasure with `email_bidx` still matching the email if the person
  re-registered, and no host cleared the `Identity.LoginFailure` counters keyed on that index. The arm now derives its
  specs from the host's live schema at erasure time (`Samen.Auth.BlindIndexErasure.derived_specs/1`: Credential and
  Invitation `email_bidx`, AuthToken `sent_to_bidx`), and purges the login-failure counters keyed on the erased index
  and on the credential id. A per-tenant data-subject shred still leaves the shared credential alone. `uncovered/1` and
  a per-host guard test assert every blind-index column is covered, through the same domain lookup the runtime uses.
  An invitation is the inviting organisation's own record with its own subject (ADR-046 section 4.1, decision 1b): a
  principal-account erasure clears the person's credential index and does NOT reach the invitations other
  organisations addressed to that person (their `email_bidx` and email vault rows stay until the invitation itself is
  erased as a subject, which does tombstone its index).
- **Fixed: an erasure that could not clear a blind index destroyed the subject's key and only then failed.** The
  coverage check now runs BEFORE anything irreversible (`Samen.Auth.BlindIndexErasure.plan/1`, called first by
  `Samen.Erasure.shred/2`): an unregistered `_bidx` column returns `{:error, {:blind_index_uncovered, [{resource,
  column}]}}`, and a derivation that finds no resources at all returns `{:error, {:blind_index_no_resources,
  lookup_options}}` (the `:resources` / `:domains` / `:otp_app` that were given), instead of reading as "nothing to
  clear". Either way the key is live, nothing is sealed and no report is written, so the operator fixes
  the registration and retries. `shred/2` takes `:resources`, `:domains` and `:otp_app` for that derivation; an explicit
  `:bidx_specs` list is the caller's own scope and is neither derived nor checked. `Samen.Retention`'s shred sweep
  reports any refused or failed shred through `Samen.Observability.Failure` (`write=retention_shred`, the error tag,
  the subject's record id) every sweep, and never counts that subject as erased.
- **Fixed: a subject export decrypted authentication secrets.** `Samen.Dsar.export_subject/2` walked every vault row of
  the subject id, and a Credential vaults its TOTP secret and recovery-code digests under `:pii_secret` keyed on the
  credential id, so a tenant-plane export of that id returned them in clear. Authentication secrets are never part of a
  subject export: the walk excludes secret-class vaults (`Samen.Vault.Class`, `:pii_secret` plus any host vault under
  `config :samen_core, :secret_vaults`), decided by the vault a field is routed to and never by its name.

### Security: identity authorization (evaluation 2026-11-13, findings 1, 5, 7, 10, 13, 16)

- **Fixed: any in-org actor could raise a pending invitation to `:owner`, or reopen a revoked one.** `Invitation`'s
  generic `:update` accepted `role` and `status` on org scope alone. `:update` now takes no input and is forbidden to
  every actor; the lifecycle moves only through `:accept`, `:revoke` and `:expire`.
- **Fixed: an admin could mint or edit an API key acting as `:owner`, clear `revoked_at`, or push `expires_at` past the
  365-day ceiling.** On the `ApiKey` resource: create is bounded by `Samen.Policy.MinterRoleCeiling` (actor role >=
  `minter_role`, role required); `Samen.Scope.ApiKey.ClampExpiry` clamps every write that sets `expires_at`; `:update`
  accepts `expires_at` only; revocation is the new one-way `:revoke` action (`Settings.ApiKeys.revoke/3` uses it).
  `Driftwood.Freight.ApiKey` gets the same ceiling and `:revoke`.
- **Fixed: pawchart's MCP resolver authenticated expired keys and promoted a role-less key to `:member`.** The digest +
  not-revoked + not-expired lookup is now `Samen.Scope.ApiKey.active_query/3`, used by demo, driftwood, pawchart and the
  generated key plug; `Samen.Scope.ApiKey.acting_role/1` refuses a key with no real role.
  **Upgrade notes for generated apps:** re-generate or hand-apply `lib/<app>_web/api/key_auth_plug.ex` (the lookup becomes
  `Samen.Scope.ApiKey.active_query(<App>.Operator.ApiKey, digest, now)`; the `# authz-scope:` marker stays on the read);
  any custom key check should do the same. Code that revokes a key through `:update, %{revoked_at: ...}` must call
  `:revoke`; code that sets `Org.org_id`/`plan`/`onboarded_at` through `:update` input must `force_change_attribute` it.
- **Fixed: a viewer could update or delete its own organization.** `Org` update now needs admin+ and destroy needs owner
  (`Samen.Scope.Role`: owner has "full control, including destroy"; the ADRs are silent, so admin-for-update is a
  decision). `Org.:update` accepts `name`, `slug` and `max_concurrent_sessions` only: `plan` and `onboarded_at` are no
  longer inputs, and `Samen.Web.Onboarding.select_plan/4` force-sets a plan it validated against the host's choices. The
  onboarding wizard now acts with the caller's real membership role instead of a hardcoded `:member`.
  Sabotages 1246-1255.

### Security: identity authorization, round 2 (review of the round above)

A read-only review of the work above found that several of its claims did not hold. Each finding was reproduced with a
red test through the real authorization path (a `scope:`/actor, never `authorize?: false`) before it was fixed.

- **Fixed (blocker): `ApiKey :update` extended live keys and revived expired ones**, so "never extends" was false: `nil`
  became `now + 90d`, any later time was accepted, and an admin could do it to an owner-rank key. An update may now only
  SHORTEN: `min(requested, 365-day ceiling, current expires_at)`; `nil` keeps the current value; a legacy row with a
  `nil` expiry may be given a clamped one (the only direction open to it); an already-expired or revoked key refuses
  every update. `MinterRoleCeiling` stays on `:create` only, by decision: an admin shortening or revoking an owner's key
  is the permitted, desirable direction and gains nothing from it. Sabotages 1256, 1257.
- **Fixed: a key row with no `minter_role` authenticated on demo and driftwood with `role: nil`** and passed
  OrgScope-only resources. All four key-check sites (demo, driftwood, pawchart, the generated plug) now call
  `Samen.Scope.ApiKey.acting_role/1` and refuse such a key; the guard test requires it at each site. The
  `acting_role` doc now says only what is wired: no host calls `authorized?/4` at request time. Sabotages 1258, 1259.
- **Fixed: a key's actor identity was not bound to its minter.** Creating a key through an actor now requires
  `membership.user_id == actor.id`, an active membership, and `minter_role <=` that membership's CURRENT role
  (`Samen.Policy.KeyBoundToMinter`); `Driftwood.Freight.ApiKey` force-sets `minter_user_id` from the actor. An
  `authorize?: false` system or seed path remains the only way to attribute a key to someone else. Sabotages 1260, 1261.
- **Fixed: a demoted or removed minter's key kept acting with its old rank.** The acting role is the LOWER of the stored
  `minter_role` and the minting membership's current role (`Samen.Scope.ApiKey.effective_role/2`), computed at use time
  at all four sites, so no per-key sweep is needed. A key whose membership is not `"active"` authenticates no more.
  driftwood's Freight keys record a minter USER id, so the plug finds that user's active membership in the key's org
  (`Samen.Scope.ApiKey.membership_for_user/3`, `Driftwood.Operator.Membership`); a Freight key with no minter user id
  no longer falls back to a synthetic `apikey:` actor and is refused. A membership row cannot be deleted while it still
  has keys (foreign key), so suspension (`status`) is the removal that matters for Identity keys. Sabotages 1262-1265.
- **Fixed: an admin could change `Org.plan` after onboarding.** `Samen.Web.Onboarding.select_plan/4` now needs an
  OWNER (billing is the owner's, per `Samen.Scope.Role`) and refuses once `onboarded_at` is set
  (`{:error, :forbidden}` / `{:error, :already_onboarded}`); the wizard is its only caller (no other tenant path writes
  `Org.plan`). A refused choice or a member's "finish" now shows why instead of re-rendering silently. Sabotages 1266-1268.
- **Fixed: `Invitation :destroy` passed on org scope alone** (a viewer could delete every invitation, singly or in
  bulk). It now needs an admin, like `:revoke`; `:revoke` also refuses a row that is not `pending`. Sabotages 1269, 1270.
- **Fixed: `:revoke` failed OPEN on a partially selected row** (Identity and Freight): a record read without
  `revoked_at` made the in-Elixir `is_nil` check false, so the action answered `{:ok, _}` and the key stayed live. Revocation
  is now `Samen.Scope.ApiKey.RevokeOnce`, an atomic `if is_nil(revoked_at), do: now, else: revoked_at` in the UPDATE
  statement (it keeps the original instant on a second revoke). Sabotages 1271, 1272. Not tested for concurrency: a
  deterministic two-writer interleaving is not constructible in the sandbox.
- **Fixed: `Org :create` accepted `plan`, `onboarded_at` and `org_id`.** It takes `name` and `slug` only. The operator
  console's "New account" uses the new `Org :open_account` (name, slug, plan, org_id), allowed only to an actor scoped to
  the org it files the account under (`Samen.Policy.FilesUnderActorOrg`). Sabotages 1273, 1274.
- **Fixed: `active_query/3` silently skipped the expiry filter for a resource without an `:expires_at` attribute.** It
  now raises unless the resource is on `Samen.Scope.ApiKey.expiryless_resources/0` (today only
  `Driftwood.Freight.ApiKey`, which has no expiry column). Sabotage 1275.
- **Changed: the key-lookup guard test** now detects the cheap evasions (filter with the module first, an alias,
  `Ash.get`/`get_by`, an Ecto `from` on an api-key table, the revoked filter first) and keeps its control cases.
- **Tests: sabotage twins** for the Freight create ceiling, admin floor and `:revoke` (1276-1278); red tests that a
  member or viewer is refused by the wizard's Org writes.

**Upgrade notes (everything in this security series, for a host or a generated app)**

- Keys whose minter was demoted lose rank immediately; keys whose minter's membership is suspended (or, for driftwood
  Freight keys, whose minter has no active membership in the org) stop authenticating. A key with a nil or unknown
  `minter_role` is now refused at every site, including pawchart (previously it was promoted to `:member`, then
  refused there only).
- `ApiKey :update` can only shorten `expires_at`; it accepts `expires_at` and nothing else, and now REJECTS
  `scopes`, `plane`, `minter_role` and `membership_id` (a wider key is a new key). `:create` now REQUIRES `minter_role`
  and a `membership_id` that is the actor's own active membership. Anything that extended a key through `:update` must
  mint a new one.
- `Invitation :update` rejects all input, even with `authorize?: false` (system paths go through `force_change_attribute`
  on a purpose-built action); `Invitation :destroy` needs an admin; `:revoke` needs a pending row.
- `Org :destroy` is owner-only; `Org :update` needs admin+; `Org :create` accepts `name` and `slug` only (seeds and
  helpers `force_change_attribute` `plan`, `org_id` and `onboarded_at` under `authorize?: false`; the operator "New
  account" form calls `:open_account`). Any custom scope that writes the Org with `role: :member` (the old wizard pattern)
  is refused.
- `Samen.Web.Onboarding.select_plan/4` needs an owner and is closed after onboarding.
- Legacy key rows with a nil `expires_at` stay non-expiring: there is no backfill (an update may now give them a
  clamped expiry). Apps generated before this series keep working (their plug already filtered expiry, and the generated
  `api_case` mints with `minter_role`); re-generating the plug is hygiene for the first fix and REQUIRED to pick up the
  role cap and the active-membership check (`acting_role/1` and `effective_role/2`).
- Resource changes only; there is no migration. Test helpers that seed a driftwood Freight key need a real user and
  membership for `minter_user_id` (see `Driftwood.ApiCase.mk_minter/2`); an Identity key's membership must be active.

### Security: identity authorization, round 3 (second read-only review of round 2: one contract regression and holes round 2 assumed closed)

A second read-only review found no bypass introduced by round 2, but one contract regression and several holes round 2's
wording assumed closed. Each finding was reproduced with a red test through the real path before it was fixed; one did not
need a fix (item 10 below). Sabotages 1279-1296.

- **Fixed (regression): driftwood and pawchart answered a membership READ error as a bad key (401), unreported.** Both
  moduledocs promise "a lookup that fails is 503 + Retry-After, reported once". `Samen.Scope.ApiKey.membership_for_user/3`
  now returns `{:error, reason}` for a failed read (distinct from `:error`, no active membership); driftwood's key plug and
  pawchart's MCP resolver report it by name (`driftwood_api_key_membership_load`, `pawchart_mcp_key_membership_load`) and
  answer 503. Demo and the generated plug already did. Sabotages 1279, 1280.
- **Fixed: `Org :open_account` (the operator console's "New account") had no operator role floor, and its comment was false.**
  `save_new` checked no operator role, so an `:operator_readonly` operator could push the event and create an account; `plan`
  was free text; a slug equal to an existing org's slug or id created a second row under that tenant with a forged name. Now:
  `save_new` requires `Samen.Web.Operator.Authz.write_role?/1` (`:operator_admin` or `:operator_support`, the one list the
  webhook DLQ now shares); `plan` must be one the host offers (`Samen.Web.Onboarding.plan_choices/2`, the source `select_plan/4`
  validates against) or blank (the column default), so a host that wires no `:plan_labels` offers none and the plan field
  must stay blank; the resource refuses a taken slug (`Samen.Identity.SlugFree`). **The resource cannot see the operator role**
  (the console acts through the plane's synthetic `:member` scope), so the role gate lives in the console; the action
  additionally requires `context: %{samen_operator_write: true}` (`Samen.Policy.OperatorConsoleWrite`), which the console sets
  only after that role check, so a tenant viewer, member or admin calling `:open_account` directly with its own org id is refused.
  That flag is not a credential: code that can set it can already pass `authorize?: false`. Sabotages 1281-1284.
- **Fixed: a membership's org could be rewritten, and demo/the generated plug trusted the membership's org.**
  `effective_role/2` (every key-check site) now refuses a membership whose `org_id` differs from the key's, and demo's and the
  generated plug's key lookup now select `org_id` (it is not selected by default). `Membership :update` accepts `role` and
  `status` only (`org_id` and `user_id` are fixed at create; `ManageRole` is unchanged); `User :update` and `Role :update` no
  longer accept `org_id`. Sabotages 1285-1288.
- **Fixed: `ApiKey :update` judged liveness and "current expiry" from the struct in hand.** A stale struct of a key another
  actor had just retired could write a later expiry and revive it. The update now carries the filter `revoked_at IS NULL AND
  (expires_at IS NULL OR expires_at > now)` and writes `least(stored expires_at, min(requested, ceiling))` in the statement; a
  stale struct matches zero rows and the update fails. Sabotages 1289, 1290.
- **Fixed: `Invitation :revoke`'s pending check was read-then-write**, so an accept that committed in between was relabelled
  "revoked" while the membership existed. The update is filtered on `status = 'pending'` (`Samen.Identity.OnlyPending`);
  `Invite.revoke/3` answers `{:error, :not_found}` for a stale row. Sabotage 1291.
- **Fixed: `membership_for_user/3` was `limit(1)` with no sort.** Nothing forbids two active memberships of one user in one org
  (there is no unique index on `(org_id, user_id)`), so a Freight key's cap depended on row order. The LOWEST-ranked active
  membership wins. Sabotage 1292.
- **Fixed: a Freight key minted by an actor whose id is not a UUID with an active membership in the key's org was created and
  dead on arrival.** **Behaviour change:** a Freight key's `minter_user_id` must now be the UUID of a
  `Driftwood.Operator.User` with an ACTIVE membership in the key's org; creating one through an actor refuses anything else
  (old fixture-shaped ids such as `"u-1"` or `"user-N"` are refused; a seed or system path with no actor may still attribute a
  key). Freight keys are minted in tests and fixtures only, not in-product. Sabotage 1293.
- **Fixed: wizard and settings role resolution ignored membership status.** `Samen.Web.Settings.Reads.current_membership_result/4`
  (behind the plan step and the API-key, invitation, billing and reveal-approval screens) counted a suspended or invited
  membership as authority; only an active one resolves now. Sabotage 1294.
- **Changed: the expiry-less allow-list no longer lives in samen_core.** A key resource without an `:expires_at` column declares
  `def samen_key_expiryless?, do: true` itself (`Samen.Scope.ApiKey.expiry_enforced?/1`; `expiryless_resources/0` is removed).
  Demo, driftwood and pawchart each test their key-check site's resource, so a renamed column fails in CI instead of as a 500 on
  every request. Sabotages 1295, 1296.
- **Not changed (finding 10):** the per-site `acting_role/1` call is redundant with `effective_role/2`, but the guard test pins
  both calls at all four sites by string and sabotages 1258/1259 mutate that exact site-level call; removing it would force
  rewriting those patches' mutation, so it stays.

**Upgrade notes (round 3)**

- Anything that updated a Membership with `org_id` or `user_id`, or a User or Role with `org_id`, through the default `:update`
  must create the row correctly instead (or `force_change_attribute` under `authorize?: false`); role and status updates are
  unchanged.
- A key resource without `:expires_at` must define `samen_key_expiryless?/0`; the old name-based list is gone.
- Hosts that call `Org :open_account` must set `context: %{samen_operator_write: true}` after their own operator-role check
  (the console does); a host with no `:plan_labels` hook must leave the plan blank.
- Resource changes only; there is no migration.

### Added: meaning in the catalog (ADR-043 §8a)

- **Added: resources and fields carry meaning that the catalog dump and the AI catalogue expose.** Ash `description`
  on resources, attributes and relationships, a `meaning do … end` section (`label`, `synonyms`, `units`), and
  `description:` on `pii_attribute`. `Samen.Catalog.Meaning` reads it and derives `allowed_values`, `max_length` and
  the units Money, Percent and Duration fix. `schema.dict.json` gains `description` and `label` on tables, fields
  and (description) relationships, and optional `synonyms`, `units`, `allowed_values`, `max_length`; `grounding/2`
  and the MCP browse carry the same. The framework describes `id`, `org_id`, timestamps, `archived_at` and `custom`.
- **Added: a literal `vt_` in any string the catalogue entry takes from meaning, a `meaning` field naming a
  non-attribute or naming one twice, and authored units on a unit-fixing type fail compile.** The AI chokepoint
  refuses any metadata string containing `vt_`, so the check scans the reader's whole output with the chokepoint's
  own predicate (`Samen.AI.VtSentinel`): descriptions, labels, synonyms, units, `allowed_values`, and logical names.
  Physical table and column names are not meaning text and are covered by a catalogue walk test in each host.
- **Changed: the CRM scope blueprint, `Samen.Fragments.CorePerson` and demo's CRM resources are described**; the three
  committed `schema.dict.json` files are regenerated. No database column, migration or `custom_objects` change.
- **Changed: the Identity scope blueprint is described** (11 resources, 80 entries per host): org, user, membership, role,
  API key, invitation, credential, auth token, session, SSO identity and login-failure counter. Each sentence says what
  the code does at this commit and, where it differs, which path it holds for (an actor's write, the invite flow, a host
  that authenticates keys from the table); a field whose behaviour differs by host is described neutrally. The API key's
  `scopes` are described as recorded at mint, with the key's authority at use given by its effective role, and
  `last_used_at` as written only by the system-only `mark_used`. A vault field names the planes `Samen.Api.PiiResolution`
  resolves only on a resource where it is prepared. The invitation gains the synonym `invite`. `catalog_meaning.baseline`
  ceilings drop 499 to 419 (demo), 768 to 688 (driftwood) and 604 to 524 (pawchart). A demo test
  (`Demo.IdentityCatalogBehaviourTest`) runs the membership, key, invitation, slug and vault-plane sentences through the
  real actions, and `demo/test/ai_grounding_catalog_test.exs` pairs the rest with the suites that prove them. No column,
  migration or behaviour change.

### Added: generators emit described resources (ADR-043 §8a, A3)

- **Added: a generated app is correct by construction for the catalog-meaning verifier.** `vertical.ex`, `aggregate.ex`
  and the `gen.resource` scaffold describe the resource and every field they emit (name, segment, secret, label, status,
  the aggregate counters); a vault field's description describes the schema, never a value. `mix samen.gen.app` runs
  `mix samen.verify.catalog_meaning --init` right after the catalog dump, so the new app's `catalog_meaning.baseline`
  holds only the debt inherited from mounted scopes, and refuses (raises) if an entry of the app's own tables appears.
  The generated `ci.sh` runs the verifier as step 1c, after the `schema.dict.json` drift check.
- **Changed (breaking for scripts): `mix samen.gen.resource` requires `--description "…"`.** It is the resource's catalog
  description; one that would fail the verifier (fewer than 3 words, over 300 characters, TODO/TBD/FIXME, `vt_`, a
  restatement of the name, or a non-printable character / invalid UTF-8) is refused at generation time, naming the rule,
  using the verifier's own rule function (`Samen.CatalogMeaning.description_problems/2`). The generator takes no other
  field specs, so it never invents meaning for a field it cannot describe. Template syntax such as `<%= table %>` is NOT
  refused: `Samen.Gen.App.render/2` substitutes in one pass, so a value is never expanded again and the text is emitted
  as written. A description longer than 4096 codepoints is emitted whole. A description starting with `-` is passed as
  `--description="-…"`.
- **Changed: generated descriptions say only what the code enforces.** A vault field is described as read in clear on the
  owning organization's tenant plane and masked or omitted on other planes unless a reveal grant covers it (what
  `Samen.Api.PiiResolution` does; it was "masked on every read"); the same correction is made to the shared CRM Person,
  demo's Contact and the three regenerated `schema.dict.json`. `status` is "one of active, paused or archived; defaults
  to active"; aggregate and segment text names the `Samen.Aggregate` read path as where suppression happens and claims
  nothing about what fills the summary table.
- **Upgrade, for apps generated earlier:** (1) add to `ci.sh`, after the `schema.dict.json` drift check,
  `echo "--- step 1c: mix samen.verify.catalog_meaning"` and `mix samen.verify.catalog_meaning`; (2) run
  `mix samen.verify.catalog_meaning --init` once and commit `catalog_meaning.baseline`; (3) describe your own resources
  and fields (`description:` on each attribute, `resource do description … end`, `pii_attribute … description:`), then
  `mix samen.verify.catalog_meaning --shrink` and commit; `mix samen.catalog.dump --output schema.dict.json` as well.
  Scripts calling `mix samen.gen.resource` add `--description`. `--init` writes undescribed entries only: if the old app
  already has a quality violation (a too-short description, a `vt_`, a restated name), `--init` still writes the file
  but exits 1 with the violation; fix that text first (a quality violation is never baselinable) and re-run it.
  An app generated with `--no-compile` has no baseline (see `docs/guides/generators.md`), so its `ci.sh` runs strict until
  you run `--init`.

### Added: the catalog-meaning verifier (ADR-043 §8a, A2)

- **Added: `mix samen.verify.catalog_meaning`** (`Samen.CatalogMeaning`) fails a catalogued table or field with no description,
  a low-quality one (trimmed, at least 3 words, at most 300 characters, no TODO/TBD/FIXME or `vt_`, not a restatement of the
  name), bad synonyms (length, duplicates, another field's name or label, and across tables another table's label, name or
  synonym) or bad units. It fails closed on zero resources or an unreadable one, and needs no database. `demo`, `driftwood`
  and `pawchart` run it as `ci.sh` step 1c.
- **Added: `<app>/catalog_meaning.baseline`**, the exact, shrink-only list of today's undescribed tables and fields
  (demo 499, driftwood 768, pawchart 604 entries). `--init` writes it once, `--shrink` removes what has since been described,
  nothing adds to it, and a quality violation is never baselinable. The end state keeps the file at `# ceiling: 0` (a host never
  deletes it; an app with no file at all is verified strictly). `catalog_meaning_ratchet_test.exs` compares every host baseline
  with the merge base (a file missing there is tolerated only while the merge base predates the verifier, so a deleted and
  re-initialised baseline fails), refuses a baseline under an app outside its host list, and pins the exact `ci.sh` line
  `mix samen.verify.catalog_meaning` in each host.
- **Changed: `--init` and `--shrink` refuse `--domain`**: a partial discovery would write or shrink the other domains' entries away.
- **Noted: 21 of demo's 499 baseline entries are `ash_paper_trail` Version tables** (`cbl_block_versions`, `cpg_page_versions`,
  `cpt_post_versions`), generated resources an author cannot describe; they wait for framework default descriptions
  (driftwood and pawchart have none).
- **Fixed: the restatement rule no longer lets a possessive through.** "The name's name" on `name` passed because `'s` split
  off a stray "s" that counted as a new word; single letters ("s", "e.g.") are never content words now.
- **Fixed: the cross-table synonym rule no longer refuses a synonym on a twin-mounted scope.** A table with the same label as
  the synonym's own table (the twin mount of Billing or Support) is the same concept, so its names and synonyms never
  collide; a table with a different label still does.
- **Changed: `mix samen.catalog.dump` and the verifier share one domain resolver** (`Samen.Catalog.Domains`).

### Fixed: hardening batch 3 (database TLS, API-key digest uniqueness, expired API keys)

- **Fixed: a generated `--deploy` app verifies the database server certificate (ARCH-12).** `config/runtime.exs` used
  `ssl: [verify: :verify_none]`; it now calls `Samen.Deploy.db_ssl_opts/2` (`verify_peer` against the OS CA store, hostname
  checked). `DATABASE_SSL_CACERTFILE=/path/ca.pem` verifies against a private CA instead; `DATABASE_SSL_VERIFY=none` is the
  loud opt-out (a warning on stderr at every boot); any other value, a URL `ssl=` other than `true`, or
  `sslmode=disable|allow|prefer` refuses to boot, naming the variable (never the URL). The single-node lease's
  `DATABASE_DIRECT_URL` connection inherits the same options, whatever its query string says.
- **Fixed: every API-key token digest is unique.** The lookup assumes one row per digest; a duplicate made it error (a
  503). New apps create the unique index in the first migration; the committed hosts got a `CONCURRENTLY` migration
  (`concurrent_unique_index/3`, which refuses existing duplicates without printing a digest). Sabotages 1145-1152.
- **Upgrade (apps generated before these changes):**
  1. *TLS.* Edit your own `config/runtime.exs`: replace `ssl: [verify: :verify_none]` with
     `ssl: Samen.Deploy.db_ssl_opts([{"DATABASE_URL", database_url}, {"DATABASE_DIRECT_URL", direct_url}])`, and move the
     line `direct_url = System.get_env("DATABASE_DIRECT_URL")` above the `config ... Repo` call. The app then verifies the
     certificate on its next boot: set `DATABASE_SSL_CACERTFILE` (a CA file in the image) for a private CA, or
     `DATABASE_SSL_VERIFY=none` to keep the old behaviour knowingly.
  2. *Unique digest.* Run `mix samen.gen.api_key_digest_unique`, then `mix ecto.migrate`. It writes one migration of literal
     SQL (`CREATE UNIQUE INDEX CONCURRENTLY` per `*_api_key` table found in your `:ash_domains`; `--key table:column`
     names one explicitly). If a table already holds a duplicate digest the migration raises, naming the table and column,
     and deletes nothing: steps of the migration that already ran stay in place (a multi-table run may have built the
     earlier tables' unique indexes), and running it again is safe. Resolve the duplicates, run it again. A re-run
     writes nothing once every table has its index. If you ran the task before this release and it stopped with "no API-key
     table found; pass --key table:column", run it again now: its discovery looked for the logical attribute name and so
     found nothing in a real app; it had refused and written nothing, so no data was touched.
  3. *Expired keys (from the previous change in this chain).* An existing `--api` app's own key auth plug
     (`lib/<app>_web/api/key_auth_plug.ex`) must filter expired keys, or an expired key keeps authenticating. Add
     this line after the `is_nil(revoked_at)` filter in `lookup_key/1`:
     `|> Ash.Query.filter(is_nil(expires_at) or expires_at > ^now)` (with `now = DateTime.utc_now()` bound above it).
  4. *Unique CSAT survey-token digest.* Run `mix samen.gen.csat_token_digest_unique`, then `mix ecto.migrate`. Same engine and
     behaviour as step 2, for every `*_csat_survey_token` table in your `:ash_domains` (`--key table:column` names one); it
     also drops the plain `<table>_digest_idx` the unique index makes redundant, and `down` puts it back. A table that
     already has the unique index (a freshly generated app) is skipped.
- **Fixed: every CSAT survey-token digest is unique.** `preview` reads the row by digest with `limit(1)` and `respond` consumes
  every row matching the digest, yet the index was plain: one row per digest rested on 32 random bytes. New apps create a
  unique index in the first migration; the committed hosts (demo `dsc`, driftwood `dcs`/`dco`, pawchart `psc`/`pqo`,
  samen_web `scw`/`wco`) got a `CONCURRENTLY` migration that replaces the plain index.
- **Fixed: `mix samen.gen.api_key_digest_unique` and `mix samen.gen.csat_token_digest_unique` find the tables in a real
  app.** Discovery matched the logical attribute name (`:token_digest`) against `_token_digest`, but only the stored
  column carries the table prefix (`aqt_token_digest`), so with no `--key` it found nothing in any real app and stopped
  with "no ... table found" (it wrote nothing). It now reads the stored column through `Samen.Catalog.fields/1`, and the
  hosts' tests assert discovery finds exactly the tables and columns the shipped migrations name. The CSAT task's
  "no :ecto_repos" error now names itself.

### Fixed: kernel phase D, honest reads (approvals, reveal, delivery lookups, verifier inputs, mailbox, replay)

- **Fixed: a failed approvals read no longer reads as "none", "not found" or "unwired".** `Approvals.existing_pending`
  answered `:none` (so `request/2` went on to write over an unreadable table); `fetch_approval` answered `:not_found`
  for any failure (`get/2`, `cancel/3`, `approve/3`, and the agent's expiry withdrawal all read an outage as "already
  gone"); a configured resource whose repo could not be resolved read as `:no_approvals_module`, which lets
  `Reveal.Grants.approve/2` fall back to its engine-less path. They are now `{:error, :unavailable}` /
  `{:error, :approvals_unavailable}`, reported; only a missing row (or an id that cannot name one) is `:not_found`. The
  agent's execution seam names an unreadable approval `:approval_unavailable`.
- **Fixed: `Reveal.Grants`** reports a parallel `pii_reveal` approval it could not open, a failed pending list, and a
  pending approval dropped from the queue because its request row is gone.
- **Fixed: a reveal request whose engine approval failed to open is recovered, not only reported (S6).** The request now
  persists its org (`rvq_org_id`, nullable; a non-UUID org is stored NULL and reported once as
  `reveal_request_org_uncastable`) and **records its own decision**: `rvq_status` is `approved` / `denied` / `cancelled`,
  written in the same transaction as the decision under a row lock on the request (`Grants.do_approve/4`,
  `Grants.deny/2`, the handler's `on_reject/2` and the new optional `Approvals.Handler.on_cancel/2`, which
  `Approvals.cancel/3` runs). `Grants.approve/2` / `deny/2` refuse a request that is no longer pending
  (`{:error, :not_pending}`): no second approval, no second grant. `pending_for_org_result/2` re-opens, idempotently,
  the missing approval of the org's recent requests that are still `pending` (14 days, at most 200, newest first;
  decided requests do not use the bound) before it lists. The re-open re-checks under the request's row lock that the
  request is still pending and has no approval in any state, so a request decided between the scan and the re-open is
  not revived; the recovered approval keeps the request's own `requested_at`. A failed re-open is reported AND the
  queue answers **`{:partial, rows, n}`** (`RevealApprovalsLive` says "n pending reveal request(s) could not be
  shown"; `pending_for_org/2` raises), and an orphan scan that cannot run makes the queue `{:error, :unavailable}`.
  Sabotages 1010-1013 and 1016-1026.
- **Upgrade (apps generated before this change): run `mix samen.gen.reveal_requests`, then `mix ecto.migrate`.** A
  generated app is a copy that depends on `samen_core` by path: the new `RevealRequest` schema selects `rvq_org_id`, so
  an app on the old table fails every reveal read and write with `undefined_column` until it has the column. The task
  writes two migrations of literal SQL for the app's approvals prefix (`--approvals-prefix`, default read from the
  configured approvals resource; `--no-approvals` for a host with no engine): `rvq_org_id` under `expand_setup/0`, then,
  outside the DDL transaction and in batches, the backfill of `rvq_org_id` (from the request's approval) and
  `rvq_status` (from approvals, grants and recorded denials; a request whose records disagree, or that has none, stays
  `pending` and is counted in the output) and the `(org, inserted_at, id)` index `CONCURRENTLY`. The committed `demo`,
  `driftwood`, `pawchart`, `samen_web` and test-repo migrations (`20261118100000`, `20261118100001`) are its output.
  `Migration.ExpandContract.chunked_backfill/4` gains a `:where` option (a literal predicate replacing the
  `column IS NULL` guard) so a backfill can skip rows it cannot answer for.
- **Changed: `QueryBudget.over_threshold?/2` raises on an unreadable ledger** instead of answering `false` ("under
  budget"). `record/1` and `check/2` keep their documented fail-open posture but report by name instead of inspecting
  the exception.
- **Fixed: a failed send lookup no longer files a bounce or complaint as "no matching receipt".**
  `MarketingReceiptLookup` and `Sequences.ReceiptLookup` answer `{:error, :unavailable}`; `Deliverability.handle_event/2`
  returns `{:error, :receipt_lookup_unavailable}`.
- **Fixed: `NoPlaintextPii.Context`** no longer drops a resource whose table cannot be determined from the sweep, nor
  turns a failed dependency lookup into "no OTel, nothing to assert"; an unreadable non-PII registry (no exemptions) is
  reported.
- **Fixed: mailbox sync no longer anchors a message to nothing for good when the CRM match read fails.** `Match` reads
  raise; `sync/2` aborts with `{:error, {:match_unavailable, :read_failed}}` and leaves the cursor, like an unavailable
  dedupe lookup. A cursor update that fails is reported.
- **Fixed: the replay resolver and sanitizer report** a failed record read, grant/vault prefetch, per-record resolve,
  shred attestation or unwalkable assign (values unchanged: nothing resolves, nothing is claimed shredded).
- **Fixed (test): `KitStatesTest` "host_nav_extra" flaked on another async test's log line.** `ExUnit.CaptureLog` sees
  the whole node; `Samen.WebTest.OwnLog` keeps only the calling process's lines.
- `kernel_swallow` ceilings: rescue 123 -> 91, error arms 19 -> 15. Sabotages 985-1001.

### Fixed: kernel phase C review (verifier evasion, billing ledger gaps, replay unavailable card)

- **Fixed: `agent_coverage` could miss an agent-loop re-entry through a decoy `@attr` value.** One rescue covered every
  value of `@k`, so `@k :lists` placed before `@k Samen.AI.Agent` made `source_reenters_loop?/1` read false. Each value is
  now decided on its own, without a rescue.
- **Fixed: `ai_prompt_masking` crashed on a `defmodule __MODULE__.X` in a tool's source file** (`Module.concat/1` raises
  `FunctionClauseError`, not the `ArgumentError` the narrowed rescue named). The parts are guarded instead.
- **Added: `mix samen.verify.movement_continuity` (`Samen.Billing.MovementContinuity`).** A skipped `mov` row used to
  leave only a failure report; the ledger now has a check: each subscription's rows must chain (`mrr_before_cents` equals
  the previous `mrr_after_cents`, the first starts from 0), the last `mrr_after_cents` must equal the live MRR, and a
  revenue-active subscription must have a row. Report only, ids and cents only, wired for the demo host.
- **Documented, measured: which failures roll the subscription write back.** `SubscriptionMovement` is best-effort only
  for failures that send no SQL (an unresolvable price resource, a classifier refusal, a validation error): the
  subscription write stands and no row is written. A failing SQL statement inside the write's transaction aborts it, so
  the subscription write is rolled back too (`demo/test/movement_continuity_test.exs`).
- **Fixed: `MovementBackfill.from_snapshot/1`** declares `{:error, :unavailable}` in its `@spec`, and one unreadable
  subscription no longer stops the whole run: it is skipped, counted in `failed` and reported; `{:error, :unavailable}`
  is only for a failed read of the snapshot itself.
- **Fixed: the replay player's `:unavailable` arm is now driven through the real load path** (test and sabotage).

### Fixed: an erasure that failed after the key shred is resumable (AI derived context is withdrawn on the retry)

- **Fixed: `Samen.Erasure.shred/2` could report completion while AI runs citing the subject were never withdrawn.** The
  irreversible `Kms.shred/1` runs before the seal transaction, and the pseudonym `subject_ref` the fold-ledger and
  fold-source arms need dies with the key. A failure of any step 2-5 after the shred rolled the transaction back; the
  retry saw `:shredded`, recorded both arms as `:no_pseudonym` and never stamped the fold index. The ref is now committed
  as a `"pending"` marker (in `era_erasure_report`, no schema change) before the shred and deleted by the completing
  transaction; the retry resumes from it and its report equals an uninterrupted run's. A shredded key with no marker and
  no earlier completed report now fails loudly (`{:error, {:shred_reference_lost, report}}` + an `operator_action_required`
  report; `acknowledge_lost_reference: true` is the operator override). `Erasure.pending/1` lists unfinished erasures.
  ADR-048 §7.3 addendum 2026-11-15; `samen_core/test/erasure_resumable_test.exs`.

### Security: vault tokens are bound to the record that holds them (High)

- **Fixed: a tenant could read another subject's PII, across orgs, by planting its vault token.** Tokens are stored
  "token-only downstream" by design, so anyone with read access to a replica, the CDC mirror, a backup, version or audit
  rows could learn one; `VaultField.cast_input/2` accepted any `"vt_"` string as an already-vaulted token, so it could be
  written into a vaulted field through a form, a CSV cell, an automation literal or an inbound mail body, and
  `PiiResolution` revealed it. A plaintext that merely started with `vt_` was also stored unencrypted. Now a raw string is
  always plaintext and is encrypted; only an internal `%Masked{}` means "already vaulted".
- **`Samen.Vault.Change` binds every changed `%Masked{}`** to the record's subject (its primary key), vault and field in one
  query (`Vault.check_bindings/3`); a mismatch is a changeset error naming the field and reason, never the token, and is
  reported (`:vault_token_unbound`). An untouched round-trip of the record's own value costs no query. A create without an
  explicit primary key cannot carry a `%Masked{}`. An upsert-create on a PII resource is refused twice: at build time when
  the action or `for_create(..., upsert?: true)` says so, and AFTER the write for a call-site `Ash.create(cs, upsert?: true)`
  (inside the action every create looks like an upsert): an `after_action` compares the written row's primary key with the
  vault subject and errors on a mismatch, which rolls back the vault rows with the domain write. The same `after_action`
  refuses a later hook that swapped a vault attribute after `Vault.Change` approved it. Atomic writes of a vault field never
  reach the data layer (Ash refuses them; `Vault.Change` has no `atomic/3`).
- **The write guard no longer depends on the caller's transaction options.** It rolls back itself (`repo.rollback/1`), so
  `rollback_on_error?: false` cannot leave a refused write durable; a create/update on a PII resource with NO open
  transaction (an action declared `transaction? false`, a bulk `transaction: false`) is refused before any vault insert or
  row write. The read-side unbound report is capped per reason (20), and what the cap cuts is reported as
  `vault_token_unbound_truncated` with the suppressed count.
- **Removed: `Samen.Vault.materialize/2`** (public, no callers in the tree). Resolve through `Samen.Api.PiiResolution`.
- **Reads reveal bound-only.** `Vault.reveal/3` gains `field:`, checked with `subject_id:` before any key is unwrapped;
  `PiiResolution` asserts the holder's primary key and field for every value, never unwraps a foreign subject's DEK, and
  renders a mismatch masked/absent on every plane. The webhook signing-secret reveal asserts the endpoint's id and field, and
  a mismatch is discarded and reported once (permanent, not retried 20 times). The read-side `:vault_token_unbound` log
  line now names resource, field and record id (never a token or value). `Samen.Reveal.reveal/5` forwards `:field` and
  REQUIRES `:subject_id` (`{:error, :subject_required}`). A legacy `vt_`-prefixed plaintext cell blocks updates of a
  versioned record with an explicit error pointing at the verifier (remediation in docs/guides/gate-failures.md).
- **Behaviour change:** a `"vt_…"` string written to a vault field (including by an operator, formerly a no-op) is now
  plaintext; an operator typing one is refused like any plaintext write. `Vault.token?/1` is the token grammar.
- **New verifier** `mix samen.verify.vault_token_binding` (`Samen.Vault.BindingScan`, ci steps for samen_core, demo,
  driftwood, pawchart, samen_web): finds existing cells that do not belong to their record (`foreign_subject`,
  `field_mismatch`, `dangling_token`, `non_token_value`, `shared_token`). Report only; no token or value in its output.
- Proof: `vault_token_input_test.exs`, `vault_change_integration_test.exs`, `pii_resolution_token_binding_test.exs`,
  `vault_dek_reuse_test.exs`, `verify_vault_token_binding_test.exs`, `csv_masking_test.exs`; sabotages 905-921 and 927-934. ADR-001
  section 6.2, ADR-036 section 12, ADR-041 section 13a.

### Vault: one KMS unwrap per subject per resolve call (ARCH-2)

- **`Samen.Api.PiiResolution` unwraps each subject's DEK once per call, not once per vaulted value.** A page of N rows x M
  vaulted fields over S subjects costs S `Samen.Kms.unwrap/1` calls instead of N x M. `Samen.Vault.unwrap_subjects/1`
  builds a `Samen.Vault.DekMemo` (redacting `Inspect`) from only the rows the plane will decrypt; it lives in the call's
  `opts` and nowhere else, so there is no cross-call reuse and a subject shredded between calls is masked on the next. The
  shred check is the unwrap, so within one call it runs once per subject: a subject shredded mid-call can still be
  served for the rest of that call. `Vault.reveal/3` has no audit or breadth ledger (the audited `Reveal`/`BreakGlass`
  paths never take a memo). A failed unwrap denies only that subject. The memo and `prefetch/4` opts are single-use
  (never stored; a memo from another process is ignored; call sites pinned by `vault_dek_call_site_scan_test.exs`)
  and the new `deks:` option is documented on `reveal/3`. The KMS behaviour is unchanged. A cross-request cache stays out of scope (ADR-001 section 6.1). Proof: `vault_dek_reuse_test.exs`,
  sabotages 887-890.

### Mutation gate: the security core (ARCH-26)

- **The tier-1 watch-list now covers the rest of the security core: 12 -> 23 modules, 166 -> 401 mutants.** Added, by
  guarantee: vault (`Samen.Vault` key-absence scanners, `Samen.Kms.Crypto`), plane-aware masking
  (`Samen.Api.PiiResolution`), org scoping (`Samen.Policy.OrgScope`), operator grants (`Samen.Reveal.Grants`,
  `Samen.Reveal`, `Samen.BreakGlass`), erasure (`Samen.Erasure`) and the audit hash chain (`Samen.AuditChain`,
  `.Writer`, `.Canonical`). Every survivor is closed by a test (new files `vault_key_column_scan_test`,
  `pii_resolution_planes_test`, `pii_resolution_bag_planes_test`, `policy/org_scope_test`, `reveal_grants_windows_test`,
  `erasure_branches_test`, `audit_chain_{canonical,writer,branches}_test`, plus additions to `break_glass_test` and
  `observability/reveal_span_test`) or by a proven-equivalent ledger row (6; `Grants.write_audit/3` now takes atom keys only and raises on any other, so its string-key row is gone, and `verify_anchor` reads head and sealed-seq hash in one statement). Sabotages 870-876 promote the most
  important sole-killer mutants. `Samen.AI.MaskedPayloadScan` moves into test support so `ai/verbs_test.exs` no longer
  needs another test module loaded first, and the `Widget` fixture declares a reveal action so the operator-with-grant
  custom-bag posture is provable.

### Kernel honest reads (samen_core)

- **Swallow ratchet over `samen_core/lib`.** The pure scanner moves to `Samen.Lint.Swallow` (samen_core); `Samen.Web.Reads.SwallowLint`
  is now the web-layer configuration over it and `Samen.Lint.KernelSwallow` the kernel's, each with its own shrink-only baselines.
  `@reviewed` entries are pinned to a clause count (a clause added to a reviewed function fails), and a second class detects the
  non-rescue swallow (`{:error, _} -> []/nil/0/false/:ok` in a function that calls an Ash/Ecto/Repo read or write). New CI step
  `kernel_swallow_lint`; sabotages 666 and 682 re-anchored onto the shared scanner, 693-695 added.
- **`Samen.Observability.Failure`**: the kernel's value-free failure report (name, org, exception module names); `Guard.report/3` delegates to it.
- **Fail-open sites fixed** (each has a red test, a positive control and a sabotage, 696-706): a failed `aud_chain` existence probe no longer
  skips the chain entry and reports success (`AuditChain.Writer.write/2` now returns `{:error, :audit_chain_unavailable}`); operator
  `suspend/1` and `clear/2` are atomic with their audit entry and a failed lookup is `{:error, :unavailable}`, not "nothing to clear"
  (this also fixes a non-UUID operator id making the audit write raise silently); `Vault.scan_pitr_key_absent/2` fails closed when its
  column probe fails; the `oban_jobs` and `log_telemetry` oracle tiers report a violation, not a clean scan, when their probe fails;
  `SearchIndexGuard`, `PiiReads.Registry` and `Erasure.Completeness` raise on a module whose PII declarations cannot be introspected instead
  of treating it as "declares no PII"; agent proposal expiry withdraws the approval even when the sealed transcript is unreadable (and
  fails the expiry when it cannot); `Samen.Marketing.Consent.state_result/3` tells an unreadable ledger from "no consent on file" and the
  campaign send gate refuses on it.
- Closed-but-silent security sites (AI egress chokepoint, agent approver/breaker/hooks, fleet resolution/authz, identity, operator plane,
  break-glass anchoring) keep their closed answers and now report by name.
- **AI / agent and automation areas** (`samen/ai/**`, `samen/automation/**`; kernel ceilings rescue 227 -> 176, error-arm 26 -> 20). Fail-open
  sites fixed, each with a red test, a positive control and a sabotage (855-869): a failed `FoldSource` existence probe raises instead of
  reading as an absent index (the erasure withdrawal walk and the per-turn withdrawal check answered "nothing to withdraw");
  `Embeddings` reads an introspection failure as vault-routed (fail closed), its nearest-neighbour and stale reads are
  `{:error, :unavailable}` and `reembed_stale/1` no longer claims `{:ok, 0 re-embedded}` (`stale_rows/3` raises, `stale_rows_result/3` is the
  tagged form); `Agent.reject_proposal/3` rolls back when the turn or run cannot be READ; the agent Health `summary/runs/turns`, the automation
  Health `summary/runs` and `Breaker.kills/1` answer an outage, not an empty fleet or "no kills"; `RunWorker` skips a run (`internal_error`)
  whose subject cannot be READ, because an empty subject passes every `neq` / `not_in` / `is_nil` gate; `DispatchWorker` no longer reads an
  unknown event as `:created`; `ReminderFire` and `EscalationAdvance` fail the change when their reload fails; `MutateRecord.undo/3` reports a
  compensation that did not happen. The fail-closed tool, capability, catalogue and surface probes stay non-fatal and now report by name; the
  four `String.to_existing_atom` rescues collapse into one reviewed `Support.safe_atom/1`. Web LiveViews that map `{:error, _}` to `[]`
  (operator agent / automation health) are the web phase's.
  Review follow-ups (sabotages 877+): `RunWorker.reread_subject/2` skips (`internal_error`) on a resource it cannot resolve or classify instead of
  firing against an empty subject; `ReembedWorker` returns `{:error, :unavailable}` (Oban retries) instead of a `CaseClauseError`;
  `ActionStep.undo/4` returns a failed compensation to Reactor (which stacks an `UndoStepError`, still undoes the remaining steps and fails the
  run) and `RunWorker` stamps it on the Run outcome as status `compensation_failed`; a malformed turn id in `reject_proposal/3` is `:turn_not_found`
  (a garbled approval can still be rejected), only a failed read of a well-formed id is `:unavailable`; the operator agent and automation health
  pages render the kit error state with a retry when a read failed (no longer "No runs recorded."); `Embeddings.embedder_simulated?/1` answers
  `true` (not verified real) when a provider's `simulated?/0` raises; `ScheduleAdvance` enqueues no dispatch when the org cannot be resolved;
  `Failure.report_write/3` reports failed writes as `write` (the lint scanner counts it as a report) and the write sites use it.
  Second review (sabotages 893+): the `enqueue_reminder` and `escalate` compensations no longer answer `:ok` when the undo failed - a row that is gone
  (or an escalation already past its transitions) is `:ok`, any other failed read or write is reported (`reminder_undo` / `escalation_undo`) and
  returns `{:error, :undo_failed}`, so it is on the Run as `compensation_failed`; `Remind.cancel/3` and `Escalate.resolve/3` tell a failed read from
  a missing row; an `UndoStepError` that is not the bounded compensation map no longer overrides the run's `error_kind`; a non-UUID `select_run` on the
  operator agent health page is "no such run", not an outage; the `embedder_simulated?` comments state how they differ from the Chokepoint's.

### Kernel review fixes (samen_core, samen_web, demo, driftwood, pawchart)

- **Auto-suspend no longer depends on the audit.** `Suspension.suspend/1` commits the suspension first; a failed audit write is
  reported and parked on the break-glass local chain for `Reconciliation` (which now anchors `operator_suspended` entries as
  `operator_suspension` events). `{:ok, row}` carries `row.audit` (`:written | :pending | :lost`; a virtual field, no migration).
  `Budget.record_and_check/1` matches the result explicitly and `BreakGlass.reveal/1` refuses with `{:error, :suspension_failed}` when the
  suspension cannot be written (it used to raise `MatchError` after the ledger row committed). `clear/2` stays atomic. Sabotages 707-709.
- **`AuditChain.Writer.write/2` is atomic** (probe first, insert + chain append in one transaction outside a caller's transaction) and
  the callers that grant or open something propagate its error: impersonation `open/1`, reveal request and grant, approval
  request/decide/cancel; revoke, expiry and archival report instead of dropping it. `FaultRepo` runs `Ecto.Multi`. Sabotages 710-714.
- `Vault.scan_pitr_key_absent/2` and `scan_no_plaintext/2` no longer read a KMS outage as proof of erasure (715). Agent proposals past
  their `deadline_at` cannot be approved into execution whether or not the expiry job ran, `expire_parked/1` returns
  `{:error, :expiry_incomplete}` instead of raising (716-717). `tool_actor_identity` names a tool whose schema cannot be read (718).
  Erasure completeness: one RED test per un-rescued introspection function, sabotage 704 split into 704/719/720. The send gate's unreadable-ledger arm is
  tested (721). A pid on another node is unknown agent provenance and counts as at the depth ceiling (722). The telemetry handler
  lister override exists only in a test build. A failed `:withdrawn` consent row aborts the unsubscribe (723). `reveal_events_for_org/2`,
  `pending_for_org/2` and `Replay.Player.list/2` raise on a failed read; the driftwood and pawchart analytics `register_all/1` return the
  registration error (724-725). `Consent.state/3` is `@deprecated` (use `state_result/3`).
- **Swallow lint widened** (see cookbook Recipe 11): typed literal-returning rescues, "mentioned" rescue variables, `{:ok, lit}` / bare-atom /
  `MapSet.new()` / `_ ->` error arms, transitive I/O, `defmacro` and module-body nodes; reviewed entries pinned by `{count, hash}`; a hard
  per-root ceiling on every baseline. Both baselines were regenerated from the tree. Sabotages 726-731.

### Tenant indexes (ARCH-4)

- **Every org-scoped keyset page is now an index scan.** The tenant tables had no index led by `org_id` (27 of 99
  `org_id` tables in driftwood, 17 of 82 in pawchart, 14 of 74 in demo), so `WHERE org_id = $1 ORDER BY <sort>, id LIMIT n`
  was a sequential scan. `Samen.Indexing` defines the contract, `(org_id, <keyset_sort>, id)`; a resource declares the sort
  with `use Samen.Resource, keyset_sort: :name` (the scope blueprints do it for the resources that have a list view).
- **The index name carries the sort column** — `<table>_org_<sort>_id_idx` (`<table>_org_id_idx` with no `keyset_sort`) — so a
  changed `keyset_sort` is a different index, not a silently skipped `IF NOT EXISTS`. `mix samen.gen.indexes` and the committed
  retrofit migrations spell table, columns and name as LITERAL `{table, columns, name}` tuples, never resource modules: an
  applied migration cannot change meaning when code later does. Every generator run writes a new file whose module name
  carries its timestamp (a re-run no longer collides). After a shape change `mix samen.verify.indexes` names the old index,
  says to re-run the generator for a migration that builds the new one, and to drop the old one in a follow-up.
- **`mix samen.verify.indexes`** (new; reads the live catalog, fails on anything it cannot inspect, no exemptions) runs as a
  step per app in `ci/steps.conf` (each on a database rebuilt from scratch) and as step 13b of a generated app's `ci.sh`. It also
  rejects an index whose NULLS ordering, collation or operator class is not what the page's ORDER BY needs. A host that mounts a
  domain but not all its tables lists the others in `config :<app>, :index_unmounted` — printed as NOT inspected on every run,
  and a stale entry fails. **`mix samen.gen.indexes`** writes the retrofit migration. `Samen.Migration` gains
  `create_org_keyset_indexes/2` and `create_jsonb_path_index/4` (plus their `drop_` pairs).
- A `CREATE INDEX CONCURRENTLY` that failed leaves an INVALID index that `IF NOT EXISTS` skipped forever; `concurrent_index/3`
  and the concurrent jsonb-path index now drop a same-named invalid index first (a valid one is never touched). Run
  `mix samen.verify.indexes` against production after the migration: it counts only a valid, ready index.
- `Samen.Web.Reads` ANDs a redundant bound onto the keyset cursor (`f <= v` for DESC; `f >= v` for ASC only on a column that
  cannot be NULL) so a deep page seeks in the index instead of filtering from the start of the org's range; the result set is unchanged.
- The ASC cursor bound is decided from the DATABASE column (`pg_attribute.attnotnull`, resolved once per resource and cached in
  `:persistent_term`; unknown means no bound), not from the Ash attribute's `allow_nil?` — the two can disagree after a hand or pending
  migration, and the bound drops the NULL tail. `mix samen.verify.indexes` also reports a sort attribute that says non-nil over a
  nullable column. `drop_invalid_index` takes the table's `SHARE UPDATE EXCLUSIVE` lock before looking, so it waits for another
  session's in-flight concurrent build (also `indisvalid = false`) instead of dropping it; only an abandoned invalid index goes. Sabotages 819-823.
- The retrofit migration builds the replay tables' indexes if missing but its `down` never drops them (`Samen.Replay.Migration` owns them for a fresh database).
- `activities_for_person` / `activities_for_company` filter `get_path(custom, ["crm_refs", …])`; two partial expression
  indexes on the exact expression Ash emits now let Postgres `BitmapOr` it with the `(subject_key, subject_id)` index.
- Fixed on the way: `Samen.AI.Agent.FoldSource` had a table in driftwood but no repo wiring (it defaulted to `SamenCore.TestRepo`);
  `config :samen_core, :samen_ai_agent_fold_source_repo, Driftwood.Repo` added. A host that runs the agent loop needs the same line.
- Tests: `Samen.IndexingTest`, `Samen.Web.TenantIndexPlanTest` (EXPLAIN of the real page query, with a drop-the-index control),
  `Samen.Web.CrmRefsIndexPlanTest`, `Samen.Web.KeysetSortParityTest`, `Samen.Web.ReadsCursorBoundTest`. Recorded in ADR-016 §9. Sabotages 745-762 (745-750 the original six, re-anchored; 751-762 the review fixes).

### Audit partition hardening (ARCH-9)

- **`aud_event_default`**: a DEFAULT partition, so a row outside every month lands there instead of failing the (audit-or-refuse) write.
  The roll-forward moves DEFAULT rows into a month it creates (Postgres refuses otherwise), transactionally, losing none. A landing is
  reported (`Failure` + `[:samen,:audit,:partition,:default_landing]`).
- **Runway**: `PartitionManager.runway/2` per partitioned table; gauges `samen.audit.partition.runway_days` / `.default_rows`; `/readyz`
  gains a non-gating `partitions:` advisory (WARN < 31 days or rows in DEFAULT, CRITICAL <= 0, UNKNOWN when unreadable); `Readiness.report/1`
  replaces the controllers' hand-rolled body; alerts.md §7. The roll-forward job now fails when a month cannot be created.
- **`occurred_at`**: a time more than 300 s ahead is clamped to the write time (claim kept in `detail`); past times are kept. Recorded in ADR-002 §7. Sabotages 763-770.
- Existing tests changed: the T128 baseline in `aud_event_test.exs` now drops the DEFAULT partition first (it proves the mechanism, which the
  default now hides).
- **Review fixes (ARCH-9 round 2).** The DEFAULT-row move no longer holds an exclusive lock across a copy of everything: it stages the month's
  rows and a replacement DEFAULT in standalone tables with no lock, then takes `ACCESS EXCLUSIVE` under `lock_timeout`
  (`:partition_move_lock_timeout_ms`, 5 s) for a top-up, a count taken under the lock, and the detach/ATTACH swap; a lock it cannot get fails the
  move (Oban retries). `/readyz`'s partition advisory is cached 60 s per node, bounded by a 500 ms deadline and a 300 ms `lock_timeout`, and is
  UNKNOWN (never a stale `:ok`) when a refresh fails; no partitioned table is UNKNOWN, an unreadable table is named, and only time-partitioned
  tables are read. The default-landing test compares `occurred_at` with in-memory partition bounds (no query per write; the re-read is a
  SAVEPOINT, so it cannot abort the caller's transaction). `AuditEvent.insert/2` clamps a future `occurred_at` too. The host migration `down`
  raises while the DEFAULT partition holds rows. Existing tests changed: rows meant to land in DEFAULT use past dates (1995-1999) because
  `insert/2` now clamps future ones; the fake repos in `readiness_test.exs` gained `transaction/2`. Sabotages 764, 768, 769 re-built for the
  moved clamp and landing test, 771-788 added.
- **Review fixes (ARCH-9 round 3).** The DEFAULT-row move keeps the month's CHECK through the ATTACH (it used to drop it first, so Postgres scanned the
  whole month under `ACCESS EXCLUSIVE`) and gives the replacement DEFAULT its own CHECK so that re-ATTACH is scan-free too; the two `count(*)`
  statements under the lock are gone; the window has a TOTAL budget (`:partition_move_window_budget_ms`, replaces the per-statement
  `:partition_move_statement_timeout_ms`) and an automated move refuses a DEFAULT over `:partition_move_max_default_rows` (500 000). The daily
  `CREATE … PARTITION OF` runs under `lock_timeout` + the budget. The bounds read uses a savepoint only inside a transaction (outside one a
  DEFAULT landing was never classified). `/readyz` emits `runway_unknown` when its refresh misses its deadline. The migration `up` has a
  `lock_timeout`; its `down` guard locks the PARENT `aud_event` (a writer's lock order; locking the partition first deadlocked with a write and aborted the writer) under a `lock_timeout` in every host's `down`. Existing tests changed: the `:force` detach test is back on
  2099 with a without-force refusal as its control; `FaultRepo`/`CountingRepo`/`ToggleRepo` delegate `in_transaction?/0`; the February-bounds test
  asserts the row's partition. A creator that loses the race for a month (`duplicate_table`) is a success once the existing relation is verified to be that month's partition with those bounds; an unreadable (MINVALUE/MAXVALUE) sibling bound falls back to the scanning ATTACH instead of failing the move; a zero or non-integer `:partition_move_lock_timeout_ms` / a zero budget on a plain create is refused (never Postgres's "no limit"); `:partition_move_clock` (a 0-arity ms function) lets a test consume part of the window budget without sleeping. The runbook's "DEFAULT too large to move" remedy raises both knobs. Existing tests changed: the total-budget test now consumes a known part of the budget after the DETACH and asserts every later statement's timeout is at most what is left; the budget-0 test restores its config on failure. Sabotages 824-838, 847-854.

### One instance per database (ARCH-3, ADR-054)

- **ADR-054** declares and inventories it: 14 node-local mechanisms (replay-nonce cache, AI kill switch, rate limiter, flag cache, FileBacked
  KMS, local audit/anchor/files, PubSub/Presence, ...) with what two instances do to each, what IS safe to scale (Postgres, Oban), the revisit
  triggers and a path to cluster safety per mechanism. The generated `fly.toml` pins one machine and says why; the deploy runbook, launch
  checklist and getting-started say it; the "multi-node" compliance row is qualified to the job substrate.
- **`Samen.SingleNode`** (wired through `Samen.Observability.child_specs/2`, so no host code): armed only for a SERVING instance (the
  endpoint binds a listener). `Peers` refuses to boot with `libcluster`/`dns_cluster` configured or a visible node connected, and disconnects
  a visible peer at runtime, loudly; hidden nodes (`bin/app remote`, `rpc`, `iex --hidden --remsh`) are allowed. `Lease` holds a shared
  session advisory lock on a dedicated connection and counts the other holders: a second instance on the same database is reported in
  `/readyz` as `single_node: CRITICAL` after a 5-minute grace period (a rolling deploy overlaps on purpose), `strict: true` makes the late
  instance answer 503, an unreadable state is `UNKNOWN` (never single; PgBouncer transaction mode is latched as `connection_pooler` once a statement lands elsewhere, fix
  with `lease_url`). Metrics `samen.single_node.*`; alerts.md §8. Sabotages 789-818 and 839-846.
- Existing tests changed: none (the `single_node:` advisory line exists only where a lease runs).

### Host action required (existing hosts and generated apps)

0. **Run the migration `20261114120000_aud_event_default_partition`** (ARCH-9; copy the reference in `driftwood/priv/repo/migrations/`; a
   generated app made after this change has it in its `aud_event` migration). Replace a hand-written `readyz` with
   `Samen.Web.Readiness.report(repo: MyApp.Repo)`.

A generated app is a copy, so these do **not** reach an app generated before the change. Re-generate into a scratch
directory and diff, or apply by hand:

1. **Copy new migrations** (fixed timestamps; each file is the reference in `driftwood/priv/repo/migrations/` or the
   `samen_core/priv/templates/m_*.eex` template), then re-dump `schema.dict.json` with `mix samen.catalog.dump`:
   `20260925100000` rollup `subject_id` becomes text (host-named, e.g. driftwood's `…_driver_load_rollup_subject_id_text.exs`) ·
   `20260925110000` usage-event ledger · `20260926100000` usage tally `reported_quantity` ·
   `20261005100000` entitlement usage limit · `20261006100000` agent cached-input bucket (hosts running the agent loop) ·
   `20261009100000` `samen_replay` (also register `Samen.Replay.Domain` in the host's domain registry: `config :samen_core, :host_domains` and the host app's own `config :my_app, ash_domains`) ·
   `20261114100000` the tenant keyset indexes (**ARCH-4** — run `mix samen.gen.indexes` in the host; it writes a
   `CREATE INDEX CONCURRENTLY` migration of literal `{table, columns, name}` tuples over every org-scoped resource, safe on populated tables, no write lock; copy the
   `driftwood/priv/repo/migrations/` file as the reference) · `20261114110000` the Work `Task` `crm_refs` expression indexes
   (hosts that mount the Work scope: copy the reference migration, same `CONCURRENTLY` form). Then add
   `mix samen.verify.indexes` to the host gate; a host with large tables should run the two migrations in a quiet
   window or by hand (`mix ecto.migrate --to 20261114100000`) — each index builds without blocking writes but reads the whole table once.
2. **Mount `plug Samen.Web.SecureHeaders`** in the browser pipeline (security headers + a conservative CSP,
   `frame-ancestors 'self'`), and make the session cookie `Secure` in prod: `secure: Application.compile_env(:app,
   :secure_session_cookie, false)` in the endpoint's `@session_options` plus `config :app, secure_session_cookie: true`
   in `config/prod.exs` (see `samen_core/priv/templates/{endpoint_ex,config_prod_exs_web,router_ex}.eex`).
3. **`layout: {Samen.Web.Layouts, :app}` on host-authored `live_session`s.** The framework's route macros now pass it so the
   flash group and connection banner render once from the layout; a host `live_session` without it loses them.
4. **`Samen.Automation.Health.kill` and `rearm` take an `org_id` as their second argument** (`kill(operator, org_id, workflow_id, opts)`): the
   old arity could act on another tenant's workflow. Update direct callers.
5. **AI provider contract (additive).** `%MaskedPayload{}` gains `:system` and `:turns`, `Provider` gains the optional
   `native_tools?/0`, and `Samen.AI.complete/4` accepts `:model`. An adapter that ignores roles behaves as before; one that
   wants native tool use must map `:system`/`:turns` (see `samen_anthropic`). The Anthropic adapter's default model is now
   `claude-opus-5-5` and `max_tokens` 16 000.
6. **Dependency floors.** Ash 3.37.2, AshPostgres 2.15.2, AshOban 0.10.2 (exact pins, moved together with all lock files),
   Bandit `~> 1.14`, and Elixir `>= 1.20.4` / OTP 29.1.1 (every `mix.exs` now says so).
7. **Oban hosts that do not call `Samen.Jobs.install_defaults/1`** must add `{Samen.Jobs.BootRun, workers:
   Samen.Jobs.default_boot_workers()}` so the `aud_event` partition rolls forward at boot (a fresh deploy could not
   write audit events from its first request otherwise). Hosts using `install_defaults/1` get it automatically.
8. **One instance per database (ADR-054).** Hosts that call `Samen.Observability.child_specs/2` get the guard for free. Generated apps
   made before this change: run ONE machine (`fly deploy --ha=false`, `fly scale count 1`; copy the comment and `strategy = "rolling"` from
   `samen_core/priv/templates/fly_toml.eex`), remove `dns_cluster`/`libcluster` if present (the app now refuses to boot with them), and
   use `Samen.Web.Readiness.report/1` for `/readyz` so the `single_node:` line appears. Behind PgBouncer in transaction mode set
   `config :samen_core, Samen.SingleNode, lease_url: <direct URL>`.
9. **Seed tasks** should boot through `Samen.SeedBoot.start!/2` instead of `@requirements ["app.start"]`, or
   `mix <app>.seed` dies with `:eaddrinuse` while the dev server runs.

### Reads that lie (WP6 phase 1)

- **A failed read no longer renders as an empty one.** `Samen.Web.Reads.Guard` is the single convention: a read returns
  `{:ok, v} | {:error, :unavailable | :forbidden}`; a failure is logged once with the read name and org id (never row
  data, PII or the exception message) and emits `[:samen, :web, :read, :error]`. `%Samen.Web.Page{}` gains `error`;
  `ListLive` keeps the previous page, filter text and selection on a failed re-read and exposes `@list_error` plus a
  `"list_retry"` event (audit F07). CRM (contacts, contact/company detail, companies, gallery, pipeline, calendar,
  dashboard incl. the un-rescued `safe_dashboard` crash F05, sequences, mailbox), Search (F22) and Support (tickets,
  ticket detail F08) show the kit `error_state` with a retry instead of "No contacts yet", "Contact not found",
  "No pipeline stages yet", "No matches" or "No conversation thread yet" + Start conversation; a genuinely missing
  record keeps its 404. Legacy read names keep their return shapes. `command_palette` gains `error`/`retry_event`.
  A swallow ratchet (`Samen.Web.Reads.SwallowLint`) fails CI on any new catch-all `rescue _ -> []`.
  **Host action:** none required. A host view that `use`s `Samen.Web.ListLive` should pass
  `error={@list_error} retry_event="list_retry"` to its `list_view` (without it a failed re-read keeps the old page
  silently; the first read shows the empty state as before). Recipe: `docs/guides/cookbook.md` Recipe 11.

### Reads that lie, phase 2 (WP6)

- **`ListLive` shows a failed page's error by default.** A failed read flags the kept page `error: :unavailable` and
  `list_view` renders the kit error state (retry = `"list_retry"`) from it, so an unwired screen (the Marketing leads lens
  kept the old page and showed an empty state on a failed first read) is honest without any per-screen wiring. An explicit
  `error=` still wins; happy-path markup is unchanged.
- **The rest of the tenant plane reports a failed read.** Billing (overview, invoices, plans, usage, dunning, settings),
  Marketing (campaigns, campaign detail, segments, leads), Work (tasks, task detail, projects, timeline, tree), Files,
  Chat (inbox, room), Notifications (inbox, preferences), Settings (profile, API keys, invitations, security, reveal
  approvals, replays), Flags, the Automation builder, the AI screens (agent runs and detail, CRM preview, support drafts),
  the Support KB and the public help-center portal (which used to 500 on a failed read), Tags, ObjectRef cards (a new
  `{:error, :unavailable}` reason and a "couldn't load this object" chip), Onboarding (a failed org read no longer paints
  "You're all set") and the tenant activation funnel show the kit error state, a per-section error or an error tile instead
  of "No … yet", "… not found", `$0.00`, "No invitations yet." or "No impersonation sessions recorded."; a genuinely empty
  result and a genuinely missing record keep their copy.
- **A failed write tells the user.** `Guard.write/3` passes a write's own tagged return through and turns an exception, an
  exit **or a returned `{:error, %Ash.Error.Unknown{} | %Ash.Error.Framework{}}`** (how a non-bang Ash write reports a
  data-layer outage) into `{:error, :unavailable}`, logged by name and cause as a **write** failure
  (`write failed write=<name>`, telemetry `[:samen, :web, :write, :error]` with `write` and `cause`; reads keep
  `[:samen, :web, :read, :error]`). A returned `Invalid` / `Forbidden` is a real refusal and passes through. Marking a
  notification read, saving a notification preference, revoking an API key or an invitation, minting a key, inviting,
  saving a profile or a flag change, cancelling an agent run and posting a chat message used to discard the result or
  answer "refused"/"not found" for any failure; they now say what happened with fixed, value-free copy, and an outage no
  longer prints denial copy ("Revoke refused (admin role required…)"). Copy that printed an exception or `inspect/1` output
  (flag/automation friendly errors on a raised write, `support_draft`, the campaign send pill, the file-bytes HTTP 500 body,
  the upload form) no longer does.
- **Review follow-ups.** The onboarding wizard's `verified?/2` fails **closed** on an armed host (it returned `true` for an
  unresolvable principal, bypassing the invite capability gate; sabotage 669). The wizard invite step and billing settings
  look the caller's role up through `current_membership_result`: an outage is an error state ("couldn't send — nothing was
  sent", "couldn't check your role"), still fail-closed, never "No membership in context" / "Only an admin can…". "You're all
  set" is derived from the one org read. Account health reports honest absence when a single MRR, active-subscription or
  ticket figure failed (it printed a real-looking `$0` / `0`; sabotages 87 retargeted and 670). Whether the AI draft domain
  or the impersonation-sessions table is **adopted** is decided structurally by the new `Samen.Web.Reads.Adoption`
  (repo started? configured? table present?) instead of by matching exception text: a down repo or an unmigrated table on an
  adopting host is an error, a host that never adopted the feature keeps the documented honest empty (logged once). A
  malformed notification or object-ref id is "not found", not an error log; a flag write denial shows denial copy; a failed
  chat post says why (lapsed gate, participants outage, non-participant, denial, write outage); board totals are an em dash
  when a group count failed.
- **samen_core (additive):** `Samen.Reveal.Grants.pending_for_org_result/2` and `Samen.Replay.Player.list_result/2`
  (the legacy functions are unchanged). **Host action:** none required. A host `live_session` that overrides the
  `list_view` of a `ListLive` view needs no change; a host that calls `Billing.Reads`/`Marketing.Reads`/… read helpers
  keeps every legacy return shape (new `*_result` siblings are additive). The swallow ratchet baseline shrank from 226 to 107
  clauses; the reviewed helpers carry their reason in `Samen.Web.Reads.SwallowLint`.
- **Honest reads, phase 3 review fixes.** Apps made by `mix samen.gen.app` mount `/operator/revenue` and `/operator/analytics` but
  nothing creates `mrr_revenue_rollup` / `paf_product_event_rollup`: a returned query error on a table that is not there
  (`Samen.Web.Reads.Adoption.probe/3`, structural) is now the honest empty, logged once as "feature not adopted", while a renamed
  column on an existing table is still the error pane. A fleet cockpit with no `fleet_namespace` (or one naming a domain with no
  fleet resources) shows the configuration copy, not an outage. **Webhook DLQ replay is atomic:** `Samen.Webhook.Event.replay/3`
  resets the envelope and inserts its `IngestWorker` job in one `Ecto.Multi` transaction (Oban's `oban_jobs` is on the host repo in
  every in-tree host: `config :samen_core, Oban, repo: …`); a failed enqueue rolls the reset back and the envelope stays "dead" and
  replayable. A host whose Oban repo differs from the envelope repo gets `{:error, :queue_repo_mismatch}` and nothing changes.
  An unresolvable `otp_app` can no longer disarm anything: `Samen.Web.Operator.otp_app/1` no longer rescues a raising repo config
  (the request crashes: fail closed) and `CurrentOrg.param_trust_disarmed?/1` / `Impersonation.auth_disarmed?/1` treat a nil
  otp_app as ARMED. The impersonation gate casts the `org_id` first (malformed: `:denied`, no log) and a raising lookup returns
  the new `:unavailable`, which every framework drill-in renders as a retryable error instead of the open-session-with-reason
  form; `Guard` logs only a canonical-UUID org id (else `invalid`). A forbidden read on account/ticket detail, platform billing and
  the account tiles shows denial copy, not the outage pane; the org switcher reads the Org rows alone; deliverability tells a
  failed recipient lookup ("couldn't load recipient") from an unknown one; a CSV import stops on a data-layer outage and reports
  how many rows were imported (`Csv.Report.stopped`); the aggregate screen tells a wired-but-empty loader from an unwired one; a
  raising metrics reporter or host nav resolver is reported by name. **Host action:** a host with its OWN caller of
  `Samen.Web.Operator.Impersonation.gate/3` or `gate_socket/3` (driftwood, pawchart and the framework drill-ins are updated) must
  handle the new `:unavailable` value: render a retryable error, never the open-session form. A host that relied on a mount with no
  resolvable `otp_app` being "disarmed" must set the `:otp_app` label.
- **Honest reads, phase 3 (operator plane + framework gates).** The operator console no longer renders an outage as an empty
  book, a zero or a healthy default. Accounts, desk and platform billing show "couldn't load" per header tile (each count is
  its own read, so one failed queue count is one tile) and the kit error state with a retry for the list/detail; a failed
  ticket or account detail is no longer "not found" (a malformed id still is, without an error log). Revenue (tiles +
  waterfall, cohort grid, plan table), analytics (funnel, retention), deliverability (events, suppressions — a failed
  suppressions read makes the per-event "suppressed?" flag *unknown*), the activity feed (four sub-queries, each named when it
  failed), the aggregate loader and the fleet cockpit fail one pane at a time. A fleet registry outage is an error state, not
  "Fleet not configured" / "No products registered yet" / "Nothing needs attention", and a malformed `activity_counts` entry
  from one product no longer blanks every product's merged counts. Webhook DLQ: a failed read is not "No webhook envelopes",
  and replay/resolve now say when they were refused or failed (they were silently discarded). Desk delete, ticket reply and
  the AI draft button use outage copy for an outage; the draft and analytics-ask paths no longer print `inspect(reason)`, and
  "not adopted / not configured" is decided structurally. Gates keep failing **closed** and now say so in the log by name
  (operator authority, impersonation gate, current-org membership seams, TOTP credential lookup). CSV import row messages
  are value-free. New additive siblings: `Operator.Reads.{accounts,account_metrics,platform_billing,desk,ticket_detail,account_detail}_result`,
  `desk_metrics_status`, `AnalyticsReads.analytics_status`, `RevenueReads.revenue_status`; `DeliverabilityReads.deliverability/4`
  and `ActivityReads.activity/3` return an extra `:failed` key. **Host action:** none. The swallow ratchet baseline fell from
  107 to 33 clauses (the remaining rows are driftwood/pawchart, phase 4). Sabotages 671-673 (plus 07 and 236 re-anchored).
- **Honest reads, phase 4 (the vertical host apps; the swallow baseline is now empty).** Driftwood and PawChart no longer render
  an outage as an empty list or "not found". `Driftwood.Reads` and `PawChartWeb.ClinicReads` gain tagged `*_result` siblings
  (rosters, load board, settlements, `get_driver/settlement/load/owner`, `pets_for_owner`) over `Guard.run`, with the id cast
  first (a malformed id is not-found, no error log); the legacy functions keep their shapes. The broker console (dashboard
  rollup, loads, drivers, settlements), the clinic surface (patients, pets, patient detail) and both operator impersonation
  consoles render the kit error state with a retry, one pane at a time, and never "No loads yet" / "No patients yet." with its
  create CTA for a read that did not happen; a failed owner list also stops the pet form opening (it would save an ownerless
  pet) and shows the pet's owner as unavailable, not "—". Writes tell the user: a load/driver/settlement/patient/pet save,
  delete or reveal request that fails is outage copy (`Guard.write`), never "a load reference is required" / "a first and
  last name are required" / "reveal denied"; a form submit whose changeset carries only an `Ash.Error.Unknown` is the same
  outage. Gates fail closed and say so: a reveal whose grant lookup raises is "couldn't check the reveal grant" (nothing
  revealed), a failed reveal-window lookup shows "unknown" (and reloads once, so a revealed value cannot linger) instead of
  silently hiding the open-window banner, the landing controller answers 503 instead of sending a tenant to the operator
  console when the session read OR the User/Membership read fails (`Samen.Auth.OrgActor.authorized_org_ids_result/2` and
  `resolve_result/3` return `{:error, :unavailable}`; the legacy functions keep their shape, still fail closed, and now log the
  failure by name and exception module), the "no org / run the seed command" card renders the error state when the org
  directory read FAILED rather than was empty (`CurrentOrg.list_orgs_result/1`), a failed org-name lookup shows the id and is reported, and a failed API-key /
  MCP-key lookup is reported by name while still setting no actor. `Driftwood.Directory` and `PawChart.Auth` now let a failing
  read raise: the framework (`CurrentOrg.list_orgs/1`, `authorized_orgs/2`) already catches it, denies and reports it by name.
  **Bugs fixed along the way:** the broker "Edit load" button crashed (it read a `__lane__` the raw row never had);
  `ClinicReads.update_owner/3` treated a failed read of the stored emails/phones as "none stored" and would have overwritten
  them; `PawChart.OperatorSeeds` / `Driftwood.OperatorSeeds` probes answered `true`/`false` on a failed read (skipping or
  repeating a step and still reporting success), the operator-org create fell back to a fresh-id create that the next probe
  could not find (a duplicate org per re-run), and a half-seeded operator org (accounts missing, desk agent gone) reported
  success. A failed seed probe or step is now a failed seed (non-zero exit), and the operator seed units are atomic: the Driftwood
  fresh path and each account it adds on a re-run are one transaction each (the account `Org` row is the "seeded" marker, so it commits
  only with the admin, billing and tickets it vouches for), the leads converge on a re-run, and the PawChart operator seed is one
  transaction (an interrupted run was a permanent half-seed that reported `:ok`); a seed interrupted BEFORE this change still needs a
  database reset (the loud "interrupted" error stays). `mix driftwood.seed` stays re-runnable (verified twice against the dev database);
  `mix pawchart.seed` does not call `PawChart.OperatorSeeds` (it seeds the tenant only), which was exercised directly. Also: a reveal-window outage is re-probed every 20 s instead of logging once a second per open console, and a reveal is refused while the
  windows are unknown; a suspension-table outage on a reveal is outage copy (still denied), not "no active second-party grant"
  (`Suspension.status/2`); every framework form submit (20 of them) and the broker console's go through `Guard.submit_form/4`, so an
  outage is "couldn't save — nothing was saved", a denial is denial copy and validation errors are unchanged; `Guard.pane/2`,
  `error_body/1`, `retry_event/2`, `write_copy/2`, `cast_id/1`, `first_or_not_found/1` and the `<.read_error>` component replace the
  per-vertical copies. **Host action:** none. The swallow ratchet baseline fell from 33 to 0 (the map and
  the shrink-only ratchet stay; nothing may be added back). Sabotages 678-681 (151, 172, 181, 182 regenerated onto the converted
  reads; 666 names the non-vacuity test, since the baseline-equality test cannot flip on an empty baseline) and 682-692 (the live ratchet's
  positive control; the landing 503, no-org error card, reveal-window backoff and refusal, suspension copy, seed atomicity and the form-submit classification).

### Security and correctness fixes

- The LiveView login oracle is closed; rate-limited users land on a real page. Sessions that are revoked disconnect their
  LiveView sockets; a failed revoke is never reported as revoked. Webhook raw-body reading honours the `read_body`
  contract (413, not 500).
- Audit: chain appends are transactional with a per-org advisory lock; `aud_event` partitions roll forward by calendar
  month and at boot.
- Cross-tenant workflow kill/rearm in operator automation health fixed (see host action 4). A feature flag resolves from its
  owner org's rows only. Marketing sends cover the whole segment, are paged and idempotent per (campaign, subscriber);
  CRM sequence enrollment with a blank or unknown contact id is an error.
- Fleet ingress: an unconfigured `/fleet/health` answers 503 with a body that says so. TOTP enrolment keeps its pending
  secret across remounts. Chat/support/operator views show the newest 200 messages. Billing overview shows a plan's real price.
- No local machine paths in tracked files (`scripts/no_local_paths`, with its own sabotages).

### AI plane

- **Instructions apart from data** (ADR-043 §5.1a, ADR-047 §5.2a): sealed `:system` and role-structured `:turns`; native
  tool use with `tool_use`/`tool_result` and honest stop reasons (`:truncated`, `:refused`, `:unexpected_stop`,
  `:rate_limited`, `:overloaded`, `:provider_timeout`); explicit transport timeouts and bounded retry; prompt-cache
  breakpoints; per-agent `model:`. An opt-in live agent trajectory eval (`SAMEN_AI_LIVE`) joins the keyless suite.
- Context compaction (ADR-048) fixes: the failed attempt and the Level 2 summarizer are billed what they spent; cached input
  is its own token bucket end to end (#74).

### Observability, replay and usage metering

- **ADR-052:** the observability plane is lit (LiveView/request wide events, reveal and job spans, OTLP mapping, `:logger` tier
  of `no_plaintext_pii`), and a masked **session replay** ships (capture kernel, default-deny sanitizer, player on both
  planes, `replay_schema` verifier, runbook). Driftwood captures in dev only.
- **ADR-051:** usage-metering capture — an insert-only ledger behind `Samen.Billing.Meter`, `Usage` as a tally derived from it,
  a mirrored per-period limit (`within_limit?/4` fails closed), and a tenant usage panel.

### Ash Signals and dependencies

- Ash 3.34.4 → 3.37.2 (clears 31 advisories), AshPostgres 2.15.2, AshOban 0.10.2; `mix samen.verify.signals_no_pii` (no PII in a
  signal); archive/restore cascades of the CMS, Support, Chat and Work scopes are now Signals listeners (#96).

### CI, tooling and the proof corpus

- **ADR-053:** one driver (`scripts/ci quick|pr|full`), budgeted and resumable, content-cached, mirrored in GitHub Actions;
  `scripts/counts`, `scripts/docs_check`, `sabotage new|reanchor`, N-lane sabotage replay, concurrent gen probes on a private
  abbrev registry, a compiled-dependency cache. The sabotage corpus grew from 356 to the generated count in CLAUDE.md.
- Toolchain pinned (`.tool-versions`: Elixir 1.20.4 / OTP 29.1.1) and enforced by the `toolchain` step; Dialyzer in the default
  gate over all product projects; one sanctioned shared-sandbox helper, `Samen.TestSandbox.shared!/1`.
- Flakes fixed rather than retried: pinned clocks, tests wait for events not durations, sandbox mode is never left `:auto` (#103).
- **A self-test can no longer write to the repo it tests.** `scripts/ci_test.sh` built its fixture repos with `cd "$R" && git init …; …; git add -A && git commit … && git update-ref refs/remotes/origin/main HEAD`, chained only on the first line: when `$R` could not be entered the rest ran in the caller's directory, committed onto a developer's branch and moved the real `origin/main` (so every diff-aware gate selected nothing). New `scripts/fixture_guard.sh`, sourced by `ci_test.sh` and the sabotage-tooling, lanes, apply-check and double-sweep self-tests: no usable temp root exits before anything runs; `git` is shadowed and refuses (rc 97) any command whose repository is not inside the physical temp root; the fixture builder is `set -e` with a fatal `cd`; on exit the real repo's HEAD, branch, `origin/main` and staged index are compared with their start state (not the working tree, which neighbouring steps and Python's bytecode cache legitimately write) (`SELF-TEST ESCAPED INTO THE REAL REPO`, never auto-repaired). `sabotage reanchor`'s scratch repo checks its `git init` and toplevel. New case `ESCAPE` (sabotages 891-892).

### UI kit, data map and landing page

- Kit: loading/error/empty states, drawer accessibility, flash/connection banner from the LiveView layout, files links that carry
  `?org=`, a sideways-scroll root cause fixed. The operator plane gains a generated **data map** (ERD + architecture, #97).
  The landing page was rebuilt as a feature-by-feature story with real product screens.

### Generators, docs and agent experience

- Generators and `mix samen.abbrev.reserve` refuse unknown or malformed flags before any side effect. Abbrev errors name the
  sanctioned `mix samen.abbrev.reserve` command and the registry file actually read.
- Generated apps ship `AGENTS.md` (the gate, the failure index, the hands-off rules). `mix <app>.seed` no longer starts the
  HTTP listener. Every `mix.exs` and generator template declares `elixir: ">= 1.20.4"`, checked by the `toolchain` step.
- Docs: the glossary, a docs index that separates using Samen from project history, an ADR status column, front-door counts
  generated by `scripts/counts --docs`, getting-started prerequisites; `docs/next-session-brief.md` moved to `docs/archive/`.

### Added

- **The G-06 double sweep is machinery, not prose** (`scripts/double-sweep.sh`, wired
  UNCONDITIONALLY as `./ci.sh`'s first step): every run sweeps the sabotage corpus twice —
  the branch's NEW patches against a pristine `git archive` of `origin/main` (each must
  FAIL there, or it anchors on nothing the branch added) and the WHOLE corpus against the
  tree about to ship (proving no edit disarmed an already-shipped sabotage). The new-patch
  set is derived by set difference and each failing set is re-derived by its own sweep, so
  no count is ever inherited. Distinct exit codes name the failure: 3 anchor, 4 disarm,
  5 accounting. `git apply --check` only — ~6s over 324 patches, no compile, no DB — which
  is what makes an always-on gate affordable; the expensive REPLAY stays the opt-in
  `SAMEN_SABOTAGE=1` harness. Before this the rule lived only in session prompts, and nine
  commits disarmed a shipped sabotage anyway. `scripts/double_sweep_test.sh` (also
  unconditional in `ci.sh`) proves the sweep goes red once per failure class against a
  throwaway fixture repo, including a mutation that deletes its own coverage counter.
- **Canonical Work scope — `Project` + the self-referential `Task`** (ADR-041 §3, F1): a new
  `Samen.Scopes.Work` blueprint ships one canonical Work item (`kind`/`title`/`body`/`status`/
  `priority`/`due_at`/`completed_at`, a generic CRM-agnostic `(subject_key, subject_id)`
  object-ref anchor, `custom`, `owner_id`, and the self-referential `parent_id` Subtask tree
  with cycle refusal), archivable with a subtree cascade. Every vertical inherits Project +
  Task at ≈0 authored LOC; no PII (the scope's catalog PII map is empty).

- **Mutation testing as a gate** (ADR-049): `scripts/mutate.sh` enumerates mutation sites
  **mechanically from the AST** (`scripts/mutation/mutate.exs` — `Code.string_to_quoted/2` with
  `columns: true` plus a literal encoder, never a regex) over four deliberately-chosen operator
  families (`EQ` `==`/`!=`/`===`/`!==`, `REL` `>`/`>=`/`<`/`<=`, `BOOLOP` `and`/`or`/`&&`/`||`,
  `BOOLLIT` `true`/`false`), splices each at its exact line:column, and requires it to be killed by
  that file's **OWNING** test files only — so a kill is attributed by construction, not counted.
  This answers the converse of the question the 328-patch sabotage corpus answers: that corpus
  proves every guarantee the repo *claims* is still guarded, but each sabotage is a claim someone
  thought to make, so it cannot report what it is missing. Where the owning-test column is derived
  from the sabotage `APP:`/`TEST_FILES:` headers, the attribution is already gate-proven. Five
  non-weakenable contracts: **baseline green before scoring** (against a red suite every mutant
  "dies" and the gate reports a confident 100%); **a kill is a NAMED test failure** — a non-zero
  exit with no `N) test` header means the *compiler* refused the mutant, scored `BUILD-REFUSED`
  and never a kill (the owning suites deliberately run **without** `--warnings-as-errors` so a
  warning masquerades as neither); **byte-exact SHA-256 restore** on every exit path including
  SIGINT/SIGTERM; **an unexempt survivor fails the run**; and **the full report before the
  failure** (a mutation run's value is the complete survivor list). Selection mirrors
  `sabotage.sh`'s grammar (`--app`, `--file`, `--family`, `--changed [<ref>]` with the same
  load-bearing untracked-file union, `--list`/`--dry-run`; same-flag-twice is an error; different
  flags intersect; a filtered run's success line is distinct from a full run's) and adds
  `--corpus` (derive the target set from the sabotage corpus — 163 (file, app) rows over 155 distinct lib files / 2,852 mutants, a soak
  not a gate step), `--shard <i>/<n>` (a deterministic partition, proven disjoint **and** total, so
  a soak is schedulable without overlap or gaps), and `--emit-patches <dir>` (write each survivor
  as a sabotage-format patch with `MUST_FAIL` left TODO — the promotion path that turns a
  mechanically-found hole into a permanent hand-named guarantee).
- **The mutation gate's exemption ledger is content-pinned, not line-pinned** (ADR-049 §3):
  `scripts/mutation/ledger.tsv` keys each exemption on the SHA-256 of the **exact source line** it
  excuses, so inserting lines above a justified survivor keeps it valid while **editing that line
  expires it** — `scripts/mutation_lint.sh` then fails the row as STALE. Exactly two classes are
  allowed (`EQUIVALENT` with a specific proof; `ACCEPTED_GAP` with a mandatory `ref=` naming the
  ADR/backlog item that owns the hole) and an exemption whose mutant is now **killed** fails the
  gate as obsolete, so the ledger shrinks by construction as tests land. Exempt and unexempt
  survivors are counted separately, so no report can round a ledgered hole into a clean number.
- **The mutation gate is itself refutable** (ADR-049 §6): `scripts/mutation_selection_test.sh`
  drives the gate's scoring logic against a throwaway probe module with stub runners — 30
  assertions, ~15s, no database, no real mutant applied — with a negative control for each way a
  mutation gate can lie rather than crash: a runner that always passes (every mutant survives, the
  gate must FAIL — a gate that cannot report a survivor reports 100% forever), a failure with no
  test header (must be `BUILD-REFUSED`, zero kills), a RED baseline (must fail **and print no
  score**), a stale ledger hash, an `ACCEPTED_GAP` with no `ref=`, a three-character "reason", an
  exemption whose mutant is now killed, a zero-site watch-list row, a missing owning test file, a
  splice at a column that does not hold the expected token, and `--shard` shards proven both
  disjoint and total. Wired into `ci.sh` as **two unconditional steps** (preflight + self-test,
  ~17s, no DB, nothing mutated) plus one **opt-in** replay tier, `SAMEN_MUTATION=1 ./ci.sh`,
  matching the sabotage harness's posture.

### Fixed

- **An automation run now executes the definition it was TRIGGERED with, not the one the rule
  happens to carry at execution time** (T162, ADR-039 §8.5; `Samen.Automation.Definition`).
  `RunWorker` carried only a `workflow_id` from enqueue to execution and re-read the rule at
  perform time, so a tenant edit landing while a run sat queued — or between Oban retries of
  one job — changed what an already-triggered run did, and a historical `Automation.Run` row
  could only be read against the rule as it looks today. `DispatchWorker` now stamps a
  SNAPSHOT of the definition (`actions`/`conditions`/`resource_key`) plus its content digest
  into the job args as it enqueues; `RunRecord` copies both onto the Run row **from those same
  args** (new `definition` / `definition_digest` columns), so the record and the execution
  cannot disagree, and `digest(run.definition) == run.definition_digest` makes the row
  self-verifying. Retries re-execute the same pin because the pin rides the args. Only the
  DEFINITION is pinned: both kill-switches, the owner and the governed subject re-read stay
  LIVE, so a workflow paused or killed after enqueue still skips — carried as standing
  controls beside the pinning reds, with sabotages `364` (pin recorded but ignored at
  execution) and `365` (enqueue stops stamping). No new PII surface: the snapshot copies three
  columns that are already non-PII by schema via the write-time `NonPiiPredicates` refusal —
  rule structure, never a subject value, so ADR-039 §13's undo-snapshot rejection is untouched.
- **`samen_core/test/test_helper.exs` no longer blows up as a bare `MatchError` when a previous
  run's connections defeat the test-DB drop** (found by ADR-049's gate, which runs `mix test`
  dozens of times back to back and so loses that race regularly): `storage_down` cannot drop the
  database, the following `storage_up` answers `{:error, :already_up}`, and the helper crashed with
  no explanation. The drop is now retried briefly and then fails **loudly** with the reason and the
  fix. `{:error, :already_up}` is deliberately **not** tolerated — the drop is what makes the
  schema match the generated migrations, so accepting an un-dropped database would quietly run the
  suite against a stale schema.

### Changed

- **Six real holes found by the mutation gate's first run are closed with tests** (ADR-049 §7,
  MG-01…MG-06): `Samen.Pii.Classification.pii?/1` — the public "is this type PII" predicate —
  could be **fully inverted** with nothing noticing, because its owning suite tested `classify/1`
  exclusively and `pii?/1` had zero coverage (an inverted `pii?` is a total fail-open);
  `classified?/1`'s unknown-type branch answered on **atom-ness** rather than non-PII-registry
  membership under `and`→`or`, calling every atom "classified"; `Samen.ScopeMaskCase`'s own
  anti-vacuity guard (`names == [] and handles == []`) survived `and`→`or`, which would have
  refused every **one-sided** call — the normal shape of a real mask proof — while every test in
  its suite stayed green; `Samen.Delivery.Chokepoint.resolve_provider/3` returned `{nil, %{}}`
  (which reads downstream as a *resolved* provider — a fail-open onto a nil adapter) because
  `is_atom(nil)` is `true` and the `and not is_nil(...)` half was the entire guard; and
  `suppressed?/2`'s `== true` strict coercion and its documented **fail-closed-on-raise** promise
  ("a broken check must never silently let a send through") both had no test at all. The remaining
  16 survivors are ledgered as individually-referenced `ACCEPTED_GAP`s — highest severity being the
  approval gate's `authorize?: true`, whose loss turns the gate into a policy **bypass** its owning
  suite does not notice — and 1 as a proven `EQUIVALENT`.

- **Tier-1 custom fields gain five new bounded types** (ADR-036 H6): `money`, `url`, `phone`,
  `email`, `address` join `Samen.CustomFields`'s existing `string`/`integer`/`number`/
  `boolean`/`date`/`enum` set, reusing the matching `Samen.Type.*` module's own cast/
  validation logic and bounded constraints (`currencies` allowlist for money; `schemes`/
  `max_length` for url; `max_length` for phone/email; `allowed_countries` for address). A
  non-`pii_declared` custom field of type `email`/`phone`/`address` is refused BY TYPE, not
  merely by value-shape heuristic (closing a gap the heuristic alone can't reach for a
  MAP-valued `address` field) — "a Tier-1 custom field can never be a vault bypass" now holds
  for all eleven types.
- **`mix samen.gen.resource --field-type` — the full rich-type menu** (ADR-036 H7): the
  generator's scaffolded resource's ONE scalar `pii do` vault field can now be declared as
  any of `string | money | percent | score | duration | priority | url | email | phone |
  address` (default `string`, byte-identical to pre-existing output). Every menu entry still
  materializes as a `Samen.Type.VaultField` `vt_*` token column regardless of its declared
  logical type — only the resource's `pii_attribute` declaration and the generated G26 test
  files' sample values vary per entry.
- **`Samen.Web.Csv` gains a Duration cell clause** (ADR-036 D5/H7): the canonical export form
  is ISO-8601 (e.g. `"PT5400S"`), matching the H2 contract table — `Samen.Type.Duration`'s Ash
  value is a bare integer (no wrapper struct), so the cell serializer now consults the
  column's declared Ash type before falling back to the generic value-shape dispatch every
  other cell already used.
- **E7 audit-on-write — the `versioned` blueprint opt-in** (ADR-040 §6, T119): a resource
  declares `use Samen.Resource, versioned: true` (mode `:changes_only`, the default) or
  `versioned: :snapshot` and ash_paper_trail (ADR-037 §5.4 ADOPT) generates a governed
  `<Resource>.Version` recording every create/update/destroy as an attributable, token-only
  diff. The generated version resource gets FULL samen governance (INV-3, §6.2): an
  allocator-owned abbrev injected into its `samen do abbrev end` section at build time (the
  first auto-allocated abbrev on a generated resource; registry stays HANDS-OFF), prefixed
  columns, a mirrored `org_id`, OrgScope policies, catalog registration, and the
  `no_plaintext_pii` roster. INV-1 holds by construction: a vault-routed (🔒) attribute
  versions as its `vt_*` token, NEVER plaintext, for BOTH `:changes_only` and the full-row
  `:snapshot` reconstruction (`store_action_inputs?` is `false` forever; `:full_diff` is
  refused substrate-wide). The four audit tiers stay disjoint (§7.4): a versioned +
  impersonated write produces BOTH a Version row (E7) and a separate §6.6 `impersonation_write`
  governance `aud_event` — never one row serving both (the impersonation-write audit no-ops on
  version resources).

### Fixed

- **`scripts/sabotage.sh` no longer under-reports its own coverage.** The harness is
  fail-fast and iterates in the glob's LEXICOGRAPHIC order (`240-` before `44-`), so an
  abort printed only the patch that died: a `--touching` run that SELECTED 34 and
  EXERCISED 3, and a full run that SELECTED 324 and EXERCISED 34, were both indistinguishable
  from broad coverage. Every exit path now prints `SABOTAGE HARNESS: PROCESSED <n> of <m>
  SELECTED`; an abort additionally NAMES every patch it never exercised and says in words
  that the run is not coverage. Each replayed patch is prefixed `[k/m]`, and `ALL PASSED`
  is now guarded by a `PROCESSED == SELECTED` invariant.

### Removed

- **BREAKING (pre-1.0): the CMS `ContentVersion` resource is retired** (ADR-040 §6.5, T119).
  The bespoke `content_version` ledger (`define_content_version`, the `<abbrev>_content_version`
  table, the admin-gated `:create_version` action) is removed in favor of E7 audit-on-write:
  CMS `Page`/`Post`/`Block` now declare `versioned: :snapshot`, so ash_paper_trail records a
  full-row `<Resource>.Version` snapshot on EVERY tracked write (create/update/publish/
  mark_archived/archive/restore) — fixing the long-standing gap where status transitions
  promised a version but only `set_attribute`'d (nothing ever appended a `ContentVersion` row).
  Content history now reads `Demo.CmsScope.{Page,Post,Block}.Version`; demo's `:create_version`
  smoke/test call sites are rewired to assert the automatic version rows. Zero data drop: the
  ledger held only dev/fixture data (no lifecycle hook ever wrote it, no production host mounts
  the CMS scope), so a clean drop/create produces the paper_trail-backed shape — the historical
  `add_cms_scope` migration no longer creates the table, and a guarded, idempotent
  `DROP TABLE IF EXISTS` + catalog cleanup (T97 move-then-drop convention) sweeps any lingering
  dev DB. The retired `cvr` abbrev stays in the registry (never recycled — permanence). PITR
  is not needed (no data).
- **BREAKING (pre-1.0): the CRM `Activity` resource is removed** (ADR-041 §5, operator ruling
  M5). `Activity` (call/email/meeting/note) was **destructively migrated into the canonical
  Work-scope `Task`** and its table dropped on every host (`act_activity`/`fac_activity`/
  `vce_activity`/`swa_activity` → `<work>_task`). A contract-phase, idempotent, per-host
  `INSERT … ON CONFLICT DO NOTHING` + `DROP TABLE` copies **every** Activity field onto Task
  field-for-field (§5.1) with **zero data drop**: `type→kind`, `subject→title`, body/status/
  due_at/completed_at/custom/id/org_id/timestamps verbatim; the ≤3 CRM foreign keys collapse to
  the primary subject anchor by precedence (`opportunity ▸ person ▸ company`) **and** the full
  non-null ref set is preserved in `custom.crm_refs`. The CRM detail timeline + composer now
  read/write the Work `Task` through the object-ref anchor (OR-matching `custom.crm_refs`), so a
  user sees the identical event stream. Cross-org protection moves from the belongs-to
  `SameOrgFk` to the org-scoped `Samen.Web.ObjectRef.resolve` write boundary — a cross-org
  reference is now **inert** (unresolvable) rather than a `SameOrgFk` validation error.
  Driftwood's `CheckCall` ubiquitous-language alias now re-identifies `Driftwood.Work.Task`.
  PITR is the production control for the contract phase (no `down/0` round-trip).

### Changed

- **BREAKING (pre-1.0): CRM Opportunity + Billing Price money columns.** `Samen.Type.Money`
  (ADR-036 H1, a thin wrapper over `AshMoney.Types.Money` — ADR-037 §5.2 ADOPT) replaces the
  paired `value_cents`/`unit_amount_cents :integer` + `currency :string` convention with ONE
  `money_with_currency` Postgres composite column (`Opportunity.value`, `Price.unit_amount`).
  A destructive, single data-copy migration (no deprecation window — the integer-cents → composite
  transform is a lossless bijection) ships in every host (`demo`, `driftwood` — both the tenant and
  operator Billing mounts, `pawchart`) and in the `mix samen.gen.app` generator templates. Every
  production reader/writer of the old columns (the kernel MRR source, the raw-SQL revenue rollups,
  the `samen_web`/vertical UI, seeds/test-support) was repointed in the same change (ADR-036 §4.5).
  Money self-classifies non-PII behind a foundry-shipped `Samen.NonPii.TypeClearance` entry
  (ADR-034 gate). `Samen.Web.Csv` gained a Money cell clause (`"USD 12.34"`, ISO-4217).

## [0.1.0] — 2026-07-20

First tagged release — the public snapshot of the Samen foundry.

### Included

- **Kernel (`samen_core`)** — per-subject vault + KMS key hierarchy, crypto-shred with a
  destruction oracle, two-plane PII masking, token-blind cross-tenant aggregates, a
  hash-chained append-only audit log, the self-qualifying catalog, and the verifier gate.
- **Web framework (`samen_web`)** — inherited LiveView surfaces (CRUD + list ergonomics,
  notifications inbox, operator cockpit, global search, files, CSV import/export, self-serve
  settings) with per-plane masking by construction.
- **Generators** — `mix samen.gen.*` emit a running, correct-by-construction product with
  web / API / seed / observability / deploy scaffolds, including a readiness (`/readyz`)
  probe over Postgres, the KMS store, and Oban.
- **Verticals** — `driftwood` (freight) and `pawchart` (vet clinic) prove the substrate.
- Workstreams A / B / D / E shipped and adversarially gated — see
  [`docs/saas-gap-roadmap.md`](docs/saas-gap-roadmap.md).

### Notes

- **AI-authored.** Every commit is `Co-Authored-By: Claude` (see the README authorship note).
- Several adapters ship as documented **fail-honest stubs** (SMTP/ESP, S3, Stripe sync): they
  return `{:error, :not_configured}` or a labeled no-op, never a false success. End-user auth
  is **host-owned** — Samen governs the identity and billing you bring.

[0.1.0]: https://github.com/ckluis/samen/releases/tag/v0.1.0
