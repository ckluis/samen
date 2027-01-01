# Outward-claim sweep

**What this is.** [`docs/claim-evidence.md`](claim-evidence.md) maps each internal guarantee to a proof. This page does the same for
what a stranger reads before the code: the landing page ([`index.html`](../index.html)), the [`README`](../README.md),
[`SECURITY.md`](../SECURITY.md) and [`compliance-story.md`](compliance-story.md).

**The rule.** Every claim there names evidence that a reader can open: a test, a verifier, a probe, a sabotage or an ADR. A claim
that is stale or says too much is corrected. Evidence is never made up for it.

> **A dated record.** This is the sweep of 2026-12-29, on the tree that becomes 1.0.0. The sweep before it, of 2026-08-17, is in the
> history of this file.

---

## 1. Result

- **Certification, audit, production use: no claim found.** Every place that names SOC 2 or GDPR says what Samen is not, or which
  control supports the work. The landing page says "No production customers" and "There are no certifications" in its section
  "What it doesn’t do yet".
- **Corrected: 15 places**, 5 in the README and 10 in `compliance-story.md` (section 2).
- **Left: 5 points** (section 6). Three are sentences of the landing page that change with the release of 1.0.0.
- **Evidence:** every path that the README, `SECURITY.md` and `compliance-story.md` name in code marks with its folder exists.

---

## 2. Corrected

| Surface | As found | What holds | Now |
|---|---|---|---|
| README, honest scope | `STRIPE_TEST_KEY` is a live lane | no code reads that setting | the mail adapters have live lanes; Stripe is tried in its test mode, in your own app ([real-accounts.md](runbooks/real-accounts.md), section 6) |
| README, Stripe row | the suites pass "with the adapter packages deleted" | that was a check of one phase and is no step of CI | neither `samen_core` nor `samen_web` depends on an adapter package (`billing_vendor_free_test.exs`) |
| README, sabotage harness | breaks the tree "hundreds of times" | one time for each of 4,290 patches | "thousands of times" |
| README, double sweep | the first step of `ci.sh` | the second, after the toolchain check (`ci/steps.conf`) | says so |
| README, double sweep | "~6s" | 129 seconds, measured beside two other runs | "about two minutes" |
| compliance-story, encryption | the AWS KMS adapter is a skeleton | `samen_kms_aws` is built and tested against a stand-in | says so, and that it was not run against AWS |
| compliance-story, section 6 | all adapters are stubs | SMTP and S3 are skeletons; six adapter packages are built | says which, and that none was tried with a real account |
| compliance-story, erasure | `reports/T5.4.md` | the file is `driftwood/reports/T5.4.md` | full path |
| compliance-story, access | a person asks the organisation, not the app | right for a record; an account is deleted by its owner (`samen_web/test/samen/web/account_delete_test.exs`) | says both |
| compliance-story, 6 rows | verdict files that are not in the repository | the tests are | `ai_prompt_masking_test.exs`, `agent_tools_test.exs`, `agent_write_test.exs`, `backup_verification_test.exs`, `oban_multinode_test.exs`, `audit_chain_test.exs` |

---

## 3. Landing page

