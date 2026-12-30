# Upgrading an app built on samen

How upgrading works today, stated plainly.

- Samen is not published on Hex. An app depends on `samen_core` and `samen_web` by path (`{:samen_core, path: "../samen_core"}`) or, from
  `v0.9.0` on, by its git tag (step D86 of the guide). Upgrading means moving that dependency to a
  newer tree of this repository and then bringing your app up to what that tree expects.
- An app whose repository holds a copy of Samen that it changed merges the release into the copy, or moves its own code out of it and takes the release as it is. Step A3
  of the first guide has [both ways](from-v0.1.0.md#an-app-that-holds-a-changed-copy-of-samen), and `scripts/vendor_report` says what is yours.
- All packages of a release have one version number. The database schema has a version of its own; the notes of a release in
  `CHANGELOG.md` name it, and the versions of Ash, AshPostgres, Spark, Ecto and Oban the release is tested with.
- `mix samen.upgrade` says what an upgrade takes for your app, and writes two things when you add `--apply`: the tag in `mix.exs`, and the
  migration that calls the framework's schema at its new version. Nothing else rewrites your config, your code, your migrations or your
  data, and the command connects to no database.
- A generated app is a copy of the generator's templates. A template change reaches your app only if you apply it by hand or
  compare your app with a freshly generated one.
- The path is a guide per starting version plus a prompt you can give to an AI coding agent. The guide lists every step in
  order, with how to find the affected code and what you see if you skip it. The prompt tells the agent how to work through
  the guide and when to stop and ask you.
- The releases are `v0.1.0`, `v0.9.0` and `v1.0.0`. A guide names the release it starts from and the one it ends at. 1.0.0 comes after 0.9.0 has run on
  your deployment: its migration refuses a database that holds work only 0.9.0 can finish.

What a release may change, from 1.0 on, is in [compatibility.md](../compatibility.md).

## The command

From `v0.9.0` on an app has `mix samen.upgrade`:

| When | Command | What you get |
|---|---|---|
| before the new release is there | `mix samen.upgrade --to v1.0.0` | what changes in `mix.exs`, and the release that comes first when there is one between |
| the same, to do it | `mix samen.upgrade --to v1.0.0 --apply` | the tag is written; then you run `mix deps.get` |
| with the new release | `mix samen.upgrade --from v0.9.0` | the steps of the guide for this app, those a person does on the running deployment, the prefixes the framework has too, and the missing migrations |
| the same, to do it | `mix samen.upgrade --from v0.9.0 --apply` | the missing migrations are written |

An app built on `v0.1.0` does not have the command. Run it in `samen_core` of a checkout of `v0.9.0`, on the app's directory:
`mix samen.upgrade --from v0.1.0 --app <path to the app>`. It reads files only. A checkout of 1.0.0 answers that 0.9.0 comes first.

An app older than 0.9.0 takes 0.9.0 first, is deployed on it, and then takes 1.0.0: 0.9.0 has the commands that convert what the database
holds, and 1.0.0 has not. Step A1 of [from-v0.9.0.md](from-v0.9.0.md) says what has to be finished before.

The command finds the steps by the `applies:` line of each step in the guide. It looks for what a step is about, not for whether you did
the step, so a step stays on the list after it is done. It finds a missing migration by the version; whether a database has all it needs is what
`mix samen.schema.status` says. `--apply` refuses while the app has changes that are not committed.

## Upgrade guides

| Starting version | Guide | Prompt for your AI agent |
|---|---|---|
| `v0.1.0` | [from-v0.1.0.md](from-v0.1.0.md), to 0.9.0 | [prompts/from-v0.1.0.md](prompts/from-v0.1.0.md) |
| `v0.9.0` | [from-v0.9.0.md](from-v0.9.0.md), to 1.0.0 | [prompts/from-v0.9.0.md](prompts/from-v0.9.0.md) |
| `v1.0.0` | [from-v1.0.0.md](from-v1.0.0.md), to the next release, which is not out yet | [prompts/from-v1.0.0.md](prompts/from-v1.0.0.md) |

## How to use them

1. List the steps for your app with `mix samen.upgrade` (above). Read the guide's introduction and group A. Make a branch, get your tests green, and write down your counts.
2. Either follow the guide yourself, or paste the prompt into your AI agent with the path to the guide filled in.
3. Do the production data checks (group F) yourself or with the agent before you migrate real data. The guide lists, in its section
   "Steps a person does on the running deployment", the steps done on the running deployment (the key directory, the production
   environment, the production database); the prompt tells the agent to hand those back to you, in the order they happen relative to the deploy.
4. Finish with the verification in group G. Then rehearse the day of the upgrade on a copy (step D36 of the first guide), and do it.

`scripts/upgrade_rehearsal.sh` follows the first guide on two old apps of its own, with data in every table, and goes the way back too; the second app then goes on
from 0.9.0 to 1.0.0 by the second guide. It runs every night.

Every guide ends with a section that says what was run to test it and what could not be exercised. Read it: a step marked as
coming from the CHANGELOG alone has not been run end to end.
