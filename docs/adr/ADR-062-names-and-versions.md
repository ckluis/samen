# ADR-062 — Names and versions: each app keeps its own names, and Samen is a dependency with a version

- **Status:** **Accepted (2026-12-25); BUILT in part.** Sections 2 to 4 are built, and the list of section 6. Section 5 is
  decided and not built. All of it can change until version 1.0 is released.
- **Date:** 2026-12-25
- **Amends:** ADR-023 (what the allocator refuses), ADR-058 §3 (`reserved_abbrevs.json` lists the kernel's names too; `prefixes:` without
  `adopted_from:`). Supersedes ADR-006 §4 and closes ADR-025. When section 5 is built it supersedes ADR-033.
- **Governs:** `Samen.Abbrev.Framework`, `Samen.Suite.Reserved.kernel/0`, the `kernel` list of
  `samen_core/priv/samen/reserved_abbrevs.json`, the `:carried_over` option of `Samen.AbbrevRegistry.validate_host/5` and
  `mix samen.abbrev.reserve`; `config :samen_core, :abbrev_registry`, `mix samen.abbrev.extract`; `Samen.Surface`, `mix samen.surface`, `priv/samen/public_surface.txt` of each package and
  `docs/compatibility.md`.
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

## 5. The version (decided)

**D6. An app takes a release by its git tag.** All packages of a release have one version number. A person makes the tag; no script or
workflow tags or publishes. Hex can be added later.

**D7. Dependencies are ranges**, so an app can take a security fix of Ash without a release of Samen. The lock files of this repository
are the tested set, and the upgrade guide names it.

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