| Claim | Evidence | Status |
|---|---|---|
| 4,200+ sabotages; the named test has to fail, the code is restored byte for byte; a pull request replays the ones it touches, all run nightly | 4,290 files in `scripts/sabotages/`; `scripts/sabotage.sh`; `.github/workflows/nightly.yml` | SUPPORTED |
| 1,200+ test files, 41 verifiers, 65 decision records | 1,289 files `*_test.exs`; 41 tasks `samen.verify.*`; 65 files `docs/adr/ADR-*.md` | SUPPORTED |
| 17,000+ automatic code changes across 950+ targets; 5,300+ lines in the freight app, 150,000+ of framework; 24 tables with personal or secret fields | read from the repository by `site/landing/build.py`; the CI step `landing` fails when the page is out of date | SUPPORTED |
| All 19 checks of a new app pass before you change a line | `samen_core/priv/gen_app_flagship_probe.exs`; `scripts/counts` reads the number from the generator | SUPPORTED |
| Your staff see `••••` until the customer says yes | `samen_core/test/{masked_render,impersonation_masking,reveal_grants}_test.exs`; `samen_web/test/samen/web/operator_records_masking_test.exs` | SUPPORTED |
| Support opens the customer's screens read-only | `samen_web/test/samen/web/tenant_actor_operator_read_only_test.exs` | SUPPORTED |
| You can't approve your own request; the database would block it too | sabotage 187; `samen_core/test/reveal_grant_db_check_test.exs` | SUPPORTED |
| The audit log is hash-chained, and the database refuses edits and deletes | `samen_core/test/audit_chain_test.exs` | SUPPORTED |
| A replay stores a pointer for a protected field, and a type and a length for what was typed; each viewer sees it with their own rights | `samen_core/test/replay/{sanitizer,player}_test.exs`; `samen_web/test/samen/web/replay_player_test.exs`; claim-evidence §P | SUPPORTED |
| Deleting a person destroys one key, and no copy can be read; a backup that holds the key keeps it until its retention has passed | `samen_core/test/{shred_key_material,post_shred_oracle}_test.exs`; `driftwood/test/crypto_shred_gameday_test.exs`; `docs/runbooks/backup-cadence.md` | SUPPORTED, with its exception named |
| An agent reads masked records and asks a person for each write; eight turns and twelve tool calls; an unanswered proposal expires | `samen_core/test/ai/{agent_tools,agent_write,agent_loop}_test.exs`; the defaults in `samen_core/lib/samen/ai/agent.ex` | SUPPORTED |
| AI answers are scored from a recording, without a key | `samen_core/test/ai/{eval,eval_dataset,eval_task}_test.exs` | SUPPORTED |
| A key can ask what it may do at `/api/help`; its reads are MCP tools, with personal fields always masked | `demo/test/{api_help,mcp_parity,mcp_masking}_test.exs` | SUPPORTED |
| In the next release: uploads work and you choose the scanner; a second lock in the database, off by default; lists keep their place in the address; nothing under the GPL (added 2027-01-01) | `samen_web/test/samen/web/list_address_test.exs`, `list_counts_test.exs`; `*/test/row_security_test.exs`, with the measurement in `docs/guides/row-security.md`; the CI step for licences; `CHANGELOG.md`, Unreleased | SUPPORTED |
| A new app ships `AGENTS.md`; a check fails a table or field that doesn't say what it means | `samen_core/test/gen_app_test.exs`; `mix samen.verify.catalog_meaning` | SUPPORTED |
| Two old apps with data follow the upgrade guide every night, and go back | the steps `upgrade_rehearsal_first` and its second leg in `ci/steps.conf`; `scripts/upgrade_rehearsal.sh` | SUPPORTED |
| 954 ms for the slowest page with 200,000 contacts | one measurement on 26 December 2026, dated on the page; `scripts/scale_report.sh` repeats it | SUPPORTED as dated; not measured again here |
| One app instance per database; an instance refuses to join a cluster | `samen_core/test/{single_node,single_node_lease}_test.exs`; ADR-054 | SUPPORTED |
| AWS KMS is untried on AWS; uploads wait for a virus scanner; free text in other fields is stored as written; a reveal opens the whole record for fifteen minutes | `samen_kms_aws/README.md`; `samen_core/test/files_scanner_test.exs`; the README's "Free text"; `samen_core/lib/samen/reveal/grants.ex` | SUPPORTED: limits, stated as such |

---

## 4. README

| Claim | Evidence | Status |
|---|---|---|
| Masked by default; a second person approves a reveal, for a limited time, in a log the tenant reads; cross-tenant views hold no personal data | `samen_core/test/{vault,masked_render,reveal_grants,reveal_auto_revoke,aggregate_mutual_exclusion}_test.exs`; `samen.verify.no_pii_columns` | SUPPORTED |
| The table of claims | each row names its tests; each of those files exists | SUPPORTED |
| The kernel names no payment vendor | no file in `samen_core/lib` has the word; `samen_core/test/billing_vendor_free_test.exs` | SUPPORTED (corrected proof) |
| Everything runs without a key; no host here wires a live provider | the config of the three apps; `samen_stripe/README.md` | SUPPORTED |
| The agent loop is built; no shipped screen or trigger starts a run | the only callers of `Samen.AI.Agent.run` in `lib` are the test kit and the evaluation of recorded answers | SUPPORTED |
| The first mutation run killed 42 of 61 and closed six holes | ADR-049, section 7 | SUPPORTED, history |
| Pawchart adds about 3,900 lines | 3,903 lines in `pawchart/lib` | SUPPORTED |
| What an app builds on keeps working within 1.x | [compatibility.md](compatibility.md); the frozen list of each package, checked by its tests | SUPPORTED from the tag of 1.0.0 on |
| Neon, AWS KMS, S3 Object Lock, ClickPipes, live Stripe keys, Fly.io and a real model were never run here | [real-accounts.md](runbooks/real-accounts.md); the table in the changelog | SUPPORTED: a limit, stated as such |

