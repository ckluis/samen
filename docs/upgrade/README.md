# Upgrading an app built on samen

How upgrading works today, stated plainly.

- Samen is not published on Hex. An app depends on `samen_core` and `samen_web` by path (`{:samen_core, path: "../samen_core"}`) or, from
  the first release with a tag (`v0.9.0-rc.1`) on, by its git tag (step D86 of the guide). Upgrading means moving that dependency to a
  newer tree of this repository and then bringing your app up to what that tree expects.
- All packages of a release have one version number. The database schema has a version of its own; the notes of a release in
  `CHANGELOG.md` name it, and the versions of Ash, AshPostgres, Spark, Ecto and Oban the release is tested with.
- There is no automated migrator. Nothing rewrites your config, your code, your migrations or your data.
- A generated app is a copy of the generator's templates. A template change reaches your app only if you apply it by hand or
  compare your app with a freshly generated one.
- The path is a guide per starting version plus a prompt you can give to an AI coding agent. The guide lists every step in
  order, with how to find the affected code and what you see if you skip it. The prompt tells the agent how to work through
  the guide and when to stop and ask you.
- Samen has no version number after `v0.1.0` yet. The guide names the tag you start from and upgrades to the tree you point at.

What a release may change, from 1.0 on, is in [compatibility.md](../compatibility.md).

## Upgrade guides

| Starting version | Guide | Prompt for your AI agent |
|---|---|---|
| `v0.1.0` | [from-v0.1.0.md](from-v0.1.0.md) | [prompts/from-v0.1.0.md](prompts/from-v0.1.0.md) |

## How to use them

1. Read the guide's introduction and group A. Make a branch, get your tests green, and write down your counts.
2. Either follow the guide yourself, or paste the prompt into your AI agent with the path to the guide filled in.
3. Do the production data checks (group F) yourself or with the agent before you migrate real data. The guide lists, in its section
   "Steps a person does on the running deployment", the steps done on the running deployment (the key directory, the production
   environment, the production database); the prompt tells the agent to hand those back to you, in the order they happen relative to the deploy.
4. Finish with the verification in group G. Then rehearse the day of the upgrade on a copy (step D36 of the guide), and do it.

`scripts/upgrade_rehearsal.sh` follows the guide on two old apps of its own, with data in every table, and goes the way back too. It runs every night.

Every guide ends with a section that says what was run to test it and what could not be exercised. Read it: a step marked as
coming from the CHANGELOG alone has not been run end to end.
