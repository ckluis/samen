# ADR-065 — Time zones, dates and numbers: the reader's zone, one helper, and a check on new dates

- **Status:** **ACCEPTED (2026-12-26); the columns, the choice, the helper, the check, the zones of mails, digests, workflows and calendar files, and the dates of the framework's pages are BUILT.**
- **Date:** 2026-12-26
- **Governs:** `Samen.TimeZones`, `Samen.Format`, `Samen.Identity.TimeZone`, `Samen.Identity.Reader`, `Samen.Automation.NextFire`, `Samen.Lint.Dates`, `Samen.Schema.V14`, `mix samen.verify.dates`.
- **Builds on:** ADR-064 (languages), ADR-055 (the schema of the framework).

---

## 1. Context

Every time is stored in UTC, and pages, digests and schedules used UTC too. Somebody in Amsterdam reads an hour that is one or two off, and a workflow "at 9:00" runs at 11:00 in summer.

## 2. Whose zone

**D1. The zone belongs to the reader, and is found as the language is**: the person's own, else the organisation's, else the app's (`Etc/UTC`). It is a column `time_zone` on `User` and `Org`
(version 14 of the schema), empty for "as the next one". One read gives language and zone (`Samen.Identity.Reader`). A failed read is reported and gives the app's default. The zone belongs to a process, like the language.

**D2. Before sign-in it is the app's**, because a browser does not send its zone. An operator's page is in the operator's own zone, on a customer's data too.

**D3. A mail or a notice is in the zone of who gets it**, and for somebody without an account in that of the organisation.

**D4. What a program reads stays in UTC**: stored values, exports, the API, MCP, webhooks, logs, audit details. So do the figures that are compared with a provider or across organisations: billing periods, AI cost, the reports of an operator.

**D5. The days of a report of an organisation are the organisation's**, so that two people see the same numbers. "Today" and the current month are the viewer's. A date without a time is never shifted.

## 3. Schedules, digests and events

**D6. The schedule of a workflow has a zone of its own** (`schedule_time_zone`), and empty means UTC, so a workflow from before keeps its times. A new schedule gets the organisation's zone when it is made; a later change of that zone moves no
workflow. A name the database does not know is read as UTC and reported.

**D7. A cron expression is read on the clock of its zone.** A time that does not exist on the night the clock goes forward becomes the first one after it, and one that comes twice runs once, at the first. An expression for every hour goes on by the real hour.

**D8. A digest is due in the recipient's zone**, and counts its days there. `digest_timezone` on the preference comes first when it is anything but `Etc/UTC`, its default.

**D9. An event that repeats keeps its hour on the clock of its own zone.** A calendar file writes such an event with `TZID` and describes the zone, so that a calendar program repeats it the same way. Every other time in it is in UTC.

## 4. The database of zones

**D10. `tz` is a dependency of samen_core.** Its rules are compiled in, it opens no connection and starts no process. The framework hands it to each call by name and does not set Elixir's global database; an app
that uses another names it in `config :samen_core, Samen.TimeZones, database: …`. Rejected: `tzdata`, which looks for updates on the network unless told not to, and the zone files of the system, which a slim container does not have.

## 5. The form of a date and a number

**D11. `Samen.Format` writes every date, time, number and amount a person reads**, in the language and zone of the process or in those it is given. English keeps the form that sorts (`2026-12-26 14:05`). A table in the module has the usual
form of about 20 languages, and an app replaces an entry. Rejected as the default: Localize, which every app has through ex_money, because each language besides English is a download into the build.

**D13. A form asks for a time in the reader's zone where it says so** (`form_field` with `type="datetime-local" in_zone`), and `Samen.UI.Form.params/1` turns what was typed into UTC before the form sees it. Without `in_zone` a field means
UTC, as before, so a page that does not convert keeps its times.

## 6. The check

**D12. `mix samen.verify.dates` counts the dates written by hand per file, and the counts only go down** (`priv/dates_baseline.tsv`), as `mix samen.verify.text` does for texts and with the same code. It reads the pages and mail builders only,
and finds calls, not the meaning of a value: a page that prints a `DateTime` as it is passes. A line that must stay in UTC says why (`# date: <why>`). A generated app starts with an empty baseline.

## 7. Consequences

- A page reads the person and the organisation once more than before when the app offers one language, in one query each, and only when the page writes a time.
- An app with an Identity or an Automation of its own adds the columns itself (step D102 of `docs/upgrade/from-v0.9.0.md`).
