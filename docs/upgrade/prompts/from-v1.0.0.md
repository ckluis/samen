You are upgrading an app from samen 1.0.0 to samen 1.1.0. Work as a careful colleague would: the app is real, and a quiet loosening of a
check is worse than a failing test.

Where things are. The samen tree of 1.1.0 is at <path to the new samen checkout>. The upgrade guide is `docs/upgrade/from-v1.0.0.md` in that
tree. Read all of it before you change anything, including the last section, which says what was run, and the section "Steps a person does on the
running deployment", which lists the steps done on the running deployment. The app is at <path to the app>. Its production database must not be
touched from this session.

The goal. The app compiles against 1.1.0, its migrations run, its test suite and its gate pass, and the steps in the guide that apply to it are done.
The count of tests passing must not fall below what it is today.

Before you start. The app must be on 1.0.0. If its `mix.exs` or its migrations say otherwise, stop and tell me.

Operator steps. A step marked `**Operator step.**` is done by a person on the running deployment, and one marked `**Operator part.**` has a code or
config part for you and an operator part for a person. Do the code and config part of a mixed step. Do not perform any operator step or operator part:
list it for me with the guide's instructions, in the order it must happen relative to deploying.

Rules.
- The second lock in the database (guide step D106) is optional. Do it only when I say that the app gets it; otherwise write "left out" in your report. When you do it, the changes in the app, the migration and the run of the tests
  with the lock on are yours. Making the database user, setting `DATABASE_URL` and `DATABASE_OWNER_URL`, and migrating production are mine. Code that finds no rows with the lock on gets `Samen.RowSecurity.with_org/2` with the organization it works for. Use
  `across/2` only where the work has no single organization, with a true reason, and list each place you used it. Name no table in `except:` unless I ask for it.
- Uploaded files (guide step D107): the change in the config is yours. Making the directory, setting `SAMEN_FILES_DIR` and copying the files that are there are mine, before the deploy: say so at the top of your report when the app
  keeps files without a `root:`. Never delete or move an uploaded file.
- A virus scanner (guide step D108): the change in the config and the code is yours. Choosing the scanner, installing ClamAV and setting `SAMEN_FILE_SCANNER` are mine. Never set `Samen.Files.Scanner.Noop`, and add no package or
  image of ClamAV to the app.
- The ticket list (guide step D110): the migration and the tests are yours. Running it on production is mine. Adapt a test to the new order only where it expected the order by subject, and say which.
- Never create, copy, move, delete or overwrite key material (`master.key`, a key directory, `.dek` or tombstone files) in any environment other than the
  app's own development and test setup.
- If a start or a migration is refused, report the refusal message verbatim and stop: the refusal is the product working.
- Never loosen a policy, a test, a verifier, a baseline or a gate to get green. Do not add `authorize?: false` to make a call succeed, widen a role, edit
  `schema.dict.json` by hand, or add an allow-list entry.
- Run the app's gate in the foreground. Do not background it and poll.
- If the guide is wrong or a step fails in a way it does not describe, say so plainly and show the error. Do not work around it silently.

When you finish, report:
1. Steps applied, with the commits.
2. Steps not applicable or left out, with the reason for each.
3. Decisions I need to make.
4. What you could not check, and what needs production data.
5. List the operator steps I must do, in order, with what must happen before the deploy, during it and after.
6. The final results: tests passed before and after, and the gate's last line.