---

## 5. SECURITY.md and compliance-story.md

| Surface | Claim | Evidence | Status |
|---|---|---|---|
| SECURITY.md | No production deployment; the newest minor release and `main` get fixes | [compatibility.md](compatibility.md) says the same | SUPPORTED |
| SECURITY.md | SMTP, S3 storage and the S3 anchor are skeletons; an adapter that is not set up says so | `samen_core/test/files_storage_test.exs`; the conformance test of each mail adapter | SUPPORTED |
| SECURITY.md | Sign-up, sign-in, sessions, invitations, second factor and OIDC are in a generated app | `samen_web/test/samen/web/auth/`; the flagship probe | SUPPORTED |
| compliance-story | Rows of "Day one" | each names a mechanism and a test or verifier | SUPPORTED (5 proofs corrected) |
| compliance-story | An erasure reaches every tier; a restore needs `kms.after_restore` | `samen.verify.erasure_completeness`; `samen_core/test/kms_after_restore_test.exs` | SUPPORTED, with its limits named |
| compliance-story | Jobs run once on two nodes, and a revocation survives the loss of one | `samen_core/test/multinode/oban_multinode_test.exs`, the CI step `multinode` | SUPPORTED |
| compliance-story | A backup is restored and compared | `samen_core/test/backup_verification_test.exs`; sabotages 285, 5380, 5384, 5385 | SUPPORTED on a local database |
| compliance-story | What stays with the operator | makes no claim for Samen | SUPPORTED |

---

## 6. Left, and why

- **"Version 0.9, not yet 1.0"** on the landing page, with "Until 1.0, names and functions can still change", is true until the tag
  exists. It changes with the release.
- **"`v0.9.0` is the first one an app can take"** and the example `mix samen.upgrade --from v0.1.0` change with it: an app of
  `v0.1.0` takes 0.9.0 first.
- **"Only met fakes and recorded traffic"**, about payments: the answers in the tests of `samen_stripe` are written by hand, after
  Stripe's documentation. No traffic was recorded. The sentence is corrected with the other two.
- **`docs/claim-evidence.md`, section K,** names `STRIPE_TEST_KEY` too. It is the record of an earlier phase and stays as written.
- **No real account was used.** Postmark, SES, Resend, Stripe, AWS, Neon, Fly.io and Anthropic are tested up to the request, or
  against a stand-in. The changelog of 1.0.0 lists each with the way to try it.

---

## 7. Method

- Each of the four surfaces was read whole, the landing page as the text a browser shows.
- Words of certification were searched without regard to case (`soc 2`, `gdpr`, `complian`, `certif`, `audit-proof`, `hipaa`,
  `iso 27001`, `production-ready`, `battle-tested`, `bank-grade`, `guaranteed`), and each hit was read where it stands.
- Counts: `ls scripts/sabotages/*.patch`, `git ls-files | grep _test.exs`, `ls samen_core/lib/mix/tasks/samen.verify.*.ex`,
  `ls docs/adr/ADR-*.md`. The other numbers of the README and the landing page are generated, and `scripts/counts --check --docs`
  and the step `landing` compare them.
- A test named here was looked up and exists. Whether it passes is what the checks of the pull request say, not this page.

*Beside this page: [`claim-evidence.md`](claim-evidence.md), the internal ledger · [`compliance-story.md`](compliance-story.md), GDPR
and SOC 2 · [`SECURITY.md`](../SECURITY.md).*
