# ADR-062 — Names and versions: each app keeps its own names, and Samen is a dependency with a version

- **Status:** **Accepted (2026-12-25); BUILT.** Sections 2 to 6. The first release an app can take by its tag is
  0.9.0 (`v0.9.0-rc.1`), which still has what 1.0 removes; the frozen list of D10 begins with 1.0.
  All of it can change until version 1.0 is released.
- **Date:** 2026-12-25
- **Amends:** ADR-023 (what the allocator refuses), ADR-058 §3 (`reserved_abbrevs.json` lists the kernel's names too; `prefixes:` without
  `adopted_from:`). Supersedes ADR-006 §4 and ADR-033, and closes ADR-025.
- **Governs:** `Samen.Abbrev.Framework`, `Samen.Suite.Reserved.kernel/0`, the `kernel` list of
  `samen_core/priv/samen/reserved_abbrevs.json`, the `:carried_over` option of `Samen.AbbrevRegistry.validate_host/5` and
  `mix samen.abbrev.reserve`; `config :samen_core, :abbrev_registry`, `mix samen.abbrev.extract`; `Samen.Surface`, `mix samen.surface`, `priv/samen/public_surface.txt` of each package and
  `docs/compatibility.md`; `mix samen.gen.app --tag`, `scripts/release_check`, `scripts/vendor_report`.
- **Builds on:** ADR-001 (self-qualifying storage), ADR-054 (one instance and one database per app), ADR-055.

---

## 1. Context

An abbrev is permanent: it is in the name of a table and of each of its columns. One committed file in `samen_core` holds those of the
framework, of its test fixtures and, before section 4, of every app. An app outside this repository wrote into its copy of the framework,
and carried its rows over at every upgrade. The framework also adds tables from release to release, and a name it takes must not be one an
app has.

## 2. Which names are the framework's

**D1. One generated file lists them**, `samen_core/priv/samen/reserved_abbrevs.json`: `abbrevs` for the suites' resources (ADR-058) and
`kernel` for the tables every app gets, with those of the AI, replay and key store parts. Tests compare the kernel's list with the
framework's tables and resources, in both directions. A scope that is not a suite yet is instantiated by the app under the app's own
names; its defaults join the list when it becomes a suite.

**D2. Every abbrev that starts with `q` is kept for later releases.** The allocator proposes one of them for a new resource of the
framework. From 1.0 on, each new table of the framework has such a name.

## 3. What the allocator refuses

**D3.** An app cannot newly reserve a kernel prefix, a suite's default or a `q??`. This is asked in
`Samen.AbbrevRegistry.validate_host/5`, which the command and all generators go through.

**D4. A row that is there stays.** Tables are never renamed, so an abbrev an app has in its registry remains its own, whatever the lists
say later. An app that brings its rows into another registry states that the tables exist (`--carried-over`). That holds for `q??` and
the suites' defaults. A kernel prefix is refused all the same, with both owners named, because the kernel's tables cannot take another
name.

## 4. The app's own registry

**D5.** Each app keeps its rows in its own `priv/abbrev_registry.json`, which its config names; `mix samen.abbrev.extract` takes them from
the shared file. The build checks an app's resource against the app's file, and an adopted suite against the row of the app's former
module there. A resource is compiled again when the file changes. Two apps may have the same name: ADR-006 kept one file because two
apps might share a database, and Samen runs as one app per database (ADR-054).

- **A new app starts with one.** `mix samen.gen.app` writes the file and its config line, and nothing outside the new app. The generator
  probes of this repository run on that too: no environment variable moves a registry.
- **The file names its app.** `"app"` beside `"abbrevs"` tells it from the shared file, so a command that runs elsewhere finds and writes
  the right one, and the shared file named by mistake is refused.
- **The shared file keeps its rows,** and none is edited or removed by hand. The framework's test fixtures use it, and so does an app
  without the config line: it is told once in a build, and from version 1.0 on its build stops. Until then the shared file keeps its own
  rules: one owner for an abbrev across all of its namespaces (ADR-025).
