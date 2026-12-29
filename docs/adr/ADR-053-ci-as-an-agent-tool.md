# ADR-053 — CI as a tool agents can afford: one driver, three modes, budgeted and resumable, cached by content, mirrored in GitHub Actions

- **Status:** **ACCEPTED (2026-10-10); all four phases (P1-P4) BUILT (2026-10-12).** The operator delegated the design in full ("I'll let you
  drive this one completely"), with the goal: quality maximal for building a real B2B SaaS on
  Samen, with as little pain as needed — but not less than needed.
- **Date:** 2026-10-10
- **Build status:** **P1 BUILT** on `feat/adr-053-ci-modes` (2026-10-10): `ci/steps.conf` +
  `scripts/ci` (quick / fast / pr / full, budget + resume, content cache, digests, FLAKY, locks,
  `_ci/last.json`), `./ci.sh` + `./ci-fast.sh` as wrappers; red paths C1–C6, C9 in
  `scripts/ci_test.sh` with sabotages 496–512 (506–512 from the adversarial gate, §2.9 G1–G10);
  measured timings §1.1, as-built §2.9. **P2 BUILT** on `feat/adr-053-p2-actions` (PR #88):
  `.github/workflows/pr.yml` + `nightly.yml` + the `ci-job` composite action, the manifest-derived
  job matrix, `scripts/ci actions plan|verify|summary`, `--slice` / `--require-base` /
  `--only-steps`; red paths A1–A3 with sabotages 514–522; proven green on GitHub (§2.9 "Actions").
  **P3 BUILT** on `feat/adr-053-p3-sabotage-tooling`: `scripts/sabotage new` / `reanchor`, the N-lane
  corpus (`sabotage.sh --shard`, per-lane test DBs), `scripts/counts` (+ a `counts` step in quick/pr/full),
  the shard-estimate fix; red paths C7, C8, C10 (+ EST, SABNEW) in `scripts/ci_test.sh` with sabotages 531–549,
  all made with `sabotage new` (§2.9 P3); the adversarial gate added 550–553 (§2.9 "Gate (P3)").
  **P4 BUILT** on `feat/adr-053-p4-docs`: `docs/ci.md` (the one reference), CLAUDE.md's two CI sections cut from 104 to 37
  lines around the three modes, `scripts/docs_check` (a `docs_check` step of quick/pr/full), red path DOCS with sabotages
  554–560 (+ 561–563 from its gate), measured before/after numbers for a typical round (§2.9 P4).

---

## 1. Context — what an agent round actually cost (observed during ADR-052, #82–#85)

The gates are right; the *tooling around them* taxes every round:

| Pain | Evidence |
|---|---|
| `./ci.sh` outlives a 600 s tool call | Every builder/gate re-ran it as hand-derived line-range segments with "header lines 1–33 prepended". Ranges drifted as the script changed; one segmenting mistake = a step silently skipped. |
| Full sabotage corpus takes hours, serially | Final ADR-052 gate: 12 hand-sized `--range` chunks, two outlived their timeout and were backgrounded by the harness. ~4 h wall-clock. |
| Re-anchoring is manual | 112, 164, 302, 421–423, 441–446, 453, 457, 460 re-anchored by hand across four PRs. |
| Logs, not verdicts | Agents read thousands of lines to find one failing test; reports quote "final lines" copied by hand. |
| No memory between runs | A docs-only fix re-runs every suite. Nothing knows what already passed on this exact tree. |
| Counts drift | CLAUDE.md said 397 sabotages / 8 modules / 61 mutants long after both moved. |
| No remote CI | `.github/workflows/` does not exist. The repo is PUBLIC (free Actions minutes); every PR is verified only by the agent that wrote it. |
| Mode confusion | `ci-fast.sh` vs `ci.sh` vs `SAMEN_SABOTAGE=1` vs `SAMEN_MUTATION=1` vs `--changed` — the right combination for "am I done with this round?" vs "is this PR mergeable?" lives in prose. |

Machine: 10 cores, 16 GB. Tooling available everywhere we run: bash, git, jq, python3 (stdlib).

### 1.1 Measured: what every step of today's gate costs (P1 step 0, 2026-10-10)

Every step of the pre-ADR-053 `ci.sh` + `ci-fast.sh`, run ONE AT A TIME (`scripts/ci pr -j 1
--no-cache`, same commands, resumed across three tool calls each) on this branch. *Cold-ish* = the
first run after switching to the branch with `_build`/PLTs as the previous session left them (a
from-scratch `_build` adds compile time not measured here); *warm* = the immediate re-run. The
spread between the two is mostly machine noise (driftwood 92 → 140 s), not caching. Seconds:

| Step | cold-ish | warm | | Step | cold-ish | warm |
|---|---:|---:|---|---|---:|---:|
| gen_flagship_probe | 164.8 | 169.8 | | samen_web gate | 57.5 | 89.2 |
| driftwood gate | 92.4 | 139.8 | | demo gate | 63.6 | 35.4 |
| sabotage `--changed` (10 patches, new in `pr`) | 118.9 | 115.3 | | pawchart gate | 28.3 | 40.9 |
| gen_post_probe | 99.1 | 95.8 | | mutation_selection_test | 37.5 | 35.7 |
| gen_deploy_probe | 92.5 | 76.7 | | sabotage_selection_test | 35.1 | 32.2 |
| samen_core suite | 90.0 | 87.5 | | ci_selftest (new) | 35.8 | 35.9 |
| dialyzer, 10 projects (sum) | 85.5 | 72.6 | | spikes, 7 (sum) | 22.2 | 14.1 |
| adapters, 5 (sum) | 26.4 | 15.1 | | preflight: toolchain, double sweep + test, apply-check, lanes test, mutation lint (sum) | 20.9 | 21.2 |
| AI tier + 3 verifiers (sum) | 7.6 | 6.1 | | gen_agent_probe | 8.2 | 5.4 |

- **Serial sum, all 46 `pr` steps:** 1086 s cold-ish / 1089 s warm (≈ 18 min).
- **Old `./ci.sh`, as it ran:** a sequential prefix of 632–690 s, then the four app gates
  concurrently (92–140 s each alone, slower together) — ≈ 13 min. It could never fit one 600 s
  tool call; every agent hand-segmented it.
- **Old `./ci-fast.sh`:** 174–195 s serial — fits.
- **Planning overhead** of the driver itself: toolchain probe ~0.9 s; `sabotage.sh --changed
  --list` 15 s and `mutate.sh --changed --list` 20 s (cached by content since — §2.9).

These numbers seed `est_s` in `ci/steps.conf` (`ceil(1.15 × max)`); the scheduler then plans with
`max(est_s, last observed)` from `_ci/timings.json`.

## 2. Decision

### 2.1 One step manifest

`ci/steps.tsv` (or equivalent single source) declares every CI step: `id`, `cmd`, `cwd`,
`inputs` (path globs whose content decides whether the step must re-run), `modes`
(`quick`/`pr`/`full`), `serial` (touches shared state, e.g. the abbrev registry or gen probes),
`db` (needs an isolated database), `est_s` (seeded from measured timings). `ci.sh` and
`ci-fast.sh` become thin wrappers over the driver and keep their exact `==> … PASSED` markers and
final lines, so every doc, test and habit that names them keeps working.

### 2.2 One driver, three modes — `scripts/ci`

| Mode | Purpose | Runs | Target wall-clock (warm) |
|---|---|---|---|
| `quick` | inside a round: "did I break anything near what I touched?" | diff-aware: affected apps only (dependency graph: `samen_core` → everything; `samen_web` → web + verticals; one vertical → itself; docs → doc tests; `index.html` → landing checks), `--warnings-as-errors` compile, their tests, `sabotage --changed`, apply-check, lints, counts check | ≤ 3 min |
| `pr` | before a PR: "is this mergeable?" | everything `ci.sh` runs today + `sabotage --changed origin/main` + `mutate --changed origin/main` | ≤ 15 min, resumable |
| `full` | nightly / milestone | `pr` + the whole sabotage corpus + the whole mutation watch-list + opt-in tiers (multinode) | parallel/sharded; ≤ 1 h locally, ≤ 30 min in Actions |

`quick` is honest about what it skipped: its final line names the mode and says
`NOT PR-READY — run: scripts/ci pr`. Only `pr` prints the PR-ready verdict.

### 2.3 Budgeted, resumable, never segmented by hand

`scripts/ci <mode> [--budget 540]` runs steps until the next one would exceed the budget, writes
`_ci/state.json` (mode, base, tree hash, per-step result), and exits with
`CI(pr): INCOMPLETE 9/23 — continue: scripts/ci resume`. `resume` continues where it stopped.
A long single step (the corpus) is itself chunked by the same budget. No agent ever computes a
line range or waits on a background job again.

### 2.4 Content-addressed step cache

Each step's key = hash of its declared `inputs` (tracked + untracked-not-ignored content) +
toolchain versions + the step's own definition. A step that PASSED under the same key is reported
`CACHED PASS` and skipped. A docs-only fix re-runs the doc tests, not samen_core. Failures are
never cached. `--no-cache` exists; `pr` mode in Actions always runs cold.

### 2.5 Verdicts, not logs

One line per step (`PASS samen_core 212.4s`, `CACHED driftwood`, `FAIL demo 48.1s`). On failure:
an extracted digest — failing test names with `file:line`, the assertion's first lines, the
sabotage that failed to flip, the dialyzer warning — plus the full log path. Machine-readable
`_ci/last.json`. A failed test is re-run once in isolation and labelled `FAIL` or
`FLAKY (passed on rerun)` — **a flaky test still fails the run** (classification, never a pass).

### 2.6 Parallelism

DB-isolated steps run concurrently up to `-j` (default: cores/2); `serial` steps run alone, in
manifest order. The sabotage corpus runs in N lanes (generalising `sabotage-lanes.sh` from 2 to N
worktrees with warm `_build`), keeping per-patch semantics and total accounting.

### 2.7 Sabotage + mutation ergonomics

- `scripts/sabotage new` — turn a working-tree edit into a headered patch (APP / TEST_FILES /
  MUST_FAIL), next number, apply-check, prove it flips.
- `scripts/sabotage reanchor <n…>` — 3-way re-apply a patch that stopped applying onto the current
  tree, prove the NAMED tests still fail under it and pass without it, rewrite it; refuses (and
  says why) when the semantics can't be preserved mechanically.
- Counts (sabotages, watch-list modules/mutants, corpus targets) are generated into CLAUDE.md
  between markers by `scripts/counts`; `quick` fails on drift.

### 2.8 GitHub Actions mirrors the modes

- `pr.yml` on every PR: jobs per manifest group (Postgres + pgvector service container), deps /
  `_build` / PLT caches keyed by `mix.lock` + toolchain, each job runs `scripts/ci pr --only <group>`
  so local and remote can never disagree on what a step is.
- `nightly.yml`: `full`, with the sabotage corpus and mutation watch-list **sharded across a
  matrix** (the harness already has `--shard`/ranges), results summarised in the job summary.
- Branch protection (required checks) is the operator's call; this ADR only makes it possible.

### 2.9 As built (P1) — deviations, manifest format, dependency graph

**Manifest** — `ci/steps.conf`, not a TSV: python3's stdlib `configparser` (interpolation off), one
`[step id]` stanza per step, continuation lines for multi-line commands and markers. A step is
`cmd`, `cwd`, `modes`, `inputs`, `reads`, `always`, `serial`, `locks`, `est_s`, `group`,
`marker`/`marker_if`/`skip_marker`, `echo_log`, `exunit_dir`, `superseded_by`, and for long
loops `shard_list`/`shard_kind`/`shard_item`/`shard_total`/`shard_each_s`/`shard_target_s`/
`shard_check`/`unsharded_cmd`. `shard_list` prints the lister's raw output; `shard_total` (required)
is the lister's own count and must match exactly once, and for `ranges` the `shard_item` matches
must number exactly that — a drifted listing format FAILS instead of reading as "0 selected — PASS".
Unknown keys are an error (a typo can never become "no inputs"). A TSV row would have been ten
columns with 300-character cells; nobody could review one in a diff. `scripts/ci list [mode]`,
`scripts/ci explain <step>` (expanded inputs, current key, cache hit, why quick would select it).

**Dependency graph** — `[app]` stanzas, verified against every `mix.exs` path dep:

| App | path-deps on | A change here selects (quick) |
|---|---|---|
| samen_core | — | everything below + the samen_core lane (suite, AI tier, verifiers, doc tests) |
| samen_web | samen_core | samen_web, driftwood, pawchart, gen probes |
| demo | samen_core | demo (demo does NOT depend on samen_web) |
| driftwood · pawchart | samen_core, samen_web | itself |
| samen_stripe · postmark · ses · resend · anthropic | samen_core | itself |
| spikes/sNN | — | itself |
| docs/, *.md | — | `doc_tests` (quick-only: doc_commands + doc_recipes) |
| index.html | — | only the whole-tree steps (double sweep, apply-check); there is no landing check to select |

`app:X` expands to X's directory plus every TRANSITIVE dep's directory minus that dep's `test/`
(deps compile `lib` only; no dependant reads a framework test file — checked). Selection and the
cache key both use it, so they cannot disagree.

**Deviations from §2.1–§2.6, and why**

1. **`inputs` vs `reads`.** The samen_core suite is not self-contained — doc tests read `docs/`,
   the anti-bypass probes and tree-wide verifiers scan every app, meta tests glob `*/test/**` — so
   its cache key is the whole tree (`reads = **`) while quick still selects it only for samen_core
   changes. Consequence: in `pr`, a docs-only change re-runs the kernel suite (§2.4 promised it
   would not); `quick` gives that promise via `doc_tests`. Narrowing samen_core's reads file by
   file is follow-up work.
2. **Order.** Serial steps are barriers, so they now form a TAIL after the parallel batch (gen
   probes, sabotage/mutation self-tests, `--changed` replays) instead of sitting mid-script;
   `ci.sh`'s markers are the same set (EQUIV test) in a different order.
3. **Dialyzer** is ten per-project steps (one `dialyzer` lock — one at a time, 2–3 GB each), so a
   vertical-only change re-checks one PLT, not ten. `ci/legacy_steps.tsv` + EQUIV prove the ten
   together are exactly `dialyzer_gate.sh`'s default list.
4. **Locks.** Every step with a non-root `cwd` holds `dir:<cwd>` (one mix process per project —
   no `_build`/`deps` race; the samen_core lane runs in sequence), plus `db:<name>` per database.
   Verified isolated: spikes s02–s06, samen_core_test, samen_web_test, demo_test (+
   samen_pitr_drill), driftwood_test (+ two PITR drill DBs), pawchart_test; adapters use none.
5. **Long loops.** Under a budget, `sabotage --changed` / the corpus shard by patch-number range
   (~300 s chunks, never splitting a number — 25 and 35 are duplicated), the mutation steps by
   `--shard i/n`; each sub-step's `PROCESSED` / `mutants run` must equal its chunk or it FAILS.
   Unbudgeted (`./ci.sh`, `--budget 0`) they run the EXACT legacy command (`sabotage-lanes.sh` on
   a clean tree, else the serial harness; `mutate.sh` unfiltered). `mutate.sh` refuses an
   OBSOLETE ledger exemption on an unfiltered run AND on a `--shard`-only run (a shard scores
   each mutant against the same owning tests, so the n shards reproduce the unfiltered check
   exactly; `mutation_selection_test.sh` 12b) — a sharded watch-list skips nothing.
6. **Toolchain** is the first manifest step (serial; keyed by the elixir/OTP/psql fingerprint).
7. **Output.** The wrappers print one verdict line per step + the legacy markers, and on failure a
   digest + `_ci/logs/<step>.log` instead of streaming every suite. The double sweep's
   no-origin/main banner lines are echoed (prefixed `##`) on every run.
8. **FLAKY rerun** = `mix test <file:line>…` once in the step's `exunit_dir`; a failure with no
   `file:line` (setup_all), or > 25 of them, is not re-run and stays FAIL.
9. **`fast`** is a fourth mode (`./ci-fast.sh`'s subset); like `quick` it is never PR-ready. Its
   coverage guard now derives the covered set from the manifest (`scripts/ci list fast --apps`).
10. **Root-script guards need an ExUnit owner.** `sabotage.sh` proves a guard by NAMED `mix test`
    failures in an APP, so `samen_core/test/meta/ci_driver_guard_test.exs` names each
    `scripts/ci_test.sh` case (APP `samen_core`); sabotages 496–512 flip them.
11. **Listing cache.** A sharded step's item list is cached under its parent's content key
    (fully warm `pr`: 30.5 s → 0.5 s).
12. **Environment.** `SAMEN_SABOTAGE`/`SAMEN_MUTATION`/`SAMEN_MULTINODE` select steps (`--also`)
    and are stripped from every step's environment (the multinode step sets its own), so
    `SAMEN_MULTINODE=1 ./ci.sh` runs the same samen_core suite as `./ci.sh` — the multinode file
    runs once, in its own step, not twice. Every other behaviour-changing variable (`SAMEN_*`
    except the driver's `SAMEN_CI_*` seams, `MIX_*`, `ELIXIR_*`, `ERL_*`, `HEX_*`, `PG*`,
    `DATABASE_URL`, `DRILL_*`, `DRIFTWOOD_*`, `GEN_PROBE_*`, `LOG_LEVEL`) is part of every cache key.
13. **PR-READY is relative to a base.** With `origin/main` missing, `pr` still runs everything
    (the double sweep prints its NOT RUN banner; `./ci.sh` still ends ALL PASSED, as before) but
    its line says `NOT PR-READY: base origin/main is missing`; with `--base X` it says
    `PR-READY (vs X)`.

**Adversarial gate (2026-10-10) — defects found in the P1 build and fixed before merge.** Each
has a red-path assertion in `scripts/ci_test.sh`; sabotages 506–512 flip them.

| # | Defect (repro) | Fix |
|---|---|---|
| G1 | **Over-caching: undeclared tree-wide reads.** samen_web's suite (`Authz.ReadScopeLint`, `Reads.Lint`) sweeps `demo/` `driftwood/` `pawchart/lib`; samen_stripe's `payment_method_test` scans `samen_web/lib`; the two selection self-tests read the real corpus / samen_core tests. An unscoped read added to `driftwood/lib` left `samen_web` CACHED → `pr` PR-READY over a red lint (`scripts/ci explain samen_web`: key unchanged). | `reads` declared on all four; EQUIV pins them (sabotage 511). |
| G2 | **A signalled step that exits 0 counted as PASS.** A step whose trap swallows the driver's SIGTERM (`trap … TERM` + exit 0; bash resumes after a TERM trap) was recorded PASS, cached, and kept as "earlier in this run" by `resume`. | Any step the driver signalled is INTERRUPTED whatever its exit code (506). |
| G3 | **Shard listing fail-open.** Items were scraped with a `sed` over `--list`; if that format drifted the scrape matched nothing and the step was a preset `PASS (nothing selected)`. | `shard_total`/`shard_item` cross-check (507). |
| G4 | **Environment leaked across cache keys.** A PASS earned under `SAMEN_UPDATE_GOLDEN=1`, `SAMEN_EMPTY_ASH_DOMAINS=1`, a stub `SAMEN_MUTATION_RUNNER`, `GEN_PROBE_GUARD_DISABLE_TRAP=1` or another `PGHOST` was reused without it. | Env fingerprint in the key; wrapper switches stripped (508). |
| G5 | **The wrappers printed ALL PASSED over a filtered run.** `./ci.sh --only demo` (args pass through) ran one step and ended `ROOT CI: ALL PASSED`; same for `./ci-fast.sh --only`, and `./ci.sh --base HEAD` moved the double sweep + `--changed` replays off origin/main. | Wrappers believe only a whole-mode, unfiltered verdict — for `./ci.sh` also base origin/main (509). |
| G6 | **Stale verdict after a driver error.** A run that died before writing a verdict (manifest error, crash) left the PREVIOUS run's `last.json` PASS in place for an agent to read; a crash also orphaned running steps (own sessions). | `last.json` = RUNNING once the lock is held, ERROR on any exception, children terminated (510). |
| G7 | **PR-READY without a base** (see 13); a cached `@base` step also lost the double sweep's NOT RUN banner on the second run in such a clone. | NOT PR-READY when the base is missing; an `@base` step is never cached without its base. |
| G8 | **Obsolete-ledger check skipped by a sharded watch-list** (deviation 5, as first built). | Enforced per shard in `mutate.sh`. |
| G9 | **A red on cached content went green on the next run.** Observed in this gate's own dogfood: `./ci-fast.sh --no-cache` failed samen_core (a pre-existing order-dependent test, `live_telemetry_test.exs:463`); the very next `./ci-fast.sh` reported samen_core CACHED from the earlier `pr` PASS of the same tree and printed ALL PASSED. | A FAIL/FLAKY evicts the cached PASS under its key (512). |
| G10 | **A shard sized on an optimistic estimate can outgrow a tool call.** `sabotage_changed` planned 16 patches × `shard_each_s` 15 s as one ~250 s sub-step; it ran 402–428 s (each ADR-053 guard patch replays ~25 s). A few more patches and one sub-step exceeds 600 s — the tool kills the invocation and every `resume` restarts the same un-finishable sub-step. | Chunks are sized on max(`shard_each_s`, the per-item rate observed on this machine, `_ci/timings.json` `<step>#per_item`), kept as a power-of-two bucket with hysteresis — chunk boundaries are in every sub-step's cache key, and a raw rate (26.8 s, then 28.1 s) re-chunked and re-ran a warm `pr`. |

**Measured, as built (this branch, `-j 5`)**

| Run | Result | Wall |
|---|---|---|
| `scripts/ci pr --no-cache` (cold) | INCOMPLETE 44/46 → `resume` → PASS 46/46 | 496 s + 159 s (2 calls) vs 1086 s serial |
| `scripts/ci pr` after a driver edit (`**`-keyed steps re-key) | PASS 46/46, 1 call | 355 s |
| `scripts/ci pr`, nothing changed | PASS 46/46 (45 CACHED + 1 empty shard) | 0.5 s |
| `scripts/ci quick --no-cache` (this branch: 11 of 46 selected, 24 SKIP) | PASS 11/11 — NOT PR-READY | 220 s (116 s of it the 10 new sabotages) |
| `scripts/ci quick`, cached | PASS 11/11 — NOT PR-READY | 2.4 s |
| `./ci-fast.sh --no-cache` | `CI-FAST: ALL PASSED` | 93 s |
| *gate, 7a7d3bf:* `scripts/ci pr --no-cache` → `resume` → `resume` | PASS 46/46 — PR-READY | 428 + 312 + 456 s (3 calls) |
| *gate, ec95c5e:* `./ci.sh --no-cache` (cold, unbudgeted) | `ROOT CI: ALL PASSED` (PASS 47/47) | 1359 s — of which `sabotage --changed` (17 ADR-053 patches, ~31 s each, 2 shards) ~520 s |
| *gate, ec95c5e:* `./ci-fast.sh --no-cache` | `CI-FAST: ALL PASSED` | 113 s |
| *gate, ec95c5e:* `scripts/ci pr` / `quick` / `./ci.sh`, nothing changed | PASS 47/47 PR-READY / PASS 14/14 NOT PR-READY / ALL PASSED | 0.5 s / 2.1 s / 0.4 s |

**Not in P1:** C7/C8/C10 and `sabotage new`/`reanchor`/`scripts/counts` (built in P3), Actions (P2), the
CLAUDE.md rewrite (P4 — P1 adds a pointer only). `full` mode's corpus and watch-list shards were
exercised by the fake-manifest tests and `--plan`, not end to end (hours; nightly/P2).

#### Actions (P2) — as built

**Design.** `.github/workflows/pr.yml` (on `pull_request` to main — never `pull_request_target`;
`permissions: contents: read`; concurrency per PR, cancel-in-progress) is `plan` → `ci` (matrix) →
`ci-pr`. `plan` runs `scripts/ci actions plan pr --json` — **the matrix is derived from the manifest**:
a step's job is its `group`, or `actions_job` when a group is too coarse (the four dialyzer jobs, one
job per app gate, `sabotage_changed`, `mutation_changed`, `gen_flagship`; the grouping since 2026-12-23 is in §8). Each `ci` job is the
composite action `.github/actions/ci-job`: pinned toolchain (`erlef/setup-beam` with
`version-file: .tool-versions`, strict, on `ubuntu-24.04` — OTP 29.1.1 / Elixir 1.20.4-otp-29 install
from builds.hex.pm there; first try), a `pgvector/pgvector:0.8.0-pg16` service container (the local
server is PG 16.13 + pgvector 0.8.0), `postgresql-client-16` for `pg_dump`/`createdb`, then
`scripts/ci pr --only-steps <ids> --budget 0 -j 2 --no-cache --require-base`, the verdict + failure
digest into `$GITHUB_STEP_SUMMARY` (`scripts/ci actions summary`), `_ci/last.json` uploaded always
(`ci-result-<job>`), `_ci/logs` on failure. 18 jobs in `pr`; 47 in `full` (below).

- **Coverage (A1) is mechanical, twice.** (1) `actions plan` FAILS — naming the step — on a step in no
  job, in two places (a job AND `actions_skip`), or excluded without a reason (`actions_skip = <≥12
  chars>`; an empty value is not "no exclusion"). (2) The aggregate `ci-pr` (the one name to require)
  `needs:` `plan` and `ci`, fails unless both are `success` (skipped, cancelled and failed all fail), and
  runs `scripts/ci actions verify pr`: from each job's uploaded `last.json` the union of the steps that
  actually ran must equal `scripts/ci list pr` minus the exclusions — each exactly once, all
  PASS/CACHED, every job on `base_sha` = the PR's base, and (gate G12) every job's `head` = `$GITHUB_SHA` and
  its content snapshot `tree` = that commit's tree (`--expect-head`, required). The exclusions are printed in the summary. The
  first full run proved it earns its keep: the nightly's `samen_core` job also ran `multinode` (the step
  `samen_core` is also the group `samen_core`, and `--only` matches groups) — `verify` named it as a step
  run in two jobs, and `--only-steps` (ids only) is the fix (sabotage 522).
- **Base.** `fetch-depth: 0`, then `refs/remotes/origin/main` is set to `github.event.pull_request.base.sha`
  (never HEAD~1, never a moved `main`), and every job runs `--require-base`: an unresolved base is a
  driver ERROR (exit 2, `last.json` ERROR), not a pass (G7's Actions twin; sabotage 519).
- **Caches** (`actions/cache`, per job): `<proj>/deps`, `<proj>/_build` and (dialyzer jobs) `<proj>/priv/plts`
  for the projects the job's steps touch (`cwd`, `app:` inputs, or `actions_dirs`), keyed by OS +
  exact OTP + exact Elixir + job + `hashFiles('**/mix.lock')`, with a same-job prefix as restore key. A
  restored `_build` cannot go stale against sources the way a hand-rolled cache can: checkout runs
  after the cache was written, so every source file is newer than the compile manifest and mix
  re-checks it by content, exactly as in a warm local tree; a lockfile or toolchain change misses the key.
  PLT staleness stays `dialyzer_gate.sh`'s own rule (lockfile hash + the samen_core source stamp). The
  driver's `_ci/cache` is **never** restored: `pr` in Actions is always cold (`--no-cache`).
  Behaviour measured: first run = miss everywhere (`Cache not found`); a later run on the same PR =
  `Cache restored successfully` (86–118 MB per job); a push-triggered run cannot read a pull-request-scoped
  cache, and a nightly run on `main` seeds the default-branch scope every PR can read.
- **Nightly** (`nightly.yml`: `schedule` 03:17 UTC + `workflow_dispatch`; `permissions: contents: read`):
  `scripts/ci full`, the same jobs as `pr` (minus the two `--changed` jobs) plus `multinode` and **24
  sabotage-corpus slices + 6 mutation-watch-list slices**. A slice is `scripts/ci full --only-steps
  sabotage_corpus --slice i/24`: balanced chunks that never split a duplicated patch number
  (`actions_slices = 24` in the manifest), each asserting `PROCESSED == its chunk`. `ci-full` sums the
  slices and fails unless the sum equals the lister's total **and** (for the corpus) `ls
  scripts/sabotages/*.patch | wc -l` — C7's Actions twin. The summary prints every slice's count.
- **Third-party actions are pinned to full SHAs** with version comments (`actions/checkout` v7.0.1,
  `actions/cache` v6.1.0, `actions/upload-artifact` v7.0.2, `actions/download-artifact` v8.0.2,
  `erlef/setup-beam` v1.24.1).

**Exclusions: none.** Nothing in `pr` or `full` had to be excluded. The AI eval and the five adapters
run keyless (fail-honest: no model/provider key is read), `multinode` boots two BEAM nodes on one hosted
runner, and the gen-app probes only need git + a Postgres they can reach. `actions_skip = <reason>` exists
(and is tested) for the first step that genuinely cannot run there; it would be listed in every job summary.

**Linux portability fixes** (macOS behaviour unchanged): `scripts/ci_test.sh` used `bc` (absent on a
clean Linux box; now `awk`); `dialyzer_gate.sh` assumed deps were already fetched by an earlier step (now
`mix deps.get` itself — a no-op when present — and prints the log tail when dialyzer dies without a
warning line, instead of a bare `FAILED`). Everything else the audit flagged was already portable:
`shasum`/`mktemp`/`sed -i.bak`/`sort -V`/`date +%s` behave the same on the runner; `cp -Rpc` (APFS clone)
falls back to `cp -Rp`. Two environment facts the configs hard-wire: they connect as `$USER@localhost`
and `aud_event` revokes from role `clank`, so the service container's superuser is `clank` and the jobs set
`USER=clank PGUSER=clank PGHOST=localhost`.

**Sabotages 514–527** (all flip their named `ci_driver_guard_test.exs` test and restore byte-exact):
514–516 A1 (no job / job AND exclusion / exclusion without a reason), 517–518 + 522 A2 (a planned step
no job ran / a wrong base / `--only-steps` selecting a group), 519 G7 (`--require-base` ignored), 520–521
A3 (slice sum unchecked / independent total unchecked); the gate's 523–524 A2 (a job on another commit /
another tree), 525 A2 (an empty plan passes), 526 A2 (an empty `--expect-base` skips the check), 527 G11
(samen_core's lib compiled without `--warnings-as-errors`).

**Measured on GitHub** (`ubuntu-24.04`, 4 vCPU, `-j 2` per job):

| Run | Result | Wall |
|---|---|---|
| `pr`, first run, every cache cold | 15 of 18 jobs green; dialyzer jobs 13–16 min (cold PLTs), samen_core 6.5 min | 16.8 min |
| `pr`, same PR, caches warm | 18/18 + `ci-pr` green | 14.7 min (longest job `sabotage_changed` 14.3 min: replays this PR's own new patches) |
| `pr`, warm, shared with a concurrent nightly | `ci-pr` green after rerunning one job (below) | 20.3 min |
| `nightly`, cold (branch scope) | 47/47 jobs green, coverage PASS: 515/515 patches, 166/166 mutants | 32.0 min incl. queueing behind the 20-runner cap; dialyzer cold 16–23 min |
| `nightly`, warm | 47/47 jobs, `ci-full` coverage PASS | 14.9 min |

Warm per-job (s): preflight 89 · spikes 60 · samen_core 195 · adapters 60 · dialyzer_* 60–104 ·
app_samen_web 132 · app_demo 100 · app_driftwood 166 · app_pawchart 78 · gen_flagship 376 · gen_probes 584 ·
sabotage 63 · mutation 81 · mutation_changed 57; nightly slices 145–578 (sabotage) and 408–478 (mutation).
The ≤ 30 min target holds warm (14.9 min); a cold cache costs ≈ 17 extra minutes once, dominated by the
ten PLTs.

**Proof runs (PR #88).** `pr` green incl. `ci-pr`: https://github.com/ckluis/samen/actions/runs/38091846960
(13.3 min). Nightly via `workflow_dispatch --ref feat/adr-053-p2-actions`:
https://github.com/ckluis/samen/actions/runs/38090956053 (47 jobs, 15.7 min). Nightly cold (temporary
push trigger, since removed): https://github.com/ckluis/samen/actions/runs/38087214703 (its `ci-full` failed
on the `multinode` double-run above — the fix and sabotage 522 followed). **A1 on GitHub:** a throwaway
commit adding a `pr` step with no group/job/exclusion made the `plan` job fail — `zz_a1_unassigned is assigned
to no Actions job`, every `ci` job skipped, `ci-pr` red (https://github.com/ckluis/samen/actions/runs/38091814640);
reverted in the next commit.

**Adversarial gate (P2, 2026-10-10) — defects found and fixed before merge.** Each has a red-path
assertion in `scripts/ci_test.sh` (A2 / WAE); sabotages 523–527 flip them, and 518 was re-anchored (same
semantics) onto the edited `actions_verify`.

| # | Defect (repro) | Fix |
|---|---|---|
| G11 | **A framework/adapter `lib/` warning passed every gate** (pre-existing since `ci.sh`; `ci-pr` inherited it). `mix test --warnings-as-errors` treats only TEST-file warnings as errors (`mix help test`), and a path dep's warnings never fail a dependant's `mix compile --warnings-as-errors`. Repro: `def zz_gate_probe(x), do: :ok` in `samen_core/lib/samen/operator_plane/migration.ex` → `mix test --warnings-as-errors …` exit 0 with the warning printed; same for a path dep compiled from a parent. | samen_core + the five adapters run `MIX_ENV=test mix compile --warnings-as-errors` first (the four app gates' `ci.sh` already did). `ci_test.sh` WAE lints that all ten `[app]` projects are compiled with the flag by a `pr` step (527). |
| G12 | **`actions verify` was not bound to the commit under test** — it checked `base_sha` only, so a job that checked out another ref (a re-pointed `ref:`, a PR head instead of the merge commit) or ran over a tree with extra/changed files would have been accepted. Not reachable in today's YAML (every job checks out `github.sha`; artifacts are run-scoped), so this is a property made mechanical rather than an observed splice. | `--expect-head SHA` is required: each job's `head` must equal it and its snapshot `tree` must equal `SHA^{tree}` (all 18 `pr` and 47 nightly jobs of the proof runs already matched) (523 head, 524 tree). |
| G13 | An explicitly EMPTY `--expect-base` (an unset `${{ … }}`) was read as "do not check". | Empty `--expect-base` / `--expect-head` are usage errors (526). |
| G14 | A plan with 0 runnable steps verified as `0/0 PASS`. | 0 runnable steps is a coverage failure (525). |
| G15 | The tested merge commit was not required to contain the base: `--changed` / the double sweep select from `merge-base(HEAD, base)..HEAD`, which covers the PR's edits only when the base is in HEAD's history. | `ci-job` fails unless `git merge-base --is-ancestor $BASE_SHA HEAD` (YAML; no sabotage). |
| G16 | Cache budget: each of the 24 corpus slices and 6 watch-list slices kept its OWN copy of the same deps/`_build` (≈ 4.5 GB of the repo's 10 GB cache cap after one nightly, 7.4 GB used in total by one PR + one branch). | The plan gives the slices of one step one shared cache name (`cache` in the matrix; 47 nightly jobs → 19 caches). |

**Gate proof runs (PR #88).** `pr` green on the fixes incl. `ci-pr` (`ACTIONS COVERAGE (pr): PASS — 46/46`,
14.9 min): https://github.com/ckluis/samen/actions/runs/38095761433. A throwaway commit (reverted next) that
added a `samen_core/lib` warning AND re-pointed only the `spikes` job's checkout at the PR head instead of
the merge commit: `ci (samen_core)` failed on `warning: variable "x" is unused … derived_linkable.ex:3`
(G11) while `app_samen_web`/`app_demo`/`app_driftwood`/`app_pawchart`, which compile samen_core as a path
dep, all passed (the pre-fix gap, on GitHub); `ci (spikes)` passed on the wrong commit and `ci-pr`'s verify
named it — `job spikes tested commit 9d97a07300a1, expected 689292cca9b0` (G12; the tree check alone
could not see it: a PR head rebased on its base has the same tree as its merge commit):
https://github.com/ckluis/samen/actions/runs/38097047329. Nightly on the fixes (`workflow_dispatch`):
47/47 jobs, `ACTIONS COVERAGE (full): PASS — 47/47`, 520/520 patches over 24 slices, 166/166 mutants over 6,
two shared slice caches instead of 30, 23.6 min sharing runners with the throwaway `pr` run:
https://github.com/ckluis/samen/actions/runs/38096985948. A shared slice cache holds whatever the first
slice to finish compiled; the others compile the rest — correct, slightly slower, 28× smaller.

**Gate checks that held (measured, not assumed).**
- *Which tree.* Every job of a run checks out `github.sha` (the PR merge commit); re-runs reuse the same
  event and sha; `download-artifact` without `run-id` reads only this run, and on a re-run attempt takes the
  latest artifact per name (run 38089382100, attempt 2: two `ci-result-samen_core` artifacts, the attempt-2
  one downloaded). That run's "2m52s" is attempt 2 alone — a re-run of the one FLAKY `samen_core` job
  (`delivery_provider_test.exs:196`) + `ci-pr`; the other 17 jobs are attempt 1's, on the same merge commit
  325f… no short-circuit. A re-run of a FLAKY job turning green is a human action GitHub records as attempt 2.
- *Stale caches.* Reproduced at a fixed path with a restored `_build` (mtimes older than the checkout):
  a function removed from a module that an unchanged file calls, a deleted module still referenced by a
  test, a removed protocol impl, and an unchanged file whose warning was compiled into the cache all give
  the same result as a cold build (`mix compile --warnings-as-errors` exit 1 / `mix test` red) — Elixir
  1.20's manifest checks sources by size + digest and re-verifies runtime dependants, and `--all-warnings`
  (default) re-reports earlier warnings. samen_core disables protocol consolidation in `:test`.
- *Cache scope.* `pull_request` runs save under `refs/pull/N/merge`, readable only by that PR; a fork PR
  cannot write a scope main or another PR reads; main's scope is written only by runs on main (nightly).
- *Security.* No `${{ }}` inside any `run:` (scripted scan); `pull_request_target`, `secrets.*` and
  `continue-on-error` absent; `permissions: contents: read`; `persist-credentials: false`; all five actions
  pinned to the commit their tag resolves to (`gh api …/git/ref/tags/<tag>`, all lightweight tags).

**Limits the operator should know (not fixable inside the PR's own workflow).**
- `pull_request` runs the PR's OWN `pr.yml`, `ci-job`, `ci/steps.conf` and driver, so a PR that edits them
  can make `ci-pr` green without running anything (an `actions_skip` with a 12-character reason is printed,
  but not refused; a new workflow with its own job named `ci-pr` also reports a check of that name). Requiring `ci-pr` is only as strong as review of `.github/`, `ci/` and `scripts/ci*`
  changes: add CODEOWNERS for those paths with "require review from Code Owners", or a ruleset that runs a
  required workflow from `main`.
- An exact key hit never re-saves a cache, so the main-scope cache stays the one the first nightly after a
  `mix.lock`/toolchain change wrote; PRs then recompile more of `lib/` as main moves (correct — see above —
  but slower; samen_web's PLT rebuilds whenever samen_core changed since).
- The `USER=clank` / `PGUSER=clank` / `POSTGRES_USER=clank` env: the configs connect as `$USER`, and
  samen_core's own test-repo migrations (`samen_core/priv/test_repo/migrations/20260705080000_aud_event.exs`,
  `20260707020000_aud_chain.exs`: `Application.compile_env(:samen_core, :aud_event_app_role, "clank")`) and
  `operator_plane_migration_test.exs` (`@app_role "clank"`) hardcode the maintainer's role, unlike the
  verticals and the generator, which derive it (`Samen.OperatorPlane.Migration.app_role!/2`). Any
  contributor whose Postgres role is not `clank` fails the kernel suite. Acceptable for P2 (the service
  container is ours); follow-up: derive the role there too and drop the env override.

**Known flake, surfaced not hidden.** One `pr` run failed `samen_core` as `FLAKY (passed on rerun)` —
`delivery_provider_test.exs:196` (an `aud_event` insert whose sandbox owner exited). The driver did what
C5 requires (a flaky test still fails the run); the job was re-run and passed. Pre-existing, not touched by
this phase; worth its own fix.

**Not in P2 / risks.** Branch protection is the operator's call: require `ci-pr`. `sabotage_changed` and
`mutation_changed` are one job each, so a PR touching most of samen_core replays hundreds of patches in a
single job (hours; the corpus slicing is nightly-only). *(Since 2026-12-15 both slice on Actions when their rated estimate
passes `actions_slice_max_s`: `docs/ci.md`, "per KIND of patch".)* The nightly must run on `main` once to seed the
default-branch caches.

### 2.9 As built (P3) — sabotage/mutation ergonomics: `sabotage new`, `reanchor`, N lanes, `counts`, the estimate fix

**Commands**

| Command | What it does |
|---|---|
| `scripts/sabotage new <slug> --app A --test-file F… --must-fail "<literal>"… [--number N] [--description …] [--base REF] -- <lib file>…` | turns the working-tree edit of the named files into `scripts/sabotages/NNN-<slug>.patch` (next number = highest + 1), header in the existing `# SABOTAGE / # Flips … / # APP / # TEST_FILES / # MUST_FAIL` format |
| `scripts/sabotage reanchor <n…>` | 3-way re-anchors patches that stopped applying, with proof, or refuses |
| `scripts/sabotage reauthor <n…>` | proves a patch whose diff was written again by hand: header unchanged, applies, named tests fail |
| `scripts/sabotage-lanes.sh [--lanes N] [--working-tree] [selection flags]` | the corpus in N lanes (`--shard i/N` per lane) |
| `scripts/sabotage.sh --shard i/n` | a deterministic partition of whatever the other filters selected; also prints `elapsed: Ns` per patch |
| `scripts/counts --check \| --write \| --list [--only a,b]` | CLAUDE.md's counts, between `<!--count:NAME-->…<!--/count-->` |
| `scripts/mutate.sh --list-targets` | the (file, app) rows of the selected set, no lint/enumeration (what `counts` reads) |

`scripts/sabotage` is a dispatcher: `new` / `reanchor` / `reauthor`, anything else is `sabotage.sh`.

**`sabotage new` — the order that cannot go wrong.** The ADR-052 accident (edit a file that holds uncommitted
fixes, `git diff`, `git checkout`) is made impossible by the workflow it documents in its `--help`: *stage the
fix, sabotage the lib file (unstaged), run `new`.* The patch is `git diff` of the named files **against the index**,
and the files are restored **from the index** (`git checkout-index`), nothing else is touched. (Unstaged work in a
named file that the named tests do not exercise cannot be told apart from the sabotage: it is captured too — so the
pre-command bytes are always kept and every captured line printed, gate G4.) A patch is kept only
if every check holds; otherwise it is deleted, `CLAUDE.md` and the named files are put back to their pre-command
bytes (the author's sabotage edit included), and the reason is printed:

| Check | Refusal it produces |
|---|---|
| each `--must-fail` found by `grep -F` in the named test files | an interpolated name (`#{…}`) gets the pitfall explained (the harness and the double sweep both match literally); an absent one says so |
| header lint + `git apply --check` on the restored tree | — |
| **anchor**: `scripts/double-sweep.sh --base origin/main` is run (not re-implemented) and its `anchor.txt` section for the new patch must say `ANCHORED` | "does not anchor … would fire in both baselines" with the sweep's own reason; an unknown `--base` is refused, never skipped |
| `scripts/sabotage.sh --range N-N` flips the NAMED tests and restores byte-exact | "suite failed but no test-failure headers found" is recognised as a compile/migration breaker and explained; "suite PASSED under sabotage" and "named test did not flip" each get their own message |
| **baseline**: the same test files PASS on the restored tree | a red baseline — which is exactly what a captured *unstaged fix* produces once it is restored away |

`scripts/counts --write` and `--write --docs` (every generated count; `--only sabotages[,driver_sabotages]` was the first version) run *before* the replay, because the guard tests check
CLAUDE.md against the patch directory (a first dogfood run was refused by its own baseline for that reason; the
counts are restored with the rest on a refusal). **Self-hosting:** sabotaging `sabotage_new.sh` with
`sabotage_new.sh` would run the sabotaged copy, so `SAMEN_SABOTAGE_ROOT=<repo>` lets a pristine copy of the
script (from the index) act on the repo; the test fixtures `unset` it so they can never aim at the real tree.

**`sabotage reanchor`.** (1) every `MUST_FAIL` must still exist in the patch's `TEST_FILES`; (2) a patch that
already applies is reported and left alone; (3) each `diff --git` section is 3-way merged with `git merge-file`:
base = the patch's pre-image blob, theirs = that blob with the patch applied (the post-image blob is never
stored by `git diff`), ours = the working-tree file; (4) the candidate patch = header copied **byte-identical**
+ the diff from the working tree to the merge result; (5) proof: `mix test <TEST_FILES>` is **green without** the
patch, then the candidate is installed and `sabotage.sh --range N-N` must flip the named tests and restore
byte-exact; (6) otherwise the original is copied back and verified by sha-256. Refused with a reason (C8): a
conflict, a missing pre-image blob (history rewritten), a create/delete/rename patch, a vanished named test, a red
baseline, a candidate that no longer fails the named test or breaks the compile instead, a patch that is not in
`scripts/sabotages/` (the proof replays the corpus patch by number). Numbers shared by two
patches (25, 35) are refused as ambiguous.

**N lanes (C7).** The two-lane split by `APP:` was capped by `samen_core`'s share (331 of 542 patches ≈ 61%), so
N lanes by app buy nothing past ~1.6×. The partition is now `sabotage.sh --shard i/N` (position mod N in the
listing's order — equal lanes, every lane a mix of apps). Lanes need their own databases: every app's
`config/test.exs` appends `SAMEN_TEST_DB_SUFFIX` (default empty) to its test database name
(`samen_core`, `samen_web`, `demo`, `driftwood`, `pawchart`; the other five projects have no DB); lane 1 runs in the
main tree on the inherited suffix (normally none), lane k>1 in `.git/samen-lanes/<b|c|d…>` with that suffix +
`_lane<k>`. A fresh lane tree starts
from an APFS clone of the main tree's `_build`; `deps/` is re-cloned and `mix deps.get` re-run on every run, **in
parallel across lanes** (the G-stale-deps lesson from #30 kept; sequentially that was ~55 s of every chunk).
Default lane count = `min(cores/2, RAM GB/3, (max_connections − used − 5)/22, 8)`, never more than
selection/12 (`--min-per-lane`): each lane is a BEAM plus a 20-connection test pool and this server's
`max_connections` is 100, so 4 lanes is the ceiling here (3 under load). `--working-tree` syncs the main tree's
`git diff HEAD` and its untracked files into the other lanes so a dirty tree is certifiable (the driver always
passes it); without it a dirty tree is still refused. The run **fails** unless every lane exits 0 with
`PROCESSED n of n`, n > 0, the lanes' SELECTED sum equals the selection the script listed itself, and the PROCESSED
sum equals it too; every lane tree must also be exactly as it was after the sync.

Driver wiring: `sabotage_corpus` runs `sabotage-lanes.sh --working-tree $CI_SHARD_ARGS` locally (chunks by patch
range, `shard_each_s = 8`, 420 s target) and the plain `sabotage.sh $CI_SHARD_ARGS` when `GITHUB_ACTIONS` is set
(each nightly slice is already a runner — **the Actions slicing is unchanged**) or `SAMEN_LANES=1`; unbudgeted
(`SAMEN_SABOTAGE=1 ./ci.sh`) it is one lane run over the whole corpus. The `pr`-time `sabotage_changed` replay
gets the same treatment (`--changed` is passed through; seed 32 s/patch, `--min-per-lane 2`): on this branch it
selects 48 patches, 22 of them 60-second guard patches, which serially is ~30 min of `pr`. The lane setup retries
`mix deps.get` (one lane lost a race on hex's global state once).

**Measured (this box: 10 cores, 16 GB, Postgres `max_connections` 100, and other sessions keeping the load average
at 11–14 — so these are loaded numbers).** The corpus is 542 patches: 488 ordinary ones (3.3 s each serial, timed on
a 41-patch uncontended sample) and 54 `ci_driver_guard_test.exs` patches (496–549, 57.6 s each: each replays the
whole driver self-test).

| Path | Wall-clock |
|---|---|
| serial `sabotage.sh` — **before** (estimated from those per-patch timings) | 488 × 3.3 + 54 × 57.6 ≈ **4,720 s ≈ 79 min** (the manifest's old seed, 25 s/patch, said 3.8 h) |
| N lanes (3–4 lanes) through the driver, 32 budgeted chunks, `CI(full): PASS 32/32` — **after** | **3,074 s ≈ 51 min** of step wall; the lanes themselves 2,111 s ≈ 35 min, the rest is per-chunk driver work and lane setup |

So 2.2× on lane time and 1.5× through the budgeted driver — less than N, because the CPU is shared with the other
load, the 54 guard patches saturate whatever cores they get, and every budgeted chunk pays its own setup (a
whole-corpus `--budget 0` run pays it once; the per-patch seconds summed across the lanes were 5,637 s under that
contention). The pr-time `sabotage_changed` replay stays serial. Two things the run taught: (a) **the learned
per-item rate re-chunks the plan when it rises** — the first attempt (seed 8 s/patch) hit the guard-patch region at
12.7 s/patch, the bucket doubled, every finished chunk's key changed and ~30 min of passed chunks were void;
`shard_each_s = 24` now covers the slow region, so the plan is stable. (b) **Patch 368 (a compile-vs-run race by
design) failed once under 4 lanes** ("suite PASSED under sabotage") and passed alone five times and on resume; the
lanes now name the failing patch with `scripts/sabotage.sh --range N-N` to re-check it alone — the verdict is not
softened (a flaky guard still fails the run, as in C5), it is a timing-dependent patch to fix.

**`scripts/counts` (C10).** Six counts, each from its owner: `sabotages` (patch files), `driver_sabotages`
(lowest–highest patch number whose `TEST_FILES` names `ci_driver_guard_test.exs`), `watchlist_modules` /
`corpus_targets` (`mutate.sh [--corpus] --list-targets`), `watchlist_mutants` / `corpus_mutants` (the engine's
`list` over those rows, cached per file in `_ci/counts/` by sha-256 of engine + file; cold ≈ 75 s, warm ≈ 11 s,
dominated by the corpus target derivation). `--check` fails on a stale value, **a vanished marker** (a count nobody
checks) or an unknown name; `--write` only rewrites values. It is the `counts` step of `quick`, `pr` and `full`
(`always`), so drift fails `quick`. It found real drift on its first run: the corpus line said 224 targets / 3,939
mutants, the sources say 227 / 3,957. Counts that are words in prose ("ten product projects", "5 adapter gates")
are not derived.

**The estimate bug.** `build_plan` did `s.est = max(s.est, seen[s.id])` for every step. A shard sub-step is named
by its *slot* (`sabotage_changed[1/1]`), not its workload: the same id was a 36-patch chunk (535.9 s) on one
run and a 1-patch chunk (7.6 s) on the next, so the stale wall-clock overestimated the small run ~75× and the
budget stopped it from fitting next to anything (one wasted `resume`). Sub-steps now skip the per-id maximum:
their estimate is `expected × max(shard_each_s, learned per-item bucket) + 10`, so G10 holds (a shard is sized by
the power-of-two per-item rate and never outgrows its target) while the estimate follows the *work*. Plain steps
keep `max(est_s, last observed)`. Test: `ci_test.sh EST` (a planted `535.9` for the slot; the 1-item shard plans
at 12.0 s, a plain step still at 535.9 s, a learned 64 s/item still splits 3 items into 3 shards).

**Red paths and sabotages.** C7 → `ci_test.sh C7` (runs `sabotage_lanes_test.sh`: 49 assertions over a stub
harness — a failing lane, a lane that lies, a partition gap, a lane that processes 0, a silent lane, residue, dirty
tree, `--working-tree`, stale deps, lane DB suffixes); C8 → `ci_test.sh C8` and C10 → `ci_test.sh C10`;
`sabotage new` → `ci_test.sh SABNEW`; the last two plus `EST` and `C7` are named in `ci_driver_guard_test.exs`.
`scripts/sabotage_tooling_test.sh` (`new`, `reanchor`) runs the REAL scripts in a fixture repo with a fake
`mix` (51 + 32 assertions, ~8 s each). `sabotage_selection_test.sh` gained the `--shard` partition proof.
**Sabotages 531–549 were all created with `scripts/sabotage new`** (the tool dogfooded itself): 531 EST (slot
wall-clock reused), 549 EST (learned rate ignored), 532–535 C7 (sums unchecked / failed lane's exit ignored / lanes
share databases / residue unchecked), 536–538 C10 (stale value ignored / vanished marker unreported / not in
`quick`), 539–544 `sabotage new` (baseline unchecked / diff against HEAD / interpolation accepted / anchor skipped /
refusal does not restore the edit / compile breaker not recognised), 545–548 C8 (a non-flipping re-anchor accepted /
refusal keeps the candidate / baseline unchecked / header rewritten). The double sweep anchors all 19.

**Gate (P3).** The adversarial gate reproduced each of these before fixing it (red-path test + a sabotage, all four
made with `sabotage new`, 553 through `SAMEN_SABOTAGE_ROOT`):

| # | Found | Fix | Red path |
|---|---|---|---|
| G1 | The lanes self-test was not hermetic: a guard patch replayed in lane k>1 inherits `SAMEN_TEST_DB_SUFFIX=_lane<k>`, and the lanes script REPLACED it (lane 2 got `_lane2`, lane 1 kept the inherited `_lane2`), so `2d` failed there — the C7 guard test was RED at baseline in every lane but lane 1, and 3 of every 4 C7 sabotages "flipped" without proving anything. Also: any caller with the variable exported put lane 1 and lane 2 on the same databases. | lane k>1 = inherited suffix + `_lane<k>`; the self-test `unset`s it | `sabotage_lanes_test.sh` 2e; `ci_test.sh C7` runs the self-test as if inside lane 2; sabotage 550 |
| G2 | The C7 guard test took 60.3 s against ExUnit's 60 s default timeout: the lanes self-test spent ~55 s in the lanes' start-stagger `sleep`s. One more lanes run (or load) turned it into a timeout — another baseline-red, flip-anything state. | a no-op `sleep` on the self-test's PATH (60 s → 5 s) | measured (`mix test … --slowest`) |
| G3 | `reanchor <path>` accepted a patch outside `scripts/sabotages/` and proved it by replaying the CORPUS patch with the same number: an outside patch whose own edit flips nothing was rewritten (C8). | refuse anything that is not a numbered corpus patch | `sabotage_tooling_test.sh` R7, `ci_test.sh C8`; sabotage 551 |
| G4 | `sabotage new` cannot tell a sabotage from unstaged work in progress beside it in the same file when the named tests do not exercise that work: every check passed, the WIP went into the patch and was restored AWAY — the ADR-052 loss again. | the named files' pre-command bytes are kept in `<git-dir>/samen-sabotage-new/<patch>/` and every captured line is printed | `sabotage_tooling_test.sh` N12, `ci_test.sh SABNEW`; sabotage 552 |
| G5 | Nothing checked that the five `config/test.exs` actually append the suffix (sabotage 534 covers only the lanes script). | — | `ci_test.sh C7` checks the real configs; sabotage 553 |

Patch 534's line was changed by G1, so it was regenerated from a real edit (`reanchor 534` refused it, correctly, as
a conflict). Not fixed, noted: three samen_core tests create fixed-name scratch databases
(`samen_core_backup_*`, `samen_core_opmigration_scratch`, `samen_core_pitr_restore_test`) — only patch 285 names one
of them today, so no two lanes can collide yet; a second such patch would race. A `MUST_FAIL` may be any
literal substring (a one-letter name matches every failing test) — the harness's long-standing rule, unchanged.

**Deviations from §2.6/§2.7.** (1) N lanes need an environment knob in five `config/test.exs` files (a framework
config change, default-off). (2) `reanchor` needs the patch's pre-image blob in the object database (always true
for a patch made by `sabotage new` from a committed or staged file; false after a history rewrite) and does not
handle create/delete/rename patches. (3) Lane count is limited by Postgres `max_connections`, not CPU. (4)
the budgeted driver measures cost per *item* (`dur / expected`), which is wrong for a corpus with two cost classes
(3 s and 58 s patches) and for lanes (a chunk's wall shrinks with its lane count): the learned rate re-chunks the plan
whenever it rises, voiding finished chunks, and it did so twice on this branch (both fixed by seeding
`shard_each_s` for the slow case, not by changing the mechanism). Cost-weighted chunking is the follow-up. (5) `new`'s baseline run doubles its cost (≈ 2 min for a sabotage whose
test is a `ci_driver_guard_test.exs` case) — that run is the only thing that distinguishes "my fix was captured"
from "the tree is red", so it stays.

### 2.9 As built (P4) — docs and numbers

**CLAUDE.md.** "## Suites / CI" (67 lines) + "## Mutation gate" (37 lines) = 104 lines became 37 (25 + 12, blank
separators included). It now leads with the decision an agent makes each round (`scripts/ci quick` in a round,
`scripts/ci pr` + `resume` until `PR-READY` before a PR, `scripts/ci full` nightly/opt-in), what the verdict line
means, `status`/`explain`/`list`, `sabotage new` / `reanchor`, the generated counts (all six markers kept, on
one line, so C10 and sabotages 536-538 are untouched), and only the invariants: gates are never weakened to go
green, failures are never cached, a flaky test still fails, `quick` is never PR-ready, `MUST_FAIL` is literal,
the Postgres+pgvector and toolchain prerequisites, the dialyzer ignore-file rule, the mutation gate's five
never-weaken rules, how a survivor is closed and the `--emit-patches` promotion path. Every dropped detail
(options, cache keys, manifest keys, lanes, double sweep, per-app commands, dialyzer PLT facts, the old `ci.sh`
order, Actions) is in `docs/ci.md`.

**`docs/ci.md`** (the reference for agents and humans): 1 modes and verdicts (exact lines, exit codes) · 2 the
round recipe · 3 options (`--budget`, `-j`, `--only`, `--only-steps`, `--also`, `--no-cache`, `--plan`, `--base`,
`--require-base`, `--slice`, re-chunking) · 4 cache semantics (keys, what never caches, FLAKY) · 5 the manifest
(keys, a worked "add a step", inputs discipline) and 5b per-project commands + dialyzer · 6 sabotages (format,
`new` with staging first and the pre-command copy, `reanchor`, replay filters, lanes, double sweep) · 7 the
mutation gate and promotion · 8 generated counts · 9 doc drift · 10 GitHub Actions · 11 measured: a typical
round · 12 troubleshooting · 13 known limits. Every command in it was run (or its `--help` / `--plan`) while
writing it.

**The drift guard — `scripts/docs_check`** (step `docs_check`, groups `preflight`, quick/pr/full, `always`, ~0.2 s).
It reads CLAUDE.md and `docs/ci.md` and fails on: a `scripts/ci <subcommand>` (or `actions <action>`) not in `scripts/ci
--help`; a `--flag` on a `scripts/ci` command not in that help; an `explain` / `--only-steps` argument that is not a
step, an `--only` / `--also` argument that is neither step nor group, or a backticked token shaped like a step of a
known family (`dialyzer_*`, `spike_*`, `gen_*`, …) that the manifest does not have; a `scripts/`, `ci/`, `docs/` or
`.github/` path that does not exist (a glob must match something; `<…>`, `{…}` and `NNN` templates and ```ini
fences are skipped); a missing `docs/ci.md`; a CLAUDE.md that does not point at it; and a document in which it
resolved nothing (a regex that stops matching must not read as OK). Its own first draft had exactly that hole:
`explain X` was matched on a tail that already excluded the word, so the step-argument check found 0 references
while the run said OK; the `DOCS` red path (`explain spike_zzz` must fail) caught it, hence the vacuity rule.
Red path `DOCS` (25 assertions over a fixture with a stub `scripts/ci --help`, plus the real docs resolving and the
check being a step of all three modes) is named in `ci_driver_guard_test.exs`; **sabotages 554-560**, all made
with `scripts/sabotage new`: 554 subcommand check off · 555 step-argument check off · 556 path check off · 557
step-shaped token check off · 558 CLAUDE.md pointer check off · 559 vacuity guard off · 560 `docs_check` not in
`quick`. The double sweep anchors all seven (the script and the test are new in this branch).

**Measured: a typical round.** A two-line whitespace edit to `samen_core/lib/samen/custom_fields.ex` (a kernel
module; 2 sabotage patches touch it), made and restored byte-exact (sha-256 verified, `git diff` empty), on this
10-core 16 GB machine with other sessions running (1-min load average from `uptime` before each run). "Warm" =
the cache held a full `pr` PASS of the unedited tree.

| Run | Calls | Wall | Load |
|---|---:|---:|---:|
| `scripts/ci quick`, warm (19 steps selected: samen_core + every dependant + `sabotage --changed`) | 1 | 197.5 s | 7.9 |
| `scripts/ci quick`, nothing changed | 1 | 0.4 s | 15.7 |
| `scripts/ci quick --no-cache`, cold | 1 | 242.4 s | 11.4 |
| `scripts/ci pr`, warm after the edit (the four serial gen probes re-run, ≈ 370 s of it) | 2 | 438 + 270 = 708 s | 15.7 |
| `scripts/ci pr`, nothing changed | 1 | 0.6 s | 11.4 |
| `scripts/ci pr --no-cache`, cold (47 steps) | 2 | 534 + 568 = 1102 s | 16.4 |

Against §1.1 (same machine, before): the 46 `pr` steps run one at a time summed to 1086 s cold-ish; the old `./ci.sh`
took ≈ 13 min and could never fit one 600 s call (every agent hand-segmented it); the old `./ci-fast.sh` took
174-195 s with no diff-awareness, no cache and no verdict. So: inside a round, `quick` is ≈ 3.3 min warm for a kernel
edit (and a vertical-only edit selects only that vertical), 0.4 s when nothing changed; before a PR, `pr` is
≈ 12 min warm / 18 min cold in 2 calls instead of ≈ 13 min in ≥ 3 hand-cut calls, and 0.6 s when nothing changed.
The sabotage corpus: ≈ 79 min serial (≈ 4 h as hand-chunked in ADR-052) against 51 min through the budgeted
driver with N lanes (P3, same machine, loaded). Cold `pr` (1102 s) is about the serial sum (1086 s): with 5
concurrent steps the cold run on this machine is bound by the serial tail (gen probes, selection self-tests,
`--changed` replays), not by the parallel batch, and the load of 10-16 ate the rest — the cold path is not where the
win is, the cache is.

GitHub Actions, from `gh run list --workflow pr.yml` / `nightly.yml` (created → updated; `ubuntu-24.04`, 4 vCPU):

| Run | Wall | Note |
|---|---:|---|
| `pr`, every cache cold (P2's first run, 38084336919) | 16.8 min | FAILED, 15 of 18 jobs green (a floor); dialyzer jobs 13-16 min cold |
| `pr`, #89 (run 38248251069) | 25.4 min | cold dialyzer PLTs (dialyzer jobs 805-1500 s) |
| `pr`, #90 (run 38262212285) | 9.0 min | warm caches, small change; longest jobs gen_probes 516 s, samen_core 474 s |
| `pr`, P3 (run 38307973704) | 30.1 min | `sabotage_changed` alone 1785 s: one job, serial on Actions, replaying the ≈ 53 patches its diff touched (23 of them new) |
| `nightly`, cold (P2, run 38087214703) | 32.0 min | 47 jobs incl. queueing behind the runner cap; failed on the multinode double-run fixed since |
| `nightly`, warm (runs 38089379874, 38090956053, 38096985948, 38099726449) | 14.9 / 15.7 / 23.6 / 20.6 min | the 23.6 shared runners with a concurrent `pr` |

No scheduled (cron) nightly had run when this was measured (the listing holds only push and `workflow_dispatch`
runs); a cron run only fires from `main`, so the first one also seeds the default-branch caches.

**Gate (P4).** The adversarial gate found, each reproduced mechanically:

| # | Finding | Fix |
|---|---|---|
| G1 | `docs_check` never resolved a path written `./scripts/…` (the regex refused a match preceded by `/`), and CLAUDE.md names `./scripts/mutate.sh` that way: a moved script stayed documented. | optional `./` in the path match; DOCS case; sabotage 561 |
| G2 | Step-shaped tokens were checked only for prefixes shared by 3+ steps, so a misspelled `double_swep` / `apply_chek` in prose passed. | every step id's first word is a family (`samen_*` still skipped): 13 → 22 step ids resolve in CLAUDE.md + `docs/ci.md`, no false positive; DOCS case; sabotage 562 |
| G3 | The `scripts/ci` flag rule had a DOCS assertion but no sabotage. | sabotage 563 |
| G4 | Lost facts: `scripts/ci_test.sh` (the driver red-path suite) was named nowhere any more; CLAUDE.md kept four of the mutation gate's five never-weaken rules (dropped "full report, then fail") although this section said five; the apply-check's reason (issue #53) and the derived-owner details (aliases expanded, never a submodule; `--list` shows them) were dropped. | restored: CLAUDE.md count line + mutation rule; `docs/ci.md` §6 "Driver red paths", §6 apply-check, §7 |
| G5 | Wrong numbers: the cold-`pr` row cited run 38091846960 (a 13.2 min warm proof run); the 16.8 min run is 38084336919 and it FAILED (15/18 jobs green); `docs/ci.md` said nightly warm 14.6 min (no such run: 14.9); "this PR's own 53 new patches" (P3 added 23; ≈ 53 is what its diff touched). | corrected here and in `docs/ci.md` §11, which now also states that the cold paths are not faster (kernel-edit `quick` ≈ old `ci-fast.sh`, cold `pr` 18 min > old `ci.sh` 13 min) |
| G6 | Stale since before P4: CLAUDE.md's abbrev-registry section said `ci.sh`'s `run_gen_probe` wraps three probes; it is `scripts/gen_probe_guard.sh` in four `gen_*_probe` steps. `docs/ci.md` §1 listed the double sweep as an `always` step (it is selected by any diff via `inputs = **`; `toolchain` and `docs_check` are the unlisted `always` ones); §4's env list missed `REBAR*`. | corrected |

**Where the time goes now / follow-ups.** `pr` after a kernel edit is dominated by the four serial gen probes
(≈ 370 s) and samen_core's whole-tree cache key (deviation 1 of P1): narrowing their `reads` is the next large win.
`sabotage_changed` / `mutation_changed` remain one Actions job each *(until their estimate passes the slice ceiling, 2026-12-15)*; cost-weighted chunking (P3 deviation 4) is
still open. Branch protection (require `ci-pr`) stays the operator's call.

### 2.9 As built (P5) — follow-ups: concurrent gen probes, narrowed keys, finished chunks survive a re-plan, per-job timeouts, no shared-sandbox leak

Measured 2026-10-13 on the 10-core 16 GB dev machine with other sessions (and a 6-core Virtualization process)
running — every number carries the `uptime` 1-minute load. Branch `feat/adr-053-p5-followups`, sabotages 564-596,
driver cases GENPROBE, NARROW, RECHUNK, COSTW, TIMEOUT (+ C7 extended).

**1. Gen probes (`pr` after a kernel edit was ≈ 370 s of serial probes).**
*Why serial:* one shared resource — the committed `samen_core/priv/abbrev_registry.json`, which each probe mutated
in place (the generated app's `use Samen.Resource` reads it at its own compile time) and restored from a snapshot,
so two probes would restore each other's reservations away; plus `run_gen_probe`'s scratch sweep, which deleted
EVERY probe family's `_gen_*_scratch.*` dirs, i.e. a concurrent probe's working tree. Not a shared port (the three
HTTP ranges 4790/4880/4990 + 90 are disjoint — asserted), not a shared database (names derive from a per-probe app
identity), not `_build` (each scratch app has its own; `samen_core`'s dev build is guarded by Mix's own lock).
`gen_agent_probe` is genuinely shared-tree (it writes a scratch scope INTO `samen_core/lib` + `test` and runs
`mix test` there), so it stays `serial`.
*(Since ADR-062 each generated app has a registry file of its own, so a probe writes none of this tree: the environment variable, the private
copy and the shared mode described here are gone, and the guard only verifies the framework's file.)*
*Fix:* `Samen.AbbrevRegistry.path/0` honours `SAMEN_ABBREV_REGISTRY` (absolute, read at call time, refused when
relative or missing); `run_gen_probe` hands each probe a private copy, still snapshots and SHA-verifies the committed
file in the SIGINT/SIGTERM/ERR/EXIT trap (a probe that writes it anyway is repaired and FAILS), and sweeps only its
own scratch dirs; `/_gen_*_scratch*/` is gitignored (an untracked scratch dir would change every concurrent
tree-wide step's cache key mid-run). `GEN_PROBE_SHARED_REGISTRY=1` keeps the in-place mode for the T107 interrupt
harness, which proves the trap over the real mutation window. *Proof:* GENPROBE (stub `mix`: private registry
untouched, a probe writing the committed file FAILS and is repaired, two probes at once do not delete each other's
dirs — with the shared-mode twin that DOES lose a dir as the positive control — disjoint ports, manifest not-serial
for three and serial for `gen_agent`), `abbrev_registry_override_test`, sabotages 564-567, 569-571; two green
concurrent runs of the real probes (351.2 s and 215.5 s above) plus the closing `pr`. *Numbers (`pr --only gen_probes --no-cache --budget 0`):* serial **353.8 s**
[load 2.6 → 8], concurrent **351.2 s** [5.5 → 13] (flagship 339 s, post 271 s, deploy 237 s), concurrent in a scratch
worktree **215.5 s** [6.2]. The probes are CPU-bound (≈ 62 dependencies compiled per generated app + the app's own
suite), so concurrency only turns idle cores into wall-clock: no gain on a saturated box, the max of the three
(≈ 160-210 s) on a quiet one. Not claimed beyond that.
*Since ADR-062 §4* a generated app has a registry of its own, so the environment override, its companion and the
shared mode are gone; the guard still proves the committed file byte-identical.
*Narrowed keys:* the probes and the ten `dialyzer_*` steps now declare `!<app>/test/*_test.exs`. Sound because
neither runs ExUnit on those apps: dialyzer reads compiled `.ex`; the probes run `mix test` only inside the scratch
app (gen_agent: its own emitted file). NARROW proves, against the real manifest and tracked files, that the
exclusion drops exactly `<app>/test/**_test.exs` and nothing Mix compiles (every `.ex` under the `elixirc_paths` of
every env, `mix.exs`, `mix.lock`, `test/test_helper.exs` stay), that no probe/guard/dialyzer script names a test
path, and the driver red path (an excluded edit keeps the key and the quick selection; an included one changes
both); and it was EXECUTED: in a scratch worktree with every `*_test.exs` of every app deleted, the four probes
(215.5 s) and all ten dialyzer steps PASS. Sabotage 568. *Not narrowed:* steps with `reads = **` (the suites,
`verify_*`, `ai_eval`, `multinode`, the mutation/sabotage steps) — they read tests or declare the whole tree, and
`app:samen_core` in the adapters' dialyzer keys already excludes the framework's `test/`.

**2. Re-chunking voided finished work.** Root cause: a sub-step's key includes its range, the range changes when the
learned per-item rate re-chunks, so `resume` re-ran chunks that had PASSed (builder P3 lost ≈ 30 min). Now the
partition of a (step, selection-hash) is persisted (`_ci/partition/<step>.json`); finished chunks (state PASS or a
cached PASS; `--no-cache` counts only this run's state) stay exactly as planned and are found BY KEY, so a changed
slot id does not hide them; only the unfinished stretches between them are re-planned at the current rate. Modulo
shards keep finished classes and split only a class that outgrew the target into `kM` sub-classes (x % M == r-1 is
the union of x % kM == r-1+jM). A stored partition for another selection or with an unknown item is ignored. Kept:
each sub-step's PROCESSED == its chunk, G10 (re-planned chunks are sized at the NEW rate), the accounting total.
RECHUNK (ranges and modulo, with the no-partition twin that DOES re-run 10 items), sabotages 572-575; the old C1
expectation that a re-learned rate re-chunks a finished run was rewritten (it reuses the finished chunk; `--no-cache`
still re-chunks).

**3. `sabotage_changed` estimate pessimistic when the driver changes.** The estimate priced every chunk at the
slowest patch's rate (power-of-two bucket 64 s/item → 266 s for 4 patches, 110-150 s real). New manifest key
`shard_cost` reads each item's `elapsed:` out of a passed chunk's log; chunks are cut by lane-seconds, and a fitted
model turns them into wall-clock: measured here `wall ≈ 60 s + 0.32 × lane-seconds` (guard patches are ≈ 35 s in
a lane, not 60). The fit is used only with ≥ 4 observations spread over half the largest (a first version fitted
four chunks of one size to 120 s + 0.11 and planned a 459 s chunk — caught on the real run, rule added), never plans
past 1.5× the largest lane-seconds seen to complete, and carries a margin = the worst observed/predicted ratio.
Unknown items keep the old rate (G10). COSTW (weights, prior, exact fit, clamps, margin, leverage, cap), sabotages
576-579, 594-596. *Numbers (66 patches touched by this branch's driver edits, 17 planned chunks):* old policy: 3
chunks per call (est 266 s each) → 6 calls; new driver, cold item costs: **5 calls** (3, 3, 2, 2, 1 chunks, ≈ 1650 s
wall, load 12-35), re-chunking 17 → 13 → 10 chunks mid-run with every finished chunk kept; warm item costs: the
closing `pr` of this branch (calls in the PR description). Sabotages 507 and 549 (and 575/577/578/594 after the model
changed) were re-anchored/regenerated onto the new lines.

**4. Fixed-name scratch DBs.** `samen_core_backup_{src,scratch}`, `samen_core_opmigration_scratch`,
`samen_core_pitr_restore_test` and the multinode repo now append `SAMEN_TEST_DB_SUFFIX`; C7 checks every samen_core
test DB name (6 found) and the samen_core suite is green with and without a suffix. Sabotages 580-582.

**5. Actions timeouts.** `timeout-minutes` was a flat 350 (pr) / 120 (nightly). `ci/actions_timeouts.tsv` holds, per
job, the longest successful run in `gh run list` / `gh run view --json jobs` (17 pr + 5 nightly runs) and
`max(15, 5·ceil(2·observed/5))`; the plan emits `timeout_min`, both workflows read `matrix.timeout_min`, a job with
no row gets 60, a row off the formula is refused. Longest PR job `sabotage_changed` (29.8 min) → 60; dialyzer_verticals
(25.0) → 50; the 15 s-to-8 min jobs → 15-20. TIMEOUT, sabotages 583-586.

**6. Shared-sandbox leaks.** The cause is subtler than "never restored": the raw `checkout` + `mode(repo,
{:shared, self()})` pair makes the TEST PROCESS the owner, and it is gone before `on_exit` callbacks and any late
async work run, which then die with `** (EXIT) shutdown: "owner … exited"` (reproduced in a probe test).
`Samen.TestSandbox.shared!/1` (lib; `start_owner!(shared: true)` + an `on_exit` that stops the owner, which outlives the
test process and every later `on_exit`) replaced the pair in **123 files** (samen_core 109, samen_web 4, demo 7,
driftwood 2, pawchart 1) and in the generator templates (`data_case`/`api_case`, goldens regenerated);
`Samen.TestSandboxGuardTest` forbids the raw pair in any test file or emitted template (positive control, obsolete-
allowlist rule, non-vacuity). Suites green after the migration: samen_core 156 s, samen_web 113 s, demo 92 s,
driftwood 163 s, pawchart 76 s. Sabotages 587-593.

*Follow-up (issue #103).* The opposite leak: `jobs_starvation_isolation_test.exs` switched the pool to `:auto` in
`setup_all` and never switched it back. `:auto` has no owner whose exit ends it, so every later sync module ran on an
unsandboxed pool until the next `shared!/1` owner stopped (which resets `:manual`), and its Oban jobs committed. A
`TestSandboxTest` landing in that window failed all six setups: about 1 run in 40, depending on module order, which
the seed does not fix (so replaying the seed did not reproduce it). The module now runs its real Oban per test inside
a `shared!/1` owner (PG notifier: a sandbox never commits, so Postgres NOTIFY never fires). The one test that needs
committed rows (`vault_pitr_test.exs`, for `pg_dump`) uses `Samen.TestSandbox.auto!/1`, which registers the switch
back; the guard now also refuses a raw `Sandbox.mode(_, :auto)`. Sabotages 629-632.

**Deferred.** (a) A shared compiled-dependency cache for the gen probes (≈ half of each probe is dependency compile;
needs a soundness proof for compile-env differences between generated apps). (b) Cost-weighting of `modulo`
(mutation) shards and of the Actions `sabotage_changed` job (it starts cold: unknown items are priced at the old
rate). (c) The `demo`/`driftwood` PITR drill databases keep fixed names (no sabotage names them). (d) Item costs are
machine-local (`_ci/timings.json`); a committed seed table was not added (it would drift).

**Gate (P5).** The adversarial gate found, each reproduced mechanically:

| # | Finding | Fix |
|---|---|---|
| G1 | `SAMEN_ABBREV_REGISTRY` (read by shipped lib code at call time) silently redirected the SANCTIONED allocator: `SAMEN_ABBREV_REGISTRY=<a copy> mix samen.abbrev.reserve --host gatep5 --owner GateP5.Vertical.Thing --propose` printed `reserved gatep5/gvt -> …`, exit 0, the committed registry's SHA-256 unchanged and the row only in the copy — a stray export loses a reservation with no sign. | `path/0` honours the override only next to the companion `SAMEN_ABBREV_REGISTRY_GUARD=gen_probe_guard` (exported by `run_gen_probe` with `local -x`, for that probe's children only); set alone it RAISES (path, load, and an allocator write). Red path in `abbrev_registry_override_test` (four companion values, the stray file and the committed one untouched, positive control); sabotage 597; GENPROBE asserts the probe receives the companion. |
| G2 | The driver handed an inherited `GEN_PROBE_SHARED_REGISTRY=1` to every step, and the three probes are no longer `serial`: in shared mode a later-started probe snapshots the registry WITH an earlier probe's reservation and restores it into the committed file after that probe restored its own. Stub `mix`, probe A first, B 0.4 s later and finishing last: both `PASSED`, committed file left with A's row (`095caee6…` → `49246a5a…`). An inherited `SAMEN_ABBREV_REGISTRY` likewise checked every step's compile-time abbrev verification against another file. | `PROBE_SEAMS` (`GEN_PROBE_SHARED_REGISTRY`, `SAMEN_ABBREV_REGISTRY`, `SAMEN_ABBREV_REGISTRY_GUARD`) are stripped from every step environment, like the wrapper flags; GENPROBE 8 (driver run with all three exported; positive control: another `SAMEN_` variable passes through); sabotage 598. The T107 harness, which needs shared mode, does not run under the driver. |
| G3 | `Samen.TestSandboxGuardTest` matched only a literal `Sandbox.mode(` receiver with a paren-free repo: `alias …Sandbox, as: SQLSandbox`, an imported `mode(Repo, {:shared, …})`, `mode(repo(), …)` and `Repo \|> Sandbox.mode({:shared, …})` all passed. | a second pattern for exactly the spellings the first cannot see (a non-`…Sandbox.` receiver, a call-repo, a pipe), disjoint from it so sabotage 590 stays refutable (a first, broader version swallowed `Sandbox.mode(Repo, …)` too and this gate's own `pr` caught 590 going vacuous), never right after a backtick (it had flagged prose in `reveal_grant_property_test`'s moduledoc); five new positive-control spellings and the prose negative; sabotage 599. A tuple bound to a variable first is still not caught (no regex can). |
| G4 | (found validating the PR) A chunk kept on resume under a NEW slot id (re-plan `[1/9]` → `[1/6]`) was recorded in `last.json` but left in `state.json` under its old id: the verdict said `PASS 53/53` while `scripts/ci status` said `PASS — 52/53 done` with `NOT_RUN sabotage_changed[1/6]` — a contradiction an agent would have to investigate. All 71 patches had run (`last.json` PROCESSED sums to the selection). | the kept result is filed under its current slot id too; RECHUNK asserts `status` shows 16/16 done and no `NOT_RUN` (red against the old driver); sabotage 600. |

Checked and holding: the T107 interrupt harness (shared mode) 8 passed / 0 failed with the registry byte-exact; a stored
partition is keyed on (step, kind, the full item list) and a finished chunk is found by its full cache key (range, items,
inputs content, `@base`), so a changed selection or content cannot keep a chunk, and the accounting / PROCESSED checks are
untouched; NARROW's `!<app>/test/*_test.exs` is an fnmatch (`*` crosses `/`), no `*_test.exs` lives under any
`test/support`, and no lib/support module reads a test file at compile time; the workflow diff is only the two
`timeout-minutes` lines (pins, permissions and the `ci-pr` verify unchanged) and every matrix entry carries
`timeout_min` (pr 18 jobs, full 47). `Samen.TestSandbox` in `samen_core/lib` follows `Samen.RedPath` / `Samen.Factory` /
`Samen.MaskingCase` (no lib caller; it only acts when a test calls it).

Notes, not fixed: (N1) ecto_sql 3.14 refuses a second concurrent shared owner (`start_owner!` dies with
`:already_shared`) where the raw pair ignored `mode/2`'s return; two `async: true` modules use the helper
(`demo/test/e6_catalog_adoption_probe_test.exs`, `samen_web/test/samen/scopes/chat_catalog_adoption_probe_test.exs`), in
different apps, so they never overlap — a second one in the same app would fail loudly in `setup`, not share silently
(reproduced with a probe test). (N2) The timeouts of the two diff-scaled PR jobs follow history, not the selection:
`sabotage_changed` 60 min (observed 29.8) and `mutation_changed` 15 min (observed 0.9), while a broad kernel PR can select
far more (the whole watch-list is 6 nightly slices of ≤ 12.8 min). That fails closed (a red job, never a green one; it was
350), but it would block such a PR: derive these two from the selection at plan time. (N3) Unknown items are weighted at
`each` (64) lane-seconds and then discounted by the fitted share (0.31): with this machine's timings a chunk of unknown
patches holds 8 where the old policy planned 4 (est 285 s within the 300 s target, margin 1.39) — "unknown items keep the
old rate" is true of the weight, not of the wall-clock; an item far above 64 lane-seconds could overrun one call.

### 2.9 As built (P6) — the cold path: a sound compiled-dependency cache for the gen probes, diff-scaled Actions timeouts

Measured 2026-10-13 on the same 10-core dev machine with other sessions running (1-minute load 7-20 throughout; every
figure below is one run, so the ratios matter more than the seconds). Branch `feat/adr-053-p6-cold-path`, sabotages
601-607, driver cases SELTMO and GENDEPS.

**1. Where a probe's time goes.** One generated app (the deploy probe's shape), run alone at load 5-9, phase by phase:
`mix deps.get` 4-5 s · compile of the 62 HEX dependencies 61-78 s · compile of `samen_core` + `samen_web` (path deps)
8-12 s · compile of the app 3-4 s · catalog dump + API contract 0 s · the app's own `ci.sh` 21 s (≈ 120 s total). So
≈ 60% of a probe is third-party code that depends only on the generated `mix.lock`, the toolchain and the config the
dependencies compile under — not on the code the probe tests. Concurrently (three probes + the rest of `pr`) that
compile is what makes a probe 150-400 s.

**2. The cache (`scripts/gen_deps_cache.py`).** `Gen.compile_and_dump!` runs `seed` after `deps.get` and `store` after a
green `compile` when `SAMEN_GEN_DEPS_CACHE_HELPER` is set — which only `run_gen_probe` does (`local -x`; the driver
strips it from every step, like the registry seams), so `mix samen.gen.app` for a user is unchanged. Entries live in
`${XDG_CACHE_HOME:-~/.cache}/samen/gen_deps/v1/<key>/lib/<hex dep>` (≈ 70 MB each, 4 newest kept; `SAMEN_GEN_DEPS_CACHE=off`
disables, `=<dir>` relocates). Alternatives rejected: a shared `MIX_DEPS_PATH` checkout with per-probe `_build` still
compiles every dependency in every probe (the saving IS the compiled output), and caching all of `_build` would freeze
`samen_core`/`samen_web`, the code under test.

*Soundness, each proof mechanical (case GENDEPS, 63 assertions, ≈ 20 s, plus a live run):*
- (a) **Key.** sha-256 over: the generated `mix.lock` bytes (every package, version and checksum), the `mix_exs*.eex`
  templates, Elixir + OTP release + `OTP_VERSION` + architecture, `MIX_ENV`, the build-relevant environment (`MIX_*`
  except quiet/home/archives, `ELIXIR_*`, `ERL_*`, `REBAR*`, `CC`/`CXX`/`*FLAGS`), and the Application env of every hex
  dependency AS THE APP'S CONFIG SETS IT, printed by Elixir itself (`mix run --no-compile -e … Application.get_all_env`) —
  the compile-env question the P5 note raised (22 `Application.compile_env(:ash, …)` sites; the generated config sets
  `:ash`, `:phoenix`, `:opentelemetry`). GENDEPS: a changed lock checksum, a changed dependency config value,
  `ELIXIR_ERL_OPTIONS`, `CFLAGS`, another `MIX_ENV`, another Elixir/OTP (a fake `elixir` earlier in `PATH`) each give a
  different key; an unrelated variable, `MIX_QUIET` and the app's own name/directory do not (positive controls — so the
  three probes DO share one key: flagship, post and deploy printed the same `2c283ae1bcff…`). Sabotage 603 (config
  dropped from the key).
- (b) **Code under test is never cached.** Only names in the lock's `{:hex, …}` entries are stored or seeded, and `samen_*`
  is excluded even if it were listed; `samen_core`/`samen_web`/the app are path deps/the app itself, absent from the lock.
  GENDEPS: with `samen_extra`, `samen_core`, `samen_web` and the app all built, the entry holds exactly `jason telemetry`
  and a seeded app has no `samen_*`; an entry that names one is CORRUPT. Sabotage 605. **Live:** with a warm cache
  (`HIT … seeded 62 compiled hex dependencies in 0.6s`) an edit that breaks `samen_web/lib/samen/web/account_health.ex`
  makes `gen_deploy_probe` FAIL in 23 s with `Compilation error in file lib/samen/web/account_health.ex` — the path dep
  was compiled from source, not served; reverted byte-exact.
- (c) **Partial/corrupt entries fail closed.** An entry is built in `<key>.tmp.<pid>.<ms>`, gets a `MANIFEST`
  (sha-256 of every file, target of every symlink) and a `COMPLETE` marker holding the MANIFEST's digest, and is
  published by ONE `rename`; a temp dir is never an entry. Before a HIT the whole tree is re-hashed against the MANIFEST
  and the dependency set against COMPLETE and the lock. GENDEPS: a flipped byte, a deleted file, a stray extra file, a
  missing COMPLETE, a tampered MANIFEST, a foreign `samen_core` directory — each is reported `CORRUPT`, the entry deleted,
  nothing seeded, the probe compiles from scratch; a store with nothing compiled publishes nothing; a lock edited between
  seed and store is not stored. A failed compile never reaches `store`. Sabotage 604 (re-hash skipped). Any error inside
  the helper degrades to "compile from scratch" (exit 0), never to a wrong build.
- (d) **P5 untouched.** `run_gen_probe`'s registry snapshot/private copy/trap/scratch sweep are byte-identical; the helper
  adds three `local -x` lines. GENPROBE and the T107 interrupt harness stay green (see the closing `pr`).
- **Concurrency.** The first probe to miss `mkdir`s `<key>.lock` (owner = the probe's `mix` pid); the others wait up to
  420 s for the entry (a dead owner's lock is taken over, a live one is waited for, then the waiter compiles its own),
  seed from it and skip publishing. Entries are immutable per key, so there is no write-after-read hazard. Sabotage 606.
  `reads = scripts/gen_deps_cache.py` on the four gen steps puts the helper in their cache key (a change to the helper
  re-runs them); it is a `reads`, not an `inputs` edit, so patch 567's anchor is unchanged. Sabotage 607 (the guard
  stops arming it).
- **Actions.** The composite action carries `~/.cache/samen/gen_deps` with `actions/cache` (same pinned SHA) for jobs
  whose `only` names a `gen_*` step. It is transport only — entries are re-verified before use — and its key carries the
  ISO week because the generated app's lock resolves from hex at run time (nothing in the repo pins it), so a
  valid-but-aging cache is refreshed weekly instead of missing forever. Not validated on a hosted runner here (no
  push); the YAML parses and the pin/`${{ }}`-in-`run:` rules hold.

*Numbers (the three probes concurrently, `-j 3`, `--no-cache`; load noted):*

| run | gen_deploy | gen_post | gen_flagship | wall | load |
|---|---|---|---|---|---|
| before (no cache; first measurement) | 270.8 s | 302.8 s | 383.0 s | 383.5 s | 10-17 |
| before (`SAMEN_GEN_DEPS_CACHE=off`, same code) | 253.2 s | 283.7 s | 339.8 s | 340.3 s | 10-12 |
| cache COLD (empty; one probe compiles, two wait then seed) | 138.4 s | 179.8 s | 233.2 s | 233.7 s | 7-17 |
| cache COLD (second sample) | 171.9 s | 199.8 s | 265.2 s | 265.7 s | 11 |
| cache WARM | 69.4 s | 89.1 s | 141.6 s | 142.1 s | 10 |
| cache WARM (second sample, load 12) | 90.8 s | 140.5 s | 243.0 s | 243.8 s | 11-13 |

The seeding itself costs 0.6-0.8 s (62 dependencies, 70 MB, with re-hash). Cold-with-cache is already faster than
before because two of the three probes stop compiling; warm removes ≈ 60-75 s per probe at idle and more under
contention. What remains (flagship ≈ 140-240 s) is `samen_core` + `samen_web` + the app compile, the probe's own
`ci.sh` and its sabotages/boot checks — all code under test, uncached by design.

*Cold `pr` (`scripts/ci pr --no-cache`, deps cache emptied, 7 invocations, `-j 5`, load 10-20 from other sessions):* the
closing run's steps before the diff-scaled sabotage replay took ≈ 16 min of driver time (invocation 1 ended at 706 s with
`gen_flagship_probe` 410.8 s, `gen_post_probe` 264.4 s, `gen_deploy_probe` 57.4 s once the first two had published);
the old figure was ≈ 18 min with an empty selection. This branch edits the driver, so `sabotage_changed` selected the
whole driver-reachable set (5 chunks, 3.8-9 min each, 2,006 s) and the full `cumulative_s` was 3,139.6 s — not a
comparable cold-`pr` figure; the probes are no longer the long pole of the first 16 minutes.

**3. Diff-scaled Actions timeouts (Gate P5 N2).** `scripts/ci actions plan pr --selection --base <ref>` asks each
sharded, un-sliced step's own lister (`shard_list`/`shard_total`) how many items this diff selects and sets
`timeout = min(360, max(history, 5·ceil(2·selected·shard_each_s / 60 / 5)))` — twice the lane-seconds at the manifest's
conservative per-item rate (32 s per sabotage patch, 6 s per mutant; raised to 20 s for `mutation_changed` after a 74-mutant selection ran at 18.4 s each on Actions and was cancelled at the 15 min it had been sized to), never below the `actions_timeouts.tsv` value, never
over GitHub's 360. The PR workflow's `plan` job passes the PR base and now sets up the pinned toolchain (`mutate.sh
--list` runs the mutation engine); a lister that fails or has no count line REFUSES the plan (the job it sizes would fail
the same way). The plain `actions plan` (no flag) is unchanged. SELTMO: 3 selected → the 15 min floor; 100 → 110; 5,000 →
360; a larger history value (80) is kept for 10 selected and exceeded for 100; a missing count line → exit 2. Sabotages
601 (floor dropped), 602 (selection ignored). Checked on this repo: `scripts/ci actions plan pr --selection` prints the
real plan (empty selection → unchanged 60/15); the guard-vs-ordinary distinction in the PR text was not built — one
conservative rate per step, the 2x margin and the cap carry it.

**Deferred.** (a) The Actions side of the cache is wired but unproven on a hosted runner (it needs a push). (b)
`flagship`'s own remaining time (≈ 140-240 s warm under load) is `ci.sh` + sabotages; a second cache would have to
cover compiled `samen_core`/`samen_web`, which the probes must compile fresh — not attempted. (c) Cost-weighting of
`modulo` shards is still open (P5 deferred b). (d) A cache entry is trusted for what its own MANIFEST says; a
local attacker who rewrites an entry AND its MANIFEST is out of scope (same trust as `~/.hex`).

**Gate (P6).** The adversarial gate found the cache could serve a build a cold compile would not produce, each
reproduced mechanically on real mix projects (hex packages from the local hex cache, `HEX_OFFLINE=1`):

| # | Finding | Fix |
|---|---|---|
| G1 | The key hashed only the HEX packages' own Application env, but a dependency's macros also read OTHER apps' config at compile time. `plug` 1.20.3 built with and without `config :logger, compile_time_purge_matching: [[level_lower_than: :error]]` got the SAME key (`54c50415…`); the second app was seeded (HIT) and its `Elixir.Plug.Logger.beam` was the unpurged `1d554677…` where a cold compile of that same app gives `278d4ee5…`. Latent (the templates set only `config :logger, level:`), but a template change would ship it. | the key reads every configured app's compile-time config except the app itself and `samen_*`; GENDEPS (logger purge → another key); sabotage 610. |
| G2 | The key read the RUNTIME-merged env (`mix run` evaluates `runtime.exs`, which no compile sees): a `config.exs` value that `runtime.exs` overrides was not keyed — the compile changes, the key does not (and a `runtime.exs`-only edit re-keyed for nothing). | `Config.Reader.read!` of the config files (config.exs + imports, evaluated by Elixir); GENDEPS (runtime.exs alone keeps the key; config.exs under an override changes it); sabotage 609. |
| G3 | Variables a dependency's own build file reads were outside the `MIX_*`/`ELIXIR_*`/`ERL_*`/`REBAR*`/`CC…` prefixes: `localize`'s mix.exs switches its compilers on `LOCALIZE_NIF` (also `LOCALIZE_SQL_SQLITE_ICU`, `PLUG_CRYPTO_2_0`, `ECTO_*_PATH`, `ASH_VERSION`), and the key ignored them. | every variable a hex dependency's `mix.exs` / `rebar.config(.script)` names literally is keyed with its value, except `GITHUB_*`/`COVERALLS_*` (yamerl's rebar.config.script reads `GITHUB_RUN_ID` for coveralls; keying it would make every Actions run a miss); GENDEPS (a mix.exs variable → another key; `GITHUB_RUN_ID` → same key); sabotage 608. |
| G4 | A seed cut short (another key's `store` pruning this entry mid-copy — it is not locked while read — or a full disk) returned "ignored an error — compiling from scratch" but left what it had copied: with the entry deleted after 40 files, `plug` was left with 36 of 63 `.beam` files. Mix trusts a dependency dir whose `.app` and `.mix/compile.elixir_scm` are present (a seeded build shows `ok` in `mix deps`), so depending on copy order that is a half-built dependency mix never rebuilds. | the seed is all-or-nothing: on any error every dependency it copied is removed before the error is reported; GENDEPS (eviction during the 2nd copy → nothing seeded, exit 0); sabotage 611. |
| G5 | (found validating the PR) GENPROBE (a P5 case) counted `samen_ci_registry_private.*` in the SHARED `$TMPDIR`: this gate's `pr` re-ran `ci_selftest` and `samen_core` (which runs the case through `ci_driver_guard_test`) while the three real gen probes held their private copies — `… the private copy is removed — got [3], want [0]`, red in both steps and on the isolated rerun. One planted `$TMPDIR/samen_ci_registry_private.X` reproduces it (`got [1]`). Test isolation, not a guard defect. | the case runs the guard with a private `TMPDIR` and counts there; the planted file no longer counts, and the assertion still fails when the guard stops removing its copy (line 78's `rm` dropped by hand → `got [1]`; sabotage 564 still flips). |

Checked and holding: mix trusts a seeded dependency only through its `.app`/`compile.elixir_scm`, which come from a build of
the same lock bytes (checksums pin the tarballs), the same Elixir/OTP and, now, the same compile-time config and build
variables; none of the 62 cached dependencies builds a NIF or writes into `deps/` at compile time (the `priv`/`src`/
`include` symlinks are relative and resolve into the new app's own `deps/`), and their compile-time `System.get_env`
reads are all in build files (`crux`'s `SAT_SOLVER` and the OTel variables are read at run time); git and path
dependencies are not `{:hex, …}` lines, so never cached; a normal `mix samen.gen.app` never runs the helper (the variable
is set only by `run_gen_probe`, the driver strips it); `actions plan pr --selection --base <sha>` in a fresh clone with no
`deps/`/`_build` plans in ≈ 20 s (a watch-list edit selects 6 mutants), the pins, permissions and the `ci-pr` verify are
unchanged and every matrix entry carries `timeout_min`; the timeout formula is monotone in the selection, floored at the
history value, capped at 360, and refuses a lister without a count line.

Notes, not fixed: (N1) two waiters that both find a dead owner's lock can each delete the lock the other just took, so both
compile and one publish loses the rename — duplicated work, never a wrong entry (entries are immutable per key and
re-verified). (N2) A path dependency that overrides a hex package's dependency is not in the lock, so its source is not
keyed; the templates (keyed) declare only `samen_core`/`samen_web` and no override today. A dynamic variable name
(`System.get_env(var)`) in a build file is not seen. (N3) `deps_cache!` calls `System.cmd("python3", …)`, which raises
if python3 is missing — armed only under `run_gen_probe`, where the driver itself is Python. (N4) On Actions both gen jobs
save under the same cache key; the second save is refused, so whichever finishes first decides what is carried that week
(performance only), and a PR restores only caches its own runs or `main`'s nightly saved.

## 3. Red paths (each with a test; sabotage where it guards a property)

| # | Must fail when |
|---|---|
| C1 | a step is skipped by the budget/resume machinery but the run still reports PASS |
| C2 | a cached PASS is reused after one of its inputs changed (incl. an untracked file) |
| C3 | a failing step is cached |
| C4 | `quick` prints a PR-ready verdict |
| C5 | a flaky test turns a run green |
| C6 | `ci.sh` (wrapper) reports ALL PASSED while a step failed (the existing background-exit contract) |
| C7 | the N-lane corpus processes ≠ the selected patch count |
| C8 | `reanchor` rewrites a patch whose named tests no longer fail under it |
| C9 | the diff-aware selection misses an app that depends on a changed app |

P1 (as built): C1–C6, C9 are cases of `scripts/ci_test.sh` (real driver, fake manifests, ~60 s, no
DB), named in `samen_core/test/meta/ci_driver_guard_test.exs`; sabotages 496 (C1), 497–498 (C2),
499 (C3), 500 (C4), 501 (C5), 502–503 (C6), 504–505 (C9) each flip their named test; the gate's
506–507 (C1), 508 (C2), 509–510 (C6), 511 (EQUIV: declared tree-wide reads) and 512 (C3: a FAIL
evicts the cached PASS of the same content) likewise.
| C10 | counts in CLAUDE.md drift without `quick` failing |
| DOCS | CLAUDE.md or docs/ci.md names a `scripts/ci` subcommand or flag, a step id or a repo path that does not exist (P4), or the check resolves nothing |
| A1 | the Actions plan lets a step sit in no job, in two places, or be excluded without a reason |
| A2 | the Actions aggregate passes though a planned step did not run, ran twice, ran on the wrong base or another commit/tree, the plan is empty, or a job failed |
| A3 | sliced corpus: the slices' processed counts sum to ≠ the selected total (C7's Actions twin) |
| GENPROBE | a gen probe writes the committed abbrev registry, or a finishing probe deletes a concurrent probe's scratch dir (P5) |
| NARROW | a `*_test.exs` exclusion drops anything Mix compiles, or a narrowed step starts reading a test path (P5) |
| RECHUNK | a resume re-runs a chunk that already passed because the learned rate re-chunked the plan (P5) |
| COSTW | chunks ignore what each item cost, or the cost model plans a chunk shorter than one that ran / far past any that completed (P5) |
| TIMEOUT | an Actions job keeps a flat limit, or a timeout row drifts from its observation (P5) |
| SELTMO | a `--changed` job's timeout ignores its selection, drops the history floor, exceeds 360, or the plan survives a lister with no count (P6) |
| GENDEPS | the compiled-dependency cache is keyed on too little (incl. another app's compile-time config, a dependency's build variable, config.exs under a runtime.exs override), stores/serves `samen_*`/path deps, uses a corrupt or partial entry, leaves a seed cut short half-done, or is no longer armed by `run_gen_probe` (P6, Gate P6) |

P5 (as built): GENPROBE, NARROW, RECHUNK, COSTW, TIMEOUT (and C7's extension to the samen_core scratch databases) are cases
of `scripts/ci_test.sh`, named in `ci_driver_guard_test.exs`; the sandbox helper has its own tests
(`test_sandbox_test`, `meta/sandbox_shared_guard_test`); sabotages 564-596 (§2.9 "P5"), 597-600 from its gate (§2.9 "Gate (P5)").

P4 (as built): DOCS is a case of `scripts/ci_test.sh`, named in `ci_driver_guard_test.exs`; sabotages 554–563 flip it
(§2.9 "P4", 561–563 from its gate).

P3 (as built): C7, C8 and C10 (plus EST and SABNEW) are cases of `scripts/ci_test.sh`, named in
`ci_driver_guard_test.exs`; sabotages 531–553 flip them (§2.9 "P3", 550–553 from its gate).

P2 (as built): A1–A3 (and the gate's WAE) are cases of `scripts/ci_test.sh` (named in
`ci_driver_guard_test.exs`); sabotages 514–527 flip them (§2.9 "Actions").

## 4. Phasing (one PR each, all off `main`, none stacked; each phase gated adversarially)

| Phase | Content |
|---|---|
| P1 | Measure every step (cold + warm). Manifest, `scripts/ci` (quick/pr/full, budget/resume, cache, verdict digests, `_ci/last.json`, flake classification), `ci.sh`/`ci-fast.sh` as wrappers. C1–C6, C9. |
| P2 | **BUILT (PR #88).** GitHub Actions: `pr.yml` + `nightly.yml` (sharded corpus + mutation), caches, pgvector service; proven green on its own PR. |
| P3 | **BUILT.** Sabotage/mutation ergonomics: N-lane corpus, `sabotage new`, `sabotage reanchor`, `scripts/counts`. C7, C8, C10. |
| P4 | **BUILT.** CLAUDE.md "Suites / CI" + "Mutation gate" rewritten around the three modes (104 → 37 lines); `docs/ci.md`; `scripts/docs_check` (doc-drift guard, DOCS, sabotages 554–563); before/after numbers for a typical round (§2.9 P4). |
| P5 | **BUILT.** Follow-ups: gen probes concurrent on a private abbrev-registry copy + `*_test.exs` out of the probe/dialyzer keys; finished chunks survive a re-plan (persisted partitions); cost-weighted chunks with a fitted model; samen_core scratch DBs lane-suffixed; per-job Actions timeouts from observed runs; `Samen.TestSandbox.shared!/1` replacing the raw shared-sandbox pair (123 files + templates) with a guard. Sabotages 564-596 (§2.9 P5). |
| P6 | **BUILT.** The cold path: a content-keyed cache of the gen probes' compiled HEX dependencies (`scripts/gen_deps_cache.py`; `samen_core`/`samen_web`/the app always compile fresh) and Actions timeouts for the two `--changed` jobs sized from the diff's selection (Gate P5 N2). Sabotages 601-607 (§2.9 P6), 608-611 from its gate (§2.9 "Gate (P6)"). |

## 5. Consequences

- **+** A round costs `quick` (minutes); a PR costs `pr` (resumable, cached); the hours-long corpus
  moves to sharded nightly runs and to Actions on PRs.
- **+** Nothing about what a gate *proves* is weakened: same steps, same markers, same sabotages —
  the cache keys on content, failures never cache, flakes never pass, `quick` never claims PR-ready.
- **−** A manifest to maintain; a new step that forgets to declare its inputs could be over-cached.
  Mitigation: a step with no declared inputs is never cached, and `pr` in Actions is always cold.
- **−** Actions needs the pinned toolchain (Elixir 1.20.4 / OTP 29.1.1) + pgvector available on runners.

## 6. Out of scope

Rewriting the gates themselves; changing what any sabotage asserts; deploy/CD to a hosting
provider (the deploy layer stays operator-run); branch-protection settings.

## 7. Amendment 2026-12-15 — nightly slice counts and timeouts follow the measured cost

The nightly was red from 2026-11-25. `ci/actions_timeouts.tsv` still held its 2026-10 observations (watch-list 12.8 min,
corpus 17.4 min) while the work had doubled: the 6 watch-list slices (78 mutants each) already took up to 29.8 min under a
30 min limit, the 24 corpus slices (90 patches) up to 34.9 min under 35, and the watch-list then grew to 694 mutants and the
corpus to 2,151 patches, so slices 06 and 07 of the corpus (and 15, 17 on 2026-12-15) and all six watch-list slices were
cancelled at their limit. Slice counts are now 36 corpus slices (<= 60 patches) and 12 watch-list slices (<= 58 mutants), the
table rows were refreshed from the successful nightly jobs (watch-list 29.8 -> 60 min, corpus 34.9 -> 70 min), and the
ci-job action keeps `_ci/logs` of a job cancelled at its limit so per-target / per-patch costs can be measured next time.

## 8. Amendment 2026-12-23 — a pull request waits about ten minutes

A pull request waits for its longest job. Over 14 green pull request runs the wait was 18 to 65 min, and the longest job was usually
`gen_flagship` (16.0-23.4 min), then `sabotage_changed` (up to 16.9), `app_samen_web` (10.9-16.4) and `samen_core` (7.6-11.1). The same
checks now run in jobs of similar length:

- **The flagship probe has four parts**, each a step with a job (`GEN_FLAGSHIP_PART`). Its phases were already independent once the app is
  generated, and the release phase generates its own app. A part that needs the app generates it again (about 160 s on Actions); sharing one
  build between jobs would need an upload, a download and a proof that the tree is the same. Each part has its own app name, databases, port
  range and scratch directory. The probe declares the parts, a part fails unless exactly its phases ran, and `FLAGPARTS` ties the
  declaration to the manifest.
- **`samen_core` and `samen_web` are divided by test file over two jobs each** with the slice machinery the corpus uses, so `ci-pr` proves the
  union by count and `SUITESPLIT` proves it by name. Division by file, not by `mix test --partitions`: the count of files is known
  before the run, so a share that ran fewer fails. Off Actions the suites run whole (`shards_on_actions_only`).
- **`sabotage_changed` and `mutation_changed` are cut at about 480 s of planned work**, up to four jobs; the 1,800 s ceiling still adds more.
- **Short steps share jobs** (`small`, `verticals`, `dialyzer_core_adapters`, `gen_release`), so an ordinary pull request uses at most 18 matrix jobs
  of the about 20 runners that all pull requests share.
- **samen_web's PLT is cached by samen_core's source as well as by lock**, saved by the nightly only.

No step was removed and none runs less often: `scripts/ci list pr` names the same checks, with the flagship probe as four steps. More jobs
compile the same code, so the total runner time of a pull request rises by an estimated 8 min while its wait falls.

## 9. Amendment 2026-12-23 — a change runs its own share of the break-the-code checks before the merge, the rest after it

**Decision.** The owner moved the full break-the-code checks to after the merge and kept, for security code, the share of a change
before it. That share is what the change touches, not every check on the same file. The contracts:

1. Nothing disappears. Before and after together are the whole selection (`TIERSEL`), and the after-merge run replays all of
   everything merged since the last commit a green run covered (`MERGEDRANGE`). The nightly stays as it is: all patches, all mutants.
2. A deferred check is reported as deferred, by count and name, never as passed. The lister's count must equal what it names, and each
   Actions job must report what the plan announced (`TIERDEFER`).
3. What cannot be decided counts as the whole file and runs before the merge (`TIERREGION`): a statement of the module itself, a macro,
   a file that is new, gone or unreadable, a sabotage whose place cannot be found. A sabotage the change adds or edits always runs.
4. A change that alters the test a sabotage names runs that sabotage before the merge (`TIERTEST`), so an owning test cannot be weakened
   unseen. The rule reads the edit test by test and helper by helper, because one file can own several hundred sabotages.
5. A red, overdue, disabled or unreadable `after-merge` or `nightly` on `main` stops new merges (`MAINGATE`). The one exception is the
   label `repairs-main`, which is printed as an exception and does not cover an unreadable state.

The exact rules are in `docs/ci.md` section 7b.

**One rule for all code, no list of security paths.** A list was measured beside this rule: over the nine pull requests below, 2 of the
sabotages that run before the merge sat in code such a list calls ordinary, and no mutant did. That does not pay for a list, its lint
and its upkeep, and without one no path can be put in the wrong tier.

**Consequences.** Measured on the nine pull requests #255 to #263, with the committed rates, in minutes of runner time:

| Pull request | Sabotages by file | before the merge | after it | Mutants by file | before the merge |
|---|---|---|---|---|---|
| #255 | 193 (104 min) | 153 (82 min) | 46 | 0 | 0 |
| #256 | 19 (10 min) | 53 (28 min) | 2 | 0 | 0 |
| #257 | 156 (83 min) | 63 (34 min) | 98 | 168 (410 min) | 30 (57 min) |
| #258 | 21 (11 min) | 10 (5 min) | 12 | 0 | 0 |
| #259 | 22 (15 min) | 9 (5 min) | 13 | 0 | 0 |
| #260 | 108 (58 min) | 14 (8 min) | 96 | 0 | 0 |
| #261 | 58 (31 min) | 44 (23 min) | 17 | 0 | 0 |
| #262 | 251 (134 min) | 14 (7 min) | 238 | 310 (158 min) | 5 (2 min) |
| #263 | 139 (74 min) | 59 (31 min) | 94 | 231 (165 min) | 95 (52 min) |
| together | 967 (520 min) | 419 (225 min) | 616 | 709 (733 min) | 130 (110 min) |

Before and after add up to more than the selection by file, because of the owning-test rule and the change's own patches. #256 runs more
than its files select: it edits two helpers that 33 of the sabotages depend on. #255 stays large because it edits routers and macros,
which count as whole files. An after-merge run also replays what a pull request already ran, which is the price of a base that does
not depend on what a pull request ran.

**Together with section 8.** Only the share before the merge is cut into jobs of about 480 s, at most four of each kind; the after-merge
steps have no such target and keep the 1,800 s ceiling. Planned by `scripts/ci actions plan pr --selection` for the same nine pull requests, in
minutes of planned work without a job's setup:

| Pull request | #255 | #256 | #257 | #258 | #259 | #260 | #261 | #262 | #263 |
|---|---|---|---|---|---|---|---|---|---|
| Longest break-the-code job | 21 | 7 | 15 | 5 | 5 | 4 | 8 | 7 | 13 |
| All matrix jobs | 21 | 21 | 24 | 18 | 18 | 19 | 20 | 18 | 24 |

Sabotages 3620-3650 flip the six cases.
