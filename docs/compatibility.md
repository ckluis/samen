# What a version of Samen promises

**Until 1.0 is released, nothing on this page is promised yet.** It describes what holds from 1.0 on (ADR-062). Samen follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html): 1.1 adds, 1.1.1 fixes, 2.0 may break.

## Within 1.x, these keep working

| What | How it is held |
|---|---|
| Documented modules, and their documented functions, macros and callbacks | the list below |
| Route macros of `Samen.Web.Router` | the list below, for the macros. Their options are part of the promise and are not in the list |
| The resource DSL: sections and options of `samen`, `pii`, `meaning` and `context` | the list below |
| Config keys of `:samen_core`, `:samen_web` and the packages, and those Samen reads from your own app | the list below, for the keys. The options inside an entry are part of the promise and are not in the list |
| Mix tasks and their documented options | the list below |
| Names of the framework's tables and columns, of suites and of abbrevs | the list below, and the schema steps: a released step is never rewritten |
| The shape of your JSON API | `mix samen.verify.api_contract` in your own app |

- An upgrade goes from any 1.x to any later 1.x, with the steps of the [upgrade guide](upgrade/README.md).
- Something that is to go is deprecated first: it works and warns for at least one minor release, and goes at 2.0 at the earliest.
- The release before runs on the newer schema, so you can go back one release without touching the database.
- Fixes go into the newest minor release.

## Not promised

- A module with `@moduledoc false`, or a function without documentation.
- The HTML and CSS of the pages, and texts, log lines and error messages.
- Test support: `SamenCore.*`, fixtures, and the seams the framework's own tests use.
- Files a generator wrote into your app. They are yours; a later generator may write them differently.
- The lowest version of Elixir, Erlang or Postgres. A minor release may raise it, and its notes say so.

## The list

Each package has one, `priv/samen/public_surface.txt`, written by `mix samen.surface --write` from the compiled code. A line is a kind and
a name:

| Kind | Entry |
|---|---|
| `module` | a documented module |
| `function`, `macro` | a documented one, once for each number of arguments it can be called with |
| `callback`, `callback!` | of a documented behaviour. With `!`, an implementation must have it |
| `task`, `flag` | a Mix task, and an option its documentation names |
| `config` | an application and a key. `<app>` is your own application |
| `dsl` | an extension, and the path to a section, an entity or an option (with `:`) |
| `table`, `column` | of the framework's tables. A suite's have the names of a new app; an app that adopted its tables keeps its own |
| `suite`, `abbrev` | a suite, and the owner of a name |

**The list is open until 1.0**, and its first line says so. It is written again when a larger change is done, and a difference in between
is no error. The release of 1.0 freezes it (`mix samen.surface --freeze`, which only takes a version from 1.0.0 on). From then on the test
suite of each package refuses

- an entry that is gone, and
- a new callback that an implementation must have, in a behaviour that is listed,

until the major version is higher. A new entry has to be written into the list, so that it is held from then on.

The list knows names, not behaviour. That a function still does what it did is for its tests.