- **A lost row is found.** `mix samen.verify.prefixes` compares the file with the catalogue of the database, which has the name of a table
  also when its module is gone. A table without a resource, such as a rollup of the app's own, needs a row as well.
- **Both want the same name.** The app keeps what it has. A suite it lists gets another abbrev for that resource, before the table exists:
  `prefixes:` in the suite's config without `adopted_from:`. The build refuses the two together and prints the lines. The app reserves
  that abbrev as its own, never a `q??`. A kernel prefix has no such way out and is refused by the command, the allocator and the build.
- **Nothing is written below `deps/`,** where the next `mix deps.get` would lose it.

## 5. The version

**D6. An app takes a release by its git tag.** All packages of a release have one version number. A person makes the tag; no script or
workflow tags or publishes. Hex can be added later.

- `mix samen.gen.app --tag vX.Y.Z` writes `git:`, `tag:` and `subdir:` for each package. The packages name `samen_core` by path, so the app says
  `override: true` on it. Git fetches the whole repository for each package, and the paths between them hold. The tag must be the release the
  generator is of: its templates are written for that one. Without `--tag` an app names Samen by path, as the hosts of this repository do.
- The image of such an app is built from the app alone. An app by path needs the directory above as its build context.
- `mix samen.upgrade` takes an app to another release. `--to` changes the tag; `--from`, with the new release in the app, lists the steps of
  the guide for this app and writes the missing schema delegate. It shows, and writes only with `--apply`. It opens no database, asks no
  git remote (`mix deps.get` is the next line it prints), commits nothing, and refuses while the app has changes that are not committed.
  - The guide is the one source of the steps. Each step has a line `<!-- applies: … -->` that says for which app it is, by what a line of the
    app's files has, and `scripts/docs_check` refuses a step without one. The command finds what a step is about, not whether it is done.
  - An app below 0.9.0 cannot go to 1.0.0 at once: 0.9.0 has the old engines, the new ones and the commands that convert what is stored,
    and 1.0.0 has only the new ones.
  - It refuses to write while a table of the app has a prefix of the framework's own tables, and names both owners.
- `scripts/release_check X.Y.Z` says whether a commit is a release: the whole run is green on it, one number in every package, a dated section
  of the changelog with the schema version and the tested versions, the guide from the release before, schema steps and names as they were
  released, and the list of section 6 frozen. It makes no tag.
- `scripts/vendor_report <copy>` lists what an app added to or changed in a copy of Samen, which has to go before the copy becomes a tag.
- The schema version stays a number of its own, and the notes of a release state it.

**D7. Dependencies are ranges**, so an app can take a security fix of Ash without a release of Samen. The lock files of this repository
are the tested set, and the notes of a release name it. Two stay exact: `dialyxir`, which no app gets, and `ash_rate_limiter`, whose 2.0.0 was
withdrawn (ADR-037 section 5.14).

## 6. What 1.x promises

**D8.** Within 1.x these do not break: documented modules and functions, route macros, the resource DSL, config keys, Mix tasks and their
flags, table and column names, names of suites and abbrevs, and the shape of the JSON API. What is deprecated warns for at least one
minor release and goes at 2.0 at the earliest.

**D9. The release before runs on the newer schema within 1.x**, so a deployed app can go back one release without touching its database.
A schema step that cannot allow this waits for 2.0.

**D10. A list per package holds the names of D8** (`priv/samen/public_surface.txt`), written from the compiled code and the source. It is
open until 1.0: a difference is reported and refuses nothing. The release of 1.0 freezes it, and from then on the test suite of the
package refuses an entry that is gone, and a new callback without a default in a listed behaviour, until the major version is higher. A
module leaves the promise by `@moduledoc false`, which is free only while the list is open. The options of a macro and inside a config
entry are promised and not in the list. The shape of the JSON API has its own check in each app (`mix samen.verify.api_contract`).

## 7. Rejected

- **`z??` for later releases.** A deployed app has names there.
- **Taking names back from an app.** It would rename tables that hold data.
- **Checking at compile time instead of at the reservation.** An app that has a name today would stop building.
