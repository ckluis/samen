# CI for agents and humans — the reference

One driver (`scripts/ci`), one manifest (`ci/steps.conf`), three modes. Decision record and
measurements: `docs/adr/ADR-053-ci-as-an-agent-tool.md`. CLAUDE.md carries only the rules an agent must
not break; everything else is here. `scripts/docs_check` fails `quick`/`pr`/`full` when a command,
step id or `scripts/…` path named in this file or in CLAUDE.md stops existing.

Prerequisites: a local Postgres WITH the `pgvector` extension (`brew install pgvector`, or build 0.8.0
from source against your pg major) and the toolchain in `.tool-versions` (Elixir 1.20.4 / OTP 29.1.1;
the `toolchain` step fails on an older Elixir or OTP — raise the pin when you upgrade). Without pgvector
the samen_core suite fails at setup with a clear "pgvector not installed" guard message
(`samen_core/test/test_helper.exs`; ADR-043 §7.1/M3). The suites connect as `$USER`/`$PGUSER`; any role
name works, the role just has to exist (`psql -d postgres -c '\du'`). `node` must be on `PATH` too:
`samen_web/test/samen/web/confirm_interlock_test.exs` runs the served client script under it and fails with
"node is required for the app.js handler test" otherwise. `.tool-versions` pins only Elixir and Erlang, so node is not pinned
there; the GitHub Actions runners (`ubuntu-24.04`) ship a node, and no workflow step installs one.

## 1. Modes and verdicts

| Mode | Use it | Runs | Last line |
|---|---|---|---|
| `scripts/ci quick` | during a round | diff-aware vs `origin/main` (tracked diff + untracked files): only the apps your diff reaches through the dependency graph, plus the `always` steps (`toolchain`, `apply_check`, `counts`, `docs_check`) and `double_sweep` (keyed on the whole tree, so any diff selects it), plus `sabotage --changed` | `CI(quick): PASS 19/19 in 197.5s — NOT PR-READY — run: scripts/ci pr` |
| `scripts/ci pr` | before a PR | every step of the old `ci.sh` + `sabotage --changed` + `mutate --changed` vs the base, what the change edits: the rest is deferred to `merged` (section 7b) | `CI(pr): PASS 47/47 in 35.3s — PR-READY` |
| `scripts/ci full` | nightly / milestone | `pr` + the whole sabotage corpus + the whole mutation watch-list + `multinode` | same shape, `CI(full): …` |
| `scripts/ci merged --base <sha>` | after a merge, by `after-merge.yml` | every sabotage and watch-list mutant selected by what was merged since `<sha>`, deferred ones included (section 7b) | like `quick`, never PR-ready |
| `scripts/ci fast` | `./ci-fast.sh`'s subset | spikes, samen_core, samen_web | like `quick`, never PR-ready |

Only an unfiltered `pr` against an existing base prints `PR-READY`. `quick`, `fast`, any `--only`/
`--only-steps`/`--slice` run, and a `pr` whose base is missing print `NOT PR-READY` (with `--base X` the
verdict is `PR-READY (vs X)`). Step lines: `PASS <id> 12.3s`, `CACHED <id>`, `SKIP <id> (not affected)`
(quick), `FAIL <id> 48.1s`, `FLAKY <id> 20.0s (passed on rerun)`, `INTERRUPTED <id>`.

| Final line | Meaning | Exit |
|---|---|---|
| `CI(pr): PASS n/n in Ns — PR-READY` | everything planned ran green | 0 |
| `CI(pr): FAIL step=<id> (k/n) — see _ci/last.json` | a step failed; the digest above it names the failing tests, `file:line`, the assertion, and `_ci/logs/<id>.log` | 1 |
| `CI(pr): INCOMPLETE k/n — continue: scripts/ci resume` | the 540 s budget stopped it; NOT a failure and NOT a pass | 3 |
| `CI(pr): ERROR — …` | the driver itself broke (bad manifest, crash); `last.json` says `ERROR` | 2 |
| usage / environment error | e.g. `--require-base` and the base does not resolve | 2 |
| interrupted | SIGINT/SIGTERM; running steps are terminated | 130 |

`scripts/ci status` prints the last run (per-step lines + the verdict), `_ci/last.json` is the same in
machine-readable form (`deferred`: what each step left to the after-merge run, `verdict`, `final_line`, per-step `status`/`log`/`head`/`tree`). `_ci/state.json`
is the resume state. `_ci/` is gitignored; never commit it.

Every `SAMEN_CI_TEST_*` variable (`HOLD_LAUNCH`, `HOLD_KIND`, `HOLD_LIMIT_S`, `TERM_GRACE_S`, `KILL_LINGER_S`, `KILL_WAIT_S`) is a test-only seam of `scripts/ci_test.sh`; never export one. They change how the driver launches, stops and waits (a zero SIGTERM grace skips the traps that restore the tree), so none can alter a real run silently: a seam is honoured only together with `SAMEN_CI_SELFTEST=ci_test.sh`, which only `scripts/ci_test.sh` sets. Set without it, or with a value that is not a finite number of seconds >= 0 (or a `HOLD_KIND` other than `step`/`rerun`), the driver exits 2 at startup, before any step runs, naming the variable (`SEAMGUARD` case). The marker and every seam are stripped from every step's environment. `HOLD_LAUNCH` makes the driver hold a launched process before releasing it; it is bounded (60 s by default, then the driver fails naming it) and stops on Ctrl-C/SIGTERM.

After SIGKILL (the SIGTERM grace expired, or a member outlived its leader) the driver waits until the process group is GONE, not until the leader is reaped: a SIGKILLed grandchild stays a zombie until launchd reaps it, and under load that outlasted the driver. The wait is bounded (10 s: SIGKILL cannot be handled, so only a process in uninterruptible sleep outlives it); the leader is reaped on the same bound, never with an unbounded wait. Past the bound the driver says `process group N (<step>) is STILL ALIVE` (the group) or `leader of process group N (<step>) did not exit` (the leader) on stderr and keeps the group in `state.json` `running`, so the next invocation refuses to overlap with it. `TERM_GRACE_S`, `KILL_LINGER_S` (report the group and the leader alive this long after SIGKILL) and `KILL_WAIT_S` are the seams of the `KILLWAIT` case.

**The next run refuses with `step X from an earlier invocation is still running (process group N)` (or `may still be running (pgid N)`) and nothing of yours is running.** The record is a process-group id, and ids are reused: after a reboot, a crash or a long gap the number can belong to an unrelated process. Check: `ps -o pid,pgid,etime,command -g N` (or `ps -axo pid,pgid,command | awk '$2==N'`). If the members are this repo's `mix`/`beam`/step commands, wait for them or `kill -TERM -- -N` (then `kill -KILL -- -N`) and rerun. If the group is something else (or nothing is listed and the message was the permission variant), the record is stale: remove only that entry from `_ci/state.json` (the `running` object: delete the `"X": N` pair, or set `"running": {}`) and run `scripts/ci` again. Leave the rest of `state.json` alone: it is the resume state, and `scripts/ci resume` after a fresh run needs a fresh state anyway. Deleting `_ci/state.json` entirely also works but discards that resume state.

## 2. The round recipe

```
scripts/ci quick                  # after each change; fix what the digest names; repeat
scripts/ci pr                     # when the round is done; on INCOMPLETE:
scripts/ci resume                 # …repeat until  CI(pr): PASS n/n … — PR-READY
```

Every call is a single foreground tool call: the default budget is 540 s so it fits a 600 s ceiling. **An agent must
invoke every `scripts/ci pr`, `resume` and `full` call with a tool timeout of at least 600 s (600000 ms)**: each call
is budgeted to 540 s, and a harness's default tool timeout (Claude Code's is 120 s) kills it long before that, leaving
a half-run step and no verdict.
Never background a run and poll it, and never hand-segment `ci.sh`. A failing step prints its digest;
read that and `_ci/logs/<id>.log`, fix, re-run the same command — passed steps are CACHED, so you only
pay for what changed. `scripts/ci pr` re-keys on any edit, so the final run is the one on the tree you
will push (commit first, then run, or the tree changes between the run and the push).

`./ci.sh` and `./ci-fast.sh` are unbudgeted wrappers over the same manifest and print the legacy
`==> … PASSED` markers and `ROOT CI: ALL PASSED` / `CI-FAST: ALL PASSED`. They believe only a whole-mode
unfiltered verdict (`./ci.sh --only demo` never ends ALL PASSED). `SAMEN_SABOTAGE=1 ./ci.sh`,
`SAMEN_MUTATION=1 ./ci.sh` and `SAMEN_MULTINODE=1 ./ci.sh` add the opt-in tiers.

## 3. Options

| Option | Effect |
|---|---|
| `--budget S` | stop STARTING steps once the next one's `est_s` would overrun S seconds (default 540; `0` = no budget). The first step of an invocation always runs; a never-cached step (`dep_audit`) does not count as the first, so a resume always reaches the next step. |
| `-j N` | concurrent non-serial steps (default cores/2; **2** when `SAMEN_TEST_DB_SUFFIX` is set and non-empty, i.e. one of several parallel checkouts on one Postgres: the run prints one line saying so). An explicit `-j` always wins. Serial steps run alone. |
| `--only X[,Y]` | run only these steps or groups; never PR-ready. `--only-steps` takes step ids only (a step named like a group does not select the group). `--also X` adds an opt-in step outside the mode. |
| `--no-cache` | ignore cached PASSes (this run's own progress still resumes). |
| `--plan` | print what would run and what is CACHED; runs nothing, writes no state. |
| `--base REF` | diff base for quick, `--changed` steps and the double sweep (default `origin/main`). |
| `--require-base` | exit 2 when the base does not resolve (Actions uses it: a missing base must never read as a pass). |
| `--keep-going` | keep starting steps after a failure (default: stop at the first). |
| `--slice i/n` | the i-th of n balanced slices of every sharded step (the nightly matrix); each slice asserts `PROCESSED == its chunk`. |
| `--markers` | also print the legacy marker lines (the wrappers). |

Examples that exist and print a plan without running anything:
`scripts/ci quick --plan`, `scripts/ci pr --plan --only dialyzer`,
`scripts/ci full --plan --only-steps sabotage_corpus --slice 3/24`. `scripts/ci list pr` is the step
table (est, serial, group, locks); `scripts/ci list quick --apps` the apps quick covers;
`scripts/ci explain <step>` prints a step's expanded inputs, current cache key, whether it is CACHED,
and why quick would select it (try `scripts/ci explain counts`).

Budgeted long loops (the corpus, `sabotage --changed`, the mutation steps) are split into sub-steps
named `sabotage_changed[1/13]`; each must report exactly its chunk or it FAILS. A chunk is sized on
`max(shard_each_s, learned per-item rate)`; the replays also learn what EACH patch cost (`shard_cost`) and size
chunks by those lane-seconds through a fitted model (below), so a 35 s guard patch no longer prices a chunk of 3 s
patches. **A resume never discards finished work:** the partition of a (step, selection) is stored under
`_ci/partition/`; a finished chunk (a PASS in this run's state, or a cached PASS) stays exactly as planned — found
by its key, so a changed slot number (`[3/13]` → `[3/15]`) does not void it — and only the unfinished stretches
between finished chunks are re-planned at the current rate. Modulo shards (`mutation_*`) keep finished classes and
split only a class that outgrew `shard_target_s` (x % M == r-1 is the union of x % kM == r-1+jM) into at most as many
sub-classes as it has mutants, and a fresh plan never has more classes than mutants: a class holding no mutant is never a step
(`mutate.sh --shard r/m` rightly fails "selection is empty"; one in a stored partition is dropped, and an Actions `--slice`
past the last mutant is an "empty slice" PASS). Each sub-step
still reports exactly its chunk, no re-planned chunk outgrows the target (G10), and the chunks still sum to the
lister's count. `--no-cache` ignores cached PASSes (so nothing counts as finished unless this run did it).
Cost model (`ranges` steps with `shard_cost`): chunk wall-clock ≈ margin × (overhead + share × lane-seconds),
fitted to the last twelve passed chunks — only with ≥ 4 observations spread over half the largest, else the
prior (10 s, share 1) — never planning a chunk past 1.5× the largest lane-seconds seen to complete; the margin is
the worst observed wall-clock over its prediction. Measured here: ≈ 60 s lane start-up + 0.32 × lane-seconds.
A step may declare the FIXED cost of one invocation of its command (`shard_overhead_s`; `mutation_changed`: 50 s, the lint,
compile and baseline run of one `mutate.sh`). It is paid once per chunk: a chunk of n items is planned as overhead + n x
per-item, and the per-item rate is learned as (duration - overhead) / n. Without it a one-mutant chunk taught a rate of
overhead + each, the rate ratcheted up (it only comes down by a factor of 4) and a 28-mutant selection was planned as 26
single-mutant runs that took hours (`MUTOVH` proves the plan and the learned rate).
Unbudgeted (`--budget 0`, `./ci.sh`) the loops run as one command.

## 4. Cache semantics

- A step's key = hash of its `inputs` + `reads` content (tracked AND untracked-not-ignored files) +
  toolchain versions + the step's own definition + every behaviour-changing environment variable
  (`SAMEN_*` except the driver's `SAMEN_CI_*` seams, `MIX_*`, `ELIXIR_*`, `ERL_*`, `HEX_*`, `REBAR*`, `PG*`,
  `DATABASE_URL`, `DRILL_*`, `DRIFTWOOD_*`, `GEN_PROBE_*`, `LOG_LEVEL`). Same key and a recorded PASS →
  `CACHED`.
- Only a PASS is cached. A FAIL or FLAKY is never cached and EVICTS an earlier cached PASS under the same
  key. A step with no `inputs` and no `reads` is never cached; a step whose inputs changed while it ran is
  not cached; a step the driver signalled counts as INTERRUPTED whatever its exit code.
- `FLAKY`: a failing ExUnit test is re-run once in isolation (`mix test <file:line>…` in the step's
  `exunit_dir`). If it passes the step is labelled `FLAKY (passed on rerun)` and STILL fails the run — a
  flake is a bug to fix, not a pass. A failure with no `file:line` (a `setup_all`), or more than 25 of them,
  is not re-run and stays FAIL.
- Narrowed keys (P5): a step that never runs ExUnit on an app may declare `!<app>/test/*_test.exs` (an
  exclusion is global to the step). Only the four gen probes and the eleven `dialyzer_*` steps do — dialyzer reads
  compiled `.ex`, and the probes run `mix test` only inside the generated scratch app (gen_agent: its own emitted
  file). Everything Mix compiles (`lib/`, `test/support/`, `mix.exs`, `mix.lock`, `config/`, `priv/`,
  `test/test_helper.exs`) stays in the key, so a kernel `lib/` edit still re-runs them. `NARROW` in `ci_test.sh`
  proves the exclusion drops exactly the `*_test.exs` files and nothing Mix compiles, that no probe/guard/dialyzer
  script names a kernel test path, and that the driver honours it; it was also executed (all four probes and all
  the dialyzer steps PASS with every `*_test.exs` deleted).
- Tree-wide readers (the samen_core suite, samen_web's lint sweeps, the selection self-tests) key on the
  whole tree (`reads = **`), so in `pr` a docs-only change re-runs the kernel suite; `quick` gives the
  cheap path through `doc_tests`.
- `pr` in GitHub Actions never restores `_ci/cache`: it is always cold (`--no-cache`).
- PR-READY is relative to a base: with `origin/main` missing, `pr` still runs everything but says
  `NOT PR-READY: base origin/main is missing`, and a `@base` step (double sweep, `--changed` replays) is
  never cached without its base.
- Gen-probe dependency cache (P6) — a SECOND cache, below the step cache and not a verdict cache: each gen probe
  generates an app and compiles ≈ 62 hex dependencies, two thirds of its wall-clock. `scripts/gen_deps_cache.py`
  seeds the app's `_build/test/lib/<hex dep>` from an earlier identical build (after `mix deps.get`) and stores a new
  one after a green `mix compile`. Lives in `${XDG_CACHE_HOME:-~/.cache}/samen/gen_deps/v1/<key>/` (≈ 70 MB per key,
  the 4 newest kept; `SAMEN_GEN_DEPS_CACHE=<dir>` relocates it, `=off` disables it — a `SAMEN_*` variable, so it is
  part of the step key). The key is a sha-256 of the generated `mix.lock` bytes, the `mix_exs*.eex` templates,
  Elixir + OTP + architecture, `MIX_ENV`, the build-relevant environment (`MIX_*`, `ELIXIR_*`, `ERL_*`, `REBAR*`,
  `CC`/`CXX`/`*FLAGS`, plus every variable a hex dependency's own `mix.exs`/`rebar.config(.script)` names, minus
  `GITHUB_*`/`COVERALLS_*` run metadata) and the COMPILE-TIME config (config.exs + imports, read by `Config.Reader`;
  runtime.exs is not compile input) of every configured app except the app itself and `samen_*` — so a
  `compile_env` difference or a `config :logger, compile_time_purge_matching:` is a different key (Gate P6, ADR-053
  §2.9). It never contains `samen_core`, `samen_web` or the generated app — those are what the probe tests and compile from source every time (a `samen_web` edit with a warm
  cache still fails the probe; proven live in ADR-053 §2.9 P6). An entry is built in a temp dir, published by one
  rename, and used only after every file re-hashes to its `MANIFEST` (bound by a `COMPLETE` marker): a corrupt or
  partial entry is deleted and the probe compiles from scratch; a seed cut short (entry evicted mid-copy, full disk)
  removes every dependency it had copied. The first probe to miss holds `<key>.lock`; the
  others wait (bounded, 420 s) and then seed from it. A failed compile stores nothing. `GENDEPS` in `ci_test.sh`
  is the red-path harness. On Actions the same directory is carried by `actions/cache` (composite action
  `.github/actions/ci-job`, only for jobs that run a `gen_*` step; the key carries the ISO week because the generated
  app's lock resolves from hex at run time) — a transport only: the entries inside are re-verified before use.
- Do not suspect the cache before the log: `scripts/ci explain <step>` shows the key and what feeds it; to
  prove a result, `scripts/ci pr --no-cache` (or `--only <step> --no-cache`).

## 5. The manifest — `ci/steps.conf`

Python `configparser` INI (interpolation off, so `$` and `%` are literal), one stanza per thing,
continuation lines indented. **Unknown keys are an error.** The header comment of the file documents
every key; the ones you will touch:

| Key | Meaning |
|---|---|
| `[app NAME]` `path`, `deps` | the dependency graph quick uses; `app:NAME` in `inputs` expands to NAME's dir plus every transitive dep's dir minus that dep's `test/` |
| `[group NAME]` `marker` | a group of steps for `--only` and the wrapper markers |
| `cmd`, `cwd` | bash command (`set -euo pipefail`), working dir; exported: `REPO_ROOT`, `CI_MODE`, `CI_STEP`, `CI_BASE`, `CI_BASE_SHA`, `CI_MERGE_BASE`, `CI_SHARD_ARGS` |
| `modes` | any of `quick fast pr full` |
| `inputs` | patterns deciding quick selection AND the cache key: `dir/`, globs (`*` crosses `/`), exact paths, `**` (whole tree), `app:NAME`, `!pattern` (exclude), `@base` (key on the base too) |
| `reads` | extra patterns that feed the cache key only (files read at runtime outside the app) |
| `always` | `1` = quick selects it whatever the diff |
| `serial` | `1` = runs alone, in manifest order (anything touching shared files: source patches, probe files) |
| `locks` | resources steps must not share concurrently (`dir:<cwd>` is implicit for non-root cwd; add `db:<name>` per database) |
| `est_s` | measured seconds; the scheduler plans with `max(est_s, last observed)` (`_ci/timings.json`) |
| `group`, `actions_job`, `actions_skip` | Actions job placement (below); `actions_skip = <reason of at least 12 characters>` excludes a step and is printed in every job summary |
| `marker`, `marker_if`, `skip_marker`, `echo_log` | legacy wrapper output |
| `exunit_dir` | enables the FLAKY rerun |
| `shard_*`, `unsharded_cmd` | split a long loop into budget-sized sub-steps (`shard_list` prints the lister's raw output; `shard_total` is a regex for the lister's own count and must match exactly once) |
| `shard_cost` | `ranges` only, optional: ONE regex with two groups (item name, seconds) read from a PASSED chunk's log; chunks are then cost-weighted (§3) |
| `superseded_by` | drop this step when a named step is also planned (the corpus covers `--changed`) |

**Add a step** (worked example): a new lint script that reads `samen_web/lib`:

```ini
[step foo_lint]
cmd = bash scripts/foo_lint.sh
modes = quick pr full
inputs = scripts/foo_lint.sh samen_web/lib/
est_s = 5
group = preflight
```

Then check it: `scripts/ci explain <your step>` (the inputs expand to files; quick selects it for the right
diff), `scripts/ci pr --plan --only <your step>`, and `scripts/ci actions plan pr` (it FAILS, naming the
step, if the step is in no Actions job — `group` is what places it). **Inputs discipline:** list every
path the step reads, including tree-wide scans of other apps; an undeclared read means a stale CACHED
PASS over a real regression (this bit samen_web's lint sweeps once). When unsure use `reads = **`. Add the
script's own path to `inputs` and to `ci_selftest`'s inputs if it has a self-test.

## 5b. Running one project by hand, and dialyzer

`cd samen_core && mix test` (test_helper owns the DB lifecycle); `cd samen_web && mix test` (an alias sets up
the scratch DB); verticals and demo: `MIX_ENV=test bash ci.sh` in their directory (the full verifier
gate). CI compiles with `--warnings-as-errors` and a framework/adapter `lib/` warning fails (a path dep's
warnings never fail a dependant's compile, so each project's lib is compiled by its own step) — keep zero warnings.

The read-scope lint (`Samen.Lint.ReadScope`: a direct `authorize?: false` read with no `org_id`/`id` narrowing returns every
org's rows) runs in every host and every generated app as the `ci.sh` step `mix samen.verify.read_scope --max-sanctioned N` over that
app's own `lib/` (the `demo`, `driftwood` and `pawchart` steps, the generated-app probes); `samen_core` and `samen_web` run no such
step — their `lib/` is covered by the five-tree sweep in `samen_web`'s suite, which also covers the three verticals. An unreadable or
unparseable file, a subdirectory it cannot list, a missing or empty source dir, a positional argument, and more sanctioned reads
(`# authz-scope:` markers, one per read) than the pinned ceiling fail it. Run it by hand from any app: `mix samen.verify.read_scope`.

The catalog-meaning verifier (`mix samen.verify.catalog_meaning`, `Samen.CatalogMeaning`) runs in `demo`, `driftwood` and `pawchart` as
`ci.sh` step 1c, right after the `schema.dict.json` drift check. It fails when a catalogued table or field has no description, or a
present one is low quality (trimmed, at least 3 words, at most 300 characters, no TODO/TBD/FIXME or `vt_`, not a restatement of the
name), and on bad synonyms (1-40 characters, unique within a resource, never another field's name or label, and, across the app's
tables, never another table's label, name or synonym; a framework synonym gives way to a table of the app's own) or bad units. It reads compile-time metadata only and needs NO database, so it
sits before every DB-backed verifier. It fails closed: zero resources, or a resource whose meaning it cannot read, is a violation.
The check is strict in `demo`, `driftwood` and `pawchart` and in a new app: any undescribed table or field fails it. An app that adopts the
verifier with undescribed tables of its own writes `<app>/catalog_meaning.baseline` once with `--init`: a sorted list of the undescribed
`table_name` and `table_name.logical_name` entries under a `# ceiling: N` header equal to the count. The undescribed set must EQUAL the
list, so a new undescribed entry is a violation there too, and so is a described entry that is still listed, until
`mix samen.verify.catalog_meaning --shrink` takes it out. With the last entry `--shrink` removes the file, and the check is strict from then on.
A file does not come back: `samen_core/test/catalog_meaning_ratchet_test.exs` compares each host with the merge base
(`Samen.CatalogMeaning.Baseline.ratchet/3`; a missing merge base fails under `CI`, as for the swallow ceilings) and refuses a baseline that
the merge base does not have, or one that gained an entry or a higher ceiling.
The generated `ash_paper_trail` Version tables (`cbl_block_versions`, `cpg_page_versions`, `cpt_post_versions`) have no author, so
`Samen.Transformers.VersionMeaning` describes them.
The test also fails a `catalog_meaning.baseline` under an app that is not in its host list, and pins the exact `ci.sh` line
`mix samen.verify.catalog_meaning` (whole, uncommented, no `|| true`, no `--baseline`) after the dict drift step in each host. A baseline would be inside
each host step's `inputs = app:<host>`, and the ratchet test is inside `samen_core`'s `reads = **`, so a cached PASS cannot survive one.
`samen_web` has no domains of its own and no step.

Dialyzer (`scripts/dialyzer_gate.sh [app…]`, the eleven `dialyzer_*` steps, one at a time, 2-3 GB each):
any warning not in that project's `.dialyzer_ignore.exs` fails, and so does an UNUSED ignore entry. Every
entry says why it is a false positive or deliberate code; fix a new warning or add it WITH its reason,
never a bare entry. PLTs live in `*/priv/plts/` (gitignored — never commit them; #77 once did). A path dep is
invisible to dialyxir's lockfile hash, so samen_web keeps samen_core IN its PLT and the script rebuilds it
when samen_core's source hash changes (~95 s); the other eight keep the framework OUT of their PLT and
ignore `Samen.`-scoped unknown calls. Cached runs are ~8 s per project; a first build ~2 min. The adapters whose configuration and
package versions are those of samen_core share one build directory (`samen_core/_build/dialyzer_adapters`), so a change of the kernel is
compiled once for them: about a minute for the first, 10 to 20 s for each other one. `samen_anthropic` locks newer packages and has its own.

The old `ci.sh` order (spikes → samen_core → AI tier → adapters → gen probes → sabotage → app gates) is now
the manifest's: parallel DB-isolated steps first (the flagship/post/deploy gen probes among them: each writes only
into the app it generates, which has its own abbrev registry, and `scripts/gen_probe_guard.sh` proves the framework's
unchanged), then the
`serial` steps (`gen_agent_probe`, which writes a scratch scope into `samen_core/lib` + `test`, selection self-tests,
`--changed` replays) as a tail. Markers are the same set in a different order.

## 5c. The journey check — the generated app's signed-in journey

The generated app's signed-in journey is walked over HTTP with sign-in enforced, and every step must pass. It is part of the `gen_flagship_app` step (no step of its own): after the probe's first boot, the generated
web + API app is booted a second time on a scratch port with a real database pool and the tenant-auth gate ARMED, as
production runs it, and `samen_core/priv/gen_app_journey.exs` drives it with `:httpc` (no redirect following, one cookie jar
per person: anonymous, owner, teammate, operator; CSRF tokens read from the pages). It never calls a kernel auth function to
get past a step: whatever a person does in it, a person could do through the app's own pages. The only runtime overrides it
applies are the endpoint's server flag and port, the repo pool, the key directory and the gate; it prints them at start, and it
refuses to run when a mail-delivery override is present. A journey that cannot start, exits non-zero or ends without its
verdict line fails the probe.

The steps are five strands, each an ordered list defined once in `Journey.Steps.order/0` (the script, the probe, the ratchet
test and the self-tests all read it from there): `tenant` (t0 to t14: anonymous sign-in redirect, sign-up, verification mail,
resend, verify, sign-in, landing, onboarding wizard, invite, teammate, org isolation, operator console refused, sign-out),
`operator` (o0 to o4), `crawl` (c1 to c2: every link and form action of every signed-in page, the websocket upgrade),
`record` (r1 to r5: the generated record screen, masking, reveal) and `people` (p1 to p4: a role changed and a person removed on
the members page, the owner's own password changed, the removed person's data exported and erased). Every request asserts its status, its `location` and
text that proves the page. A step that cannot run (it crashes, returns no context, or needs something an earlier step did not
produce) is a failure, never a skip.

**The frontier.** Every strand is complete, so there is no frontier file and every step must pass. The mechanism stays for its rules
and their tests: a file `samen_core/priv/gen_journey_frontier.exs` declares, per strand, the first step that does not pass today
and the text its failure must contain (`{:t3, "reason text"}`), or the step of another strand that stands in front of the whole
strand (`{:blocked_by, :t7}`), or `:complete`. Every step before a frontier must pass; the frontier step must fail with the
declared reason; steps after it are listed as `NOT YET REACHABLE` with a count and are not run. A frontier step that passes
fails the run ("move the frontier"), and so does one that fails for another reason. The last line of the journey states, per
strand, the steps passed, the frontier step and the steps not yet reachable. With no frontier file every step must pass.

**Strict mode.** `JOURNEY_STRICT=1` ignores the frontier and requires every step to pass; with
no frontier file that is what every run does. Run it by hand (from the checkout root) with
`JOURNEY_STRICT=1 REPO_ROOT=$PWD bash -c 'source scripts/gen_probe_guard.sh; run_gen_probe "priv/gen_app_flagship_probe.exs" "flagship"'`.

**Moving a frontier.** A change that makes a step work runs the probe, sees `step t3 PASSED but the frontier declares it
fails`, and edits `gen_journey_frontier.exs` to the next step that fails and the text its failure now contains (the step's own
assertion is already written; nothing is invented). A frontier may only move forward: the ratchet test
(`samen_core/test/meta/gen_journey_ratchet_test.exs`, merge-base discovery like the catalog-meaning ratchet) refuses a strand
declared at an earlier step than at the merge base and a strand the merge base declared that disappears; a finished strand is
declared `:complete`, and the file is deleted when every strand is (it was, and the ratchet refuses its return). Its rules and the runner's are proven by
`samen_core/test/meta/gen_journey_test.exs`, each with a sabotage.

**What it proves, and what it does not.** The real Bandit stack, the cookies, CSRF, the dead-render gate, the controllers and the
database. Not the JavaScript client or connected-mount behaviour: every journey-critical action is walked through its no-JS form
POST. One source flip runs in the probe: the generated router's `samen_auth_routes(...)` line is removed and the journey must
turn red at t0; the router is restored byte-exact.

## 5d. The container drill of the key store

`kms_container_drill` (`scripts/kms_container_drill.sh`, modes `pr` and `full`, its own Actions job) runs the key store commands
an operator copies from `docs/upgrade/from-v0.1.0.md` (steps A9, B23 and B24) and from the generated deploy runbook, on Linux.
The commands stand between `<!-- drill:kms-container:<name> begin -->` and `end` markers. The drill reads them from both
documents, requires the same commands in both once the placeholders are filled in, builds the generated `Dockerfile` of a freshly
generated `--deploy` app, starts a throwaway Postgres with TLS, and runs each command as written:

- create on a new volume (refused while the volume is root's; 32 bytes, mode 0600, the app's owner; a second create is refused);
- migrate, first operator, first account, start, `/healthz` and `/readyz`, and the copy a running release writes;
- copy-in of keys another user owns, then the check; the same copy-in without its owner change must be refused, naming both uids;
- the bind command: already bound, another key store, a database without a binding (dry run, then the count);
- the rules only Linux shows: the container's own file system, a tmpfs, another `--user`.

A new or changed command goes between the markers in both documents; a placeholder the drill has no value for fails it. The step
needs a container runtime and fails without one, so a local `scripts/ci pr` needs Docker (or `colima start`) running.
`samen_core/test/kms_container_drill_test.exs` proves the rest everywhere: the documents agree, the images are pinned by digest,
and the drill catches every defect planted in a model of Docker (`scripts/kms_container_drill_test.py`). Generated passwords and
the endpoint secret are redacted from its output, and the keys live only in volumes the drill makes and removes.

## 5f. An app outside this tree, and a release

`gen_tag_probe` (`samen_core/priv/gen_app_tag_probe.exs`) puts the packages into a git repository of its own, tags them there as `v1.0.0-rc.1`, and generates an
app on that tag (`mix samen.gen.app --tag`, ADR-062 section 5) in a directory outside this tree. The app compiles, `mix.lock` has the commit of the tag, and without the row
of its resource in its own registry it does not compile. Then the probe does what the `COPY` and `RUN` lines of the app's `Dockerfile` say, in an empty directory,
and asks the release for its version. **What it does not prove:** a build in a container, and a repository that asks for credentials.

`scripts/release_check X.Y.Z` says whether a commit is ready to be tagged. It is no step: a person runs it before the tag, on `main`, after a green
`scripts/ci full` or nightly run of that commit. `samen_core/test/meta/release_scripts_test.exs` tries every reason it has.

## 5e. The drill of the managed key store

`samen_core/priv/gen_app_key_store_probe.exs` generates an app with `--deploy --key-store database` (ADR-057). `GEN_KEY_STORE_PART` picks
a half, and each half is a step in `pr` and `full`:

- `gen_key_store_app`: the app passes its own `ci.sh`, `mix samen.verify.kms_store` included, and so does a `--headless` app on the
  managed store. It is the one step that runs the gate of a headless app to its end.
- `gen_key_store_drill`: a production release of the app, through its binary alone, against a throwaway Postgres with TLS. It is refused
  without a usable master key, and then starts; a person is erased after a dump, the dump is loaded into another database, the start
  there is refused until the line `kms.after_restore` prints has run, and the person is unreadable afterwards; the master key is changed
  beside the serving app and both keepers show their copies; the keys of a second database move in from a key directory and back.

A line that a command prints for the operator is run as printed. The drill fails when the backup does **not** hold the erased person's
wrapped key: it would then prove nothing. **What it does not prove:** a restore to a point in time, a replica that takes over, and what a
managed provider lets a role read.

## 5f. The rehearsal of the upgrade

`upgrade_rehearsal_first` and `upgrade_rehearsal_second` (`scripts/upgrade_rehearsal.sh first` and `second`, mode `full`: every night, one
Actions job each) follow `docs/upgrade/from-v0.1.0.md` on two old apps, up to the tree of 0.9.0:

- `first`: an app as the generator of the tag `v0.1.0` makes it, with rows in every table. Every step that applies, the production day, sign-in,
  an API key, reveal, export, erase and the audit chain, the release before on the migrated database, the way back from the backup and forward
  again, and the managed key store in both directions.
- `second`: an app of 2026-12-23 with passwords, sessions and stored workflows. Steps D28 to D70 while a visitor asks a page the whole time, then back and forward.
  At its end it follows `docs/upgrade/from-v0.9.0.md`: with the site up, back and forward again (`scripts/upgrade_rehearsal/newest.py`), and then, with the site down, the end of the earlier engines.

`docs/upgrade/from-v0.1.0.md` leads to 0.9.0, so both follow it on the tree of that release (`nine` in `scripts/upgrade_rehearsal/lib.py`). What this tree changes is met in the last part of `second`.

Both end with a second day, on which Billing and Support become one (D80 to D83, `scripts/upgrade_rehearsal/books.py`): what the dry run refuses, the operator's pages before and after, a customer that
moved, the way back and forward again.

The second app then goes on from 0.9.0 to the tree of the run by `docs/upgrade/from-v0.9.0.md`: the migration refuses a workflow that is not converted and changes nothing,
0.9.0 starts again, and after the workflow is gone the columns go and the app runs. The tree of 0.9.0 is the tag `v0.9.0`; until it is there, the commit
`BEFORE_THE_TAG` of `scripts/upgrade_rehearsal/lib.py`.

Each builds its old app from the clone's history, works on copies of the trees with a Postgres of its own (`initdb`, `pg_ctl` and pgvector are
needed), and prints the time of each phase and whether the site was down in it. A step added to groups A to D of either guide fails
`samen_core/test/upgrade_rehearsal_test.exs` until `scripts/upgrade_rehearsal/first.py` or `scripts/upgrade_rehearsal/flow.py` does it, or `NOT_HERE` says why it does not apply.
`SAMEN_REHEARSAL_KEEP=1` keeps the directory of a run.

## 5g. The suites with row-level security on

An app may let Postgres hold the line between organizations too (ADR-066). It is off unless asked for, so the gates run with it off, and the suites run once more with it on: `rows_demo`, `rows_driftwood` and `rows_pawchart` in `pr`,
`rows_samen_web` and `rows_samen_core` in `full`. By hand, in the app's directory: `SAMEN_ROW_SECURITY=1 mix test`. The database user is then one the policies bind. A test itself reads and writes the rows of every organization; what it
calls of the app does not, so a page or a job that does not say whose rows it works on finds none, and the log has a line `row security: <table> is read or written without naming whose rows` with the place in the code.
A line that says "gives only those without an organization" may be right: those rows belong to nobody.

## 6. Sabotages

A sabotage is `scripts/sabotages/NNN-slug.patch`: a header (`# SABOTAGE:` why, `# APP:`, `# TEST_FILES:`,
`# MUST_FAIL:`) and a `git diff` that breaks a guard. The harness applies it, runs the TEST_FILES in APP,
requires the NAMED tests (`MUST_FAIL`, a LITERAL substring matched with `grep -F` — never interpolated
with `#{…}`) to fail, reverts, and verifies a SHA-256 byte-exact restore. A patch that no longer applies
is a guard with no red: re-anchor it, never delete it.

**New sabotage — `scripts/sabotage new`.** Order matters (this is the ADR-052 accident made impossible):

1. `git add` the files holding your REAL change (the fix the sabotage is about).
2. Edit the lib file(s) in the working tree with ONLY the sabotage, unstaged.
3. `scripts/sabotage new <slug> --app samen_core --test-file test/foo_test.exs --must-fail "literal test name" -- samen_core/lib/samen/foo.ex`

The patch is the diff of the named files against the index; the files are restored from the index.
It is kept only if: every `--must-fail` is literally in the test files; header lint and
`git apply --check` pass; it ANCHORS (`scripts/double-sweep.sh --base origin/main` must say ANCHORED — a
patch that would fire in both baselines tests nothing this branch added, so the tested code or test must
be NEW in your branch); `scripts/sabotage.sh --range N-N` flips the named tests and restores byte-exact
(a compile/migration breaker is refused); and the baseline is green with the sabotage removed. On any
refusal the patch is deleted and the tree is as it was, your sabotage edit included. Unstaged work in a named
file that the tests do not exercise cannot be told apart from the sabotage, so the files' pre-command bytes
are always kept in `<git-dir>/samen-sabotage-new/<patch name>/` and every captured line is printed — read
it. Before the replay (the guard tests check the counts against the patch directory) it snapshots every file
`scripts/counts --files` lists and runs `scripts/counts --write` and `scripts/counts --write --docs`; on a refusal
it restores them byte-identical. The patch is left untracked, so `git add` it and the count files `git status` shows. Options: `--number`, `--description`, `--base`. `scripts/sabotage new --help`
is the full text.

**Refused at build time — `scripts/sabotages/BUILD_REFUSED.tsv`.** A mutation that a named compile-time rule refuses
(a `DslError` from a transformer, e.g. `Samen.Reveal.ProbeGuard` on a reveal action that takes an identity argument)
cannot flip a test: the build never reaches one. The refusal is the kill, and the harness says so only for a patch listed
in the ledger (`patch`, `required substring of the compiler output`, `reason`; the substring is the rule's own message,
never "error"). A listed patch whose build is refused with the substring is reported `KILLED (build refused: …)` and counts
as a pass (still restored byte-exact); refused without it is a WRONG REFUSAL; a build that succeeds is a STALE entry
(the rule no longer refuses it) and fails whatever the tests do. An unlisted patch whose build is refused fails as ever —
there is no global leniency for compile errors — and an entry naming a missing patch, an empty substring or reason, or a
patch listed twice fails at the start (`scripts/sabotage_lint.sh`). `sabotage reanchor` replays through the same harness,
so it honours the ledger; `scripts/sabotage-lanes.sh` runs `sabotage.sh` per lane, so do the lanes. A shipped patch keeps
its name, header and mutation: re-anchor its hunk and list it, never swap the mutation.

**Drifted patch — `scripts/sabotage reanchor <n…>`** (or `apply_check` failing): 3-way merges each
section against the current tree, proves the named tests are green without it and flip with it, and
rewrites it with a byte-identical header. It REFUSES (original untouched) on a conflict, missing pre-image
blob (history rewritten), create/delete/rename patch, vanished named test, red baseline, a candidate that
no longer flips or breaks the compile, or a patch outside `scripts/sabotages/`. No two patches share a number: the lint
refuses the second. When refused, a shipped patch is written again by hand, never deleted: make the same mutation as a real edit
of the new code, put its diff below the patch's header in place of the old one, and run

**`scripts/sabotage reauthor <n…>`**, which proves it and never edits the patch: the header is the committed one byte for byte
(at HEAD and at the merge-base with `origin/main`), the patch applies, its named tests fail under it, and the tree comes back
byte-exact. `REAUTHOR` in `scripts/ci_test.sh` tests each refusal.

**Replaying.** `scripts/sabotage.sh` (filters compose as an intersection; repeating one flag is an
error; a FILTERED run certifies only its subset; the header preflight still lints ALL patch headers): `--app`, `--not-app`, `--range lo-hi` / `--from`/`--to`,
`--touching <path>…`, `--changed [<ref>]`, `--shard i/n`, `--list`/`--dry-run`. `scripts/ci pr` already runs
`--changed`. The full corpus (hundreds of patches; a few are 60-second guard patches) is `scripts/ci full`
or `SAMEN_SABOTAGE=1 ./ci.sh`.

**Lanes — `scripts/sabotage-lanes.sh [--lanes N] [--working-tree] [selection flags]`.** The replay as N
concurrent `sabotage.sh --shard k/N` lanes, each in a git worktree under `.git/samen-lanes/<key>/<b|c|d…>` (`<key>` = first 12 hex of the SHA-256 of the
checkout's physical path, so two checkouts of one repository never share a lane tree) with
its own databases (`SAMEN_TEST_DB_SUFFIX`, each app's `config/test.exs` appends it; lane k>1 uses the
inherited suffix + `_scratch_lane_<k>`, never `_lane<k>`, which a builder checkout exports for itself). Default N = `min(cores/2, RAM GB/3, free Postgres connections/22, 8)`,
never more than selection/12; `SAMEN_LANES=N` overrides (`1` = plain harness). It refuses a dirty tree
unless `--working-tree` syncs your edits into every lane (the driver passes it). It FAILS unless every
lane exits 0 with `PROCESSED n of n`, and the SELECTED and PROCESSED sums equal the selection.
A patch that does not do what it claims fails the run and does not end it: `sabotage.sh` replays the patches after it and ends with
`SABOTAGE HARNESS: FAILED PATCHES (k of m): …`, which the lanes sum up and the driver's digest prints first. Only a patch that does not apply
or a tree that is not restored byte-exact ends the run at once (`SABGOON` in `scripts/ci_test.sh`). In the
driver: locally `sabotage_changed` and `sabotage_corpus` use lanes; with `GITHUB_ACTIONS` set, or
`SAMEN_LANES=1`, they use the plain harness (each Actions slice is already a runner).

**Parallel checkouts (lanes of the machine).** Several checkouts of this repository may run gates at once on one machine and one
Postgres (100 connections); each exports `SAMEN_TEST_DB_SUFFIX=_laneN`. The tools size themselves for it: with a non-empty suffix
and no explicit `-j`, `scripts/ci` runs `-j 2` (and prints that it chose so); with a non-empty suffix and neither `--lanes` nor
`SAMEN_LANES`, `scripts/sabotage-lanes.sh` (so `sabotage_changed` / `sabotage_corpus`) runs ONE lane, the plain harness. An explicit
`-j` / `--lanes` / `SAMEN_LANES` wins in both. Do not `git fetch` while a gate runs in any worktree of the repository: the worktrees
share `refs/remotes/origin/main`, and a self-test that sees it move reports `SELF-TEST ESCAPED INTO THE REAL REPO` (rerun).

**Double sweep.** `scripts/double-sweep.sh` (the `double_sweep` step) is the cheap, no-DB half: (a) ANCHOR —
each NEW patch must apply-fail or name a missing test against a pristine archive of the base; (b) DISARM —
every shipped patch must still `git apply` on the tree about to ship. `apply_check`
(`scripts/sabotage_apply_check.sh`) additionally requires every patch to `git apply --check` on the working
tree: a patch that fails in BOTH baselines is "pre-existing" to the double sweep by design, so without it a
patch that stopped applying would be a guard with no red (issue #53). Neither replaces the replay.

**Driver red paths.** `scripts/ci_test.sh [CASE…]` (the `ci_selftest` step) holds the driver's and the CI
tooling's own red paths (C1–C10, A1–A3, SABNEW, DOCS, ESCAPE, …), each with a positive control, and each case is a named
test in `samen_core/test/meta/ci_driver_guard_test.exs` so a sabotage can flip it (the range is in CLAUDE.md). A
change to `scripts/ci*`, `ci/steps.conf`, `ci.sh`/`ci-fast.sh` or the sabotage/counts/docs tooling adds or extends
a case there and proves it with `scripts/sabotage new`. The self-tests that build throwaway git repos (`ci_test.sh`,
`sabotage_{tooling,lanes,apply_check}_test.sh`, `double_sweep_test.sh`) source `scripts/fixture_guard.sh`: it fails closed
without a usable temp root, shadows `git` so a fixture command can only act on a repository inside that root (physical
paths), and re-checks the real repo's HEAD / branch / `origin/main` / staged index on exit (not the working tree: other steps and Python's bytecode cache write there). Never write a fixture builder as
`cd "$R" && … ; …` — a failed `cd` then runs the rest in the real repo.

## 7. Mutation gate (ADR-049)

The sabotage corpus proves the guarantees we CLAIM; the mutation gate asks whether some OTHER change to the
same file survives its owning tests. `scripts/mutate.sh` (default: the tier-1 watch-list in
`scripts/mutation/targets.tsv`; `--list` shows it, counts in CLAUDE.md). Mutants come from the AST
(`scripts/mutation/mutate.exs`: EQ, REL, BOOLOP, BOOLLIT), each run against only that target's owning
tests = DECLARED (`targets.tsv`, sabotage `TEST_FILES`) ∪ DERIVED (test files in the target's app whose AST names
one of the target's modules — aliases expanded, exact names, never a submodule — or carrying `# MUTATION_OWNS:
<repo-relative lib path>`; the lint refuses a missing file; `--list` prints the derived additions). A row's app must also be in the `actions_dirs` of every `ci/steps.conf` step that runs `scripts/mutate.sh` (`mutation_changed`, `mutation_merged`, `mutation_watchlist`): those Actions jobs fetch deps only for the directories listed there, so an app outside them reads RED before any mutation; `scripts/mutation_lint.sh` reads the manifest and refuses the row locally. Flags
(repeating one is an error, different ones intersect):
`--app`, `--file`, `--family`, `--changed [<ref>]`, `--shard i/n`, `--slice i/n` (with `--flat-rate`, `--rates`), `--list`, `--list-targets`, `--corpus`
(targets derived from sabotage headers: a soak, not a gate step), `--emit-patches <dir>`, `--targets`,
`--ledger`. Ends `MUTATION GATE: ALL PASSED`. Full watch-list ≈ 47 min serial (401 mutants / 23 modules, measured after ARCH-26; was ≈ 15 min at 166): use the driver (`mutation_changed`
in `pr`, cost-balanced slices nightly) or `--shard`/`--file` chunks.

**How the watch-list slices are sized.** The Actions slices of `mutation_watchlist` (nightly) and `mutation_changed` (pull
request) run `mutate.sh --slice i/n`, a partition balanced by estimated seconds, not mutant count. Each mutant costs its
target's row in `scripts/mutation/rates.tsv` (measured seconds per mutant on Actions) or, for a target with no row, the
step's `shard_each_s` (30 s). `scripts/mutation/slice.awk` cuts the mutant order into `n` contiguous runs at the smallest
per-run bound a greedy fill can meet, so every mutant is in exactly one slice and the result is the same for the same tree.
`--list --slice i/n` prints a `SLICE PLAN` line with every slice's estimate, and `scripts/ci actions plan full --selection
--base <sha>` shows each slice's estimate beside its limit. A slice's estimate stays at or under `actions_slice_max_s`
(1,800 s), and its limit is twice its estimate (60 min). Neither count is written down: the plan of
each run takes the smallest number of slices whose worst one is under the maximum, for the whole watch-list at night (25 for
about 42,600 s of mutants) and for the diff's selection on a pull request.
Mutants that pass leave no log in the Actions run, so both mutation jobs upload their `seconds per mutant` lines as the small
artifact `ci-rates-<job>` on every outcome; refresh `rates.tsv` rows from it. `WLCOST` in `scripts/ci_test.sh` checks the
partition (union, no duplicate, deterministic), the real tree's slice estimates against their limits, and the red path of count-based assignment.

Never weaken it: (1) baseline green before scoring; (2) a kill is a NAMED test failure — a non-zero exit
without an `N) test` header is `BUILD-REFUSED`, never a kill, and owning suites deliberately run without
`--warnings-as-errors`; (3) byte-exact SHA-256 restore; (4) an unexempt survivor fails the run; (5) full
report, then fail; (6) every planned mutant has a verdict: a signal, a missing work directory or a test process ended by a
signal fails the run (`MUTSTOP` in `scripts/ci_test.sh`). A survivor is closed one of two honest ways: write the test that kills it, or, only if
the mutation provably cannot change behaviour, add its printed key to `scripts/mutation/ledger.tsv` as
`EQUIVALENT` + a specific proof, or `ACCEPTED_GAP` + a mandatory `ref=`. Ledger rows hash the source line
they excuse (editing it expires the exemption; an exemption whose mutant is now killed fails as obsolete, on a full, `--shard`, `--file` or `--changed` run alike).
Do not widen a target's owning tests to make red go green unless the added file genuinely guards the module.

**Promotion path:** `scripts/mutate.sh --corpus --file <lib path> --emit-patches <dir>` writes each survivor
as a sabotage-format patch with `MUST_FAIL` left TODO; write the killing test, fill `MUST_FAIL`, move the
patch into `scripts/sabotages/` (or recreate it with `scripts/sabotage new`), and the hole is a permanent
guarantee. `mutation_lint` and `mutation_selection_test` run in every mode; `SAMEN_MUTATION=1 ./ci.sh`
adds the replay tier.

## 7b. Before the merge or after it (ADR-053 section 9)

A change selects every sabotage and every watch-list mutant of a file it touches. **Those that meet what the change edits run before
the merge. The others run after it, on `main`, within about six hours.** Nothing is dropped: a check that waits is reported as
deferred, by count and by name, and never as passed. One rule holds for all code. `scripts/ci pr` does the same on your machine as
on Actions.

**Before the merge run** (`scripts/break_tiers.py`):

- every sabotage patch the change adds or edits;
- every sabotage that edits a function or a DSL block the change edits;
- every sabotage whose `MUST_FAIL` test the change can alter;
- every mutant on a line of a function or block the change edits; for a new file, all of them.

**What a change edits in a file** (`scripts/break_regions.py`):

| The changed line is | It reaches |
|---|---|
| in an Elixir function | every clause of that function |
| in a DSL block (`actions do`, `create :x do`) | the innermost block around it |
| a module attribute, a `use`, `import` or `alias`, a macro, any other statement directly in the module | the whole file |
| an added or removed alias, attribute or function whose name the other version of the file does not mention | its own lines |
| a comment, a `@doc`, `@moduledoc`, `@spec`, `@impl` or `@type`, a `require` | its own lines |
| in a Python or shell function, or a section of a `.conf` file | that function or section |
| anywhere else in these and in all other files | the changed lines and ten lines on each side |

A file that is new, deleted or renamed counts as a whole, and so does one whose layout the script cannot follow. A sabotage whose place
in the file cannot be found counts as met. What cannot be decided always runs before the merge.

**What a change of a test file reaches.** An edit inside a test, or of its tag, reaches that test. An edit of a helper or an attribute
reaches the tests that use it, also through other helpers. An edit of a setup, a module tag, a `use` or an `import` reaches every test
of the file. A test, helper or module that is only added reaches nothing. A deleted test file, and a named test that cannot be found,
reach every sabotage that names them. Mutants are selected by their target file only, and an edit of a shared helper in
`test/support` selects nothing: the nightly runs the whole corpus and the whole watch-list.

**In the output.** `DEFERRED sabotage_changed: 2 run after the merge — not run here, not passed: …`, a `CI(pr): DEFERRED n` line above
the verdict, `deferred` in `_ci/last.json`, and a list in the summary of `ci-pr`, which fails when a job reports another count than
the plan. `scripts/sabotage.sh --changed <ref>` and `scripts/mutate.sh --changed <ref>` without `--tier before-merge` still run
the whole selection.

**How long a pull request waits for it.** Only the share before the merge is divided over Actions jobs: jobs of about eight minutes of
planned work, at most four for the sabotages and four for the mutants, more only when a job would pass 30 minutes (section 10). The
after-merge run holds nobody up, so its jobs take up to 30 minutes each.

**After the merge.** `.github/workflows/after-merge.yml` runs every six hours, with at most 6 jobs at a time, so that pull requests keep runners. It starts from the
newest commit on `main` that a green run of itself or of the nightly covered, and replays the full selection of everything merged
since (`--merged-since`: also a path one merge changed and a later one changed back). It ends green without work when that commit is
`main`'s head. A red run covers nothing, so the next run selects its work again. To run it earlier: `gh workflow run after-merge.yml`.

**When `main` is red.** The last step of `ci-pr` reads the last completed run on `main` of `after-merge` and of `nightly`
(`scripts/ci_main_state.py gate`). It fails, naming the run, when one of them is not `success`, when a workflow is disabled or gone,
when its last run is older than 24 hours (`after-merge`) or 60 hours (`nightly`), and when the state cannot be read.

- Repair `main` with a pull request that carries the label `repairs-main`. The check then says `MAIN STATE: EXCEPTION` and names what
  is red. The label does not cover a state that cannot be read. Setting it is a maintainer's decision.
- Then start the workflow that was red again (`gh workflow run after-merge.yml`, or `nightly.yml`), and re-run `ci-pr` on the pull
  requests that waited: re-running that one job is enough.
- A workflow that has never completed a run passes for its first 24 hours, and the check says so. After that it counts as red.

**Limits.** The state is read when `ci-pr` runs, so a pull request whose check passed before `main` turned red can still
merge. Whoever merges reads the state of `main` first:
`GITHUB_REPOSITORY=<owner>/<repo> python3 -I scripts/ci_main_state.py gate --pr <number>`. The schedule only exists once the file is on `main`. A pull request runs its own copy of the scripts and the
workflow (section 10, Limits); the after-merge run on `main` does not depend on that copy.

## 8. Generated counts

CLAUDE.md states the sabotage count, the driver-guard range, the watch-list size and the corpus size
between `<!--count:NAME-->…<!--/count-->` markers. They are derived (`scripts/counts --list`), checked
by the `counts` step of quick/pr/full, and fixed with `scripts/counts --write`. `--check` fails on a stale
value, a vanished marker or an unknown name; `--write` rewrites values only. `sabotage new` updates the
two sabotage counts for you. Never hand-edit a count; a moved marker needs `scripts/counts.py` updating.

## 9. Doc drift — `scripts/docs_check`

The `docs_check` step (quick/pr/full, ~1 s) reads CLAUDE.md and `docs/ci.md` and fails when: a
`scripts/ci <subcommand>` is not in `scripts/ci --help`; a `--flag` on a `scripts/ci` command is not in
its help; a step id given to `explain`/`--only`/`--only-steps`/`--also` (or a backticked token that is
snake_case and whose first word starts some step id, such as `dialyzer_*` or `double_*`; `samen_*` is
skipped) is not in `ci/steps.conf`; a repo path under `scripts/`, `ci/`, `docs/` or `.github/` (also written
`./scripts/…`) does not exist (globs must match something); `docs/ci.md` is missing or CLAUDE.md does not point
at it; or a document resolves nothing at all. Not checked: flags of the other scripts (`sabotage.sh`,
`mutate.sh`, …), paths outside those four directories, `ini` code fences. Unquoted prose naming the driver
followed by a plain word reads as a subcommand: write `scripts/ci` in backticks. Fix the doc, not the check.

The same step reads the upgrade guides (`docs/upgrade/from-*.md`) with their prompts (`docs/upgrade/prompts/`). A guide step done on
the running deployment carries `**Operator step.**` or `**Operator part.**` under its heading and is listed, with the same sentence, in the
guide's section "Steps a person does on the running deployment"; the check fails on a marked step missing from that section, an entry for a
step that is unmarked or absent, a missing section, and a step that names a deployment-side term (`DEPLOY_TERMS` in `scripts/docs_check.py`)
but carries no marker or `**Not an operator step.** <reason>` (the opt-outs are counted and listed). It also fails when the prompt does not
name the section by its exact title or lacks the key-material rule, the refused-start rule or the operator steps in its final report
(`PROMPT_ANCHORS`). A guide with no marked step fails as vacuous.

### Local paths — `scripts/no_local_paths`

The `no_local_paths` step (quick/pr/full, ~1 s) fails when any tracked text file names a path on someone's
machine: a home directory (`/Users/<name>/`, `/home/<name>/`), a `~/Desktop`, `~/Downloads` or `~/Documents`
path, a macOS temp dir (`/private/tmp`, `/private/var`) or an agent scratchpad. On GitHub, name a file in this
repo by its GitHub URL (`https://github.com/ckluis/samen/blob/<sha>/<path>`, a commit permalink, or `blob/main/…`);
name a file that never left a laptop by what it is, not where it was. Placeholders like `/Users/<name>` pass.

### Licences — `scripts/licenses`

The `licenses` step (quick/pr/full, about 1 s, no network) keeps everything under a GPL-like licence out of samen. Every package in every
tracked `mix.lock` needs a row in `scripts/licenses.tsv` with a licence the script allows (MIT, Apache 2.0, BSD, ISC); a package on disk must
say in its own metadata what its row says; a row that no lock needs fails. No tracked file may carry the text of such a licence, and none may
install ClamAV or start from its image: whoever runs an app can install ClamAV as a program of its own. A new package: look at its licence,
then run `scripts/licenses --write`.

### Dependency advisories — `scripts/dep_audit`

The `dep_audit` step (quick/pr/full, every `quick` run, about 1 s) reads every tracked `mix.lock` (the apps, the adapters, the
spikes) and, for each locked package, transitive ones included, fetches Hex's signed registry entry
(`GET https://repo.hex.pm/packages/<name>`: the data `mix hex.audit` reads). The entry lists the retirement of every release and the
security advisories that affect it. The step fails when a locked release has an advisory or is retired. It runs no mix, so a clean
checkout with no `deps/` and no `_build` is audited correctly, on Actions too (job `preflight`, which needs python3, openssl and the
network), and without racing a step that runs `mix deps.get`. The registry endpoint returned no rate-limit headers when measured, and it is the endpoint Hex itself reads; the step sends only public
package names and a generic client name, with 8 parallel requests and a 30 s timeout each, and never retries.

It fails honest. Any package it cannot get fresh, verified data for fails the step: registry unreachable, a status other than 200, a
redirect to another host or scheme, a gunzip or protobuf error, a missing or wrong RSA signature (verified with `openssl dgst
-sha512 -verify` against `scripts/dep_audit_hexpm_public_key.pem`; no openssl is a failure), a payload for another package or
repository, a locked release the registry does not list, an advisory index out of range or a required field missing. So does a lock
that is not exactly the file Mix writes (`%{`, one `  "app": {:hex, ...},` line per entry, `}`: another shape, a git or path entry
or a package from another repository cannot be audited), a project with neither a lock nor an empty `deps` list, a repository
with no tracked `mix.exs`, and a `mix.exs` on disk that git neither tracks nor ignores (the walk skips `deps/`, `_build/`,
`node_modules/` and `.git`). Git is run with every `GIT_*` variable removed from its environment, so a caller's `GIT_DIR` or
`GIT_INDEX_FILE` cannot change which projects are audited. A project's `deps` function is read as code, comments stripped: a project
passes without a lock only if that list is empty. A project that declares no dependency at all (`spikes/s07_pii_reads`) has no lock
and passes as such.
The key is the one inside the Hex 2.5.0 archive (`hex_core:default_config()`) and the one `https://repo.hex.pm/public_key` serves
(identical, compared on 2026-12-01); the protobuf schema (`Signed`, `Package`, `Release`, `RetirementStatus`, `SecurityAdvisory`)
is the one bundled in Hex 2.5.0. If hex.pm ever rotates its key, the step fails with "the registry signature does not verify":
replace the key file after checking it against a current Hex archive, and recapture the signed fixtures in `scripts/dep_audit_fixtures/` (they are signed with the old key).

A floor check runs in the same pass: for every package that has any advisory in the registry, or a release retired for security,
and is locked by a project that ships (the spikes are exempt), the requirements that reach that project must keep it at or above the
first non-retired release after the last such release. Reaching a project means: the project's own requirement (an `override: true`
requirement replaces all others; an `optional: true` one counts, for that project's own lockfile only), or one of samen_core's, or
samen_web's when the project has a dep tuple for it, that is not limited by `only:`, `targets:` or `optional: true`. A requirement the check cannot bound (a bare version, `!=`) is a failure line for that
project. It found `ecto`, `decimal`, `ymlr`, `hpax`, `mint`, `req` and `ash_phoenix` without such a floor; they have one now.

Why not `mix hex.audit`: it loads the project, so it needs every dependency on disk, and with Hex 2.5.x and earlier it fails open: with
the registry unreachable it prints `Failed to fetch record for <pkg> from registry (using cache instead)` and then `No retired or
security advisory packages found`, exit 0 (reproduced with Hex 2.5.0, cold cache; with a warm cache it reports the stale cache).
Hex 2.6.0 and later fail when the registry entry cannot be fetched (Hex CHANGELOG v2.6.0). The standing reason for this step is that it
audits every lockfile in one pass without fetching dependencies, and that it checks the signature itself.

The step declares NO inputs, so it is never cached: the advisory feed moves without any change to the repo, and a cached PASS would
hide a new advisory. Measured here, run alone: 1.1 to 1.2 s idle, 1.6 to 1.7 s with ten busy processes. The self-test is case
`DEPAUDIT` in `scripts/ci_test.sh`: it replays registry bytes captured from the real service (`scripts/dep_audit_fixtures/`, served by
`scripts/dep_audit_replay.py`; the header of that file says which shapes are captured and which are derived by one edit).
`SAMEN_DEP_AUDIT_REPO` and `SAMEN_DEP_AUDIT_REGISTRY` are test-only seams, refused unless `SAMEN_CI_SELFTEST=ci_test.sh` (the driver strips it
from every step), so a real run always audits the repository it lives in and the real registry.

When it goes red the digest names each project, package, version and advisory id, or the reason a package could not be audited. For
an advisory or a retirement, move the package to a release the registry no longer flags (`mix deps.update <package>` in the project,
or raise the exact pin in `mix.exs` for `ash`, `ash_postgres`, `spark`, `ecto_sql`, `postgrex`), keep every project and every generator
template (`samen_core/priv/templates/mix_exs*.eex` and their golden files) on the same versions, and re-run. For a missing floor, add a
requirement in the style `"~> x.y and >= x.y.z"` to samen_core's `mix.exs` (or the project's). Never ignore an advisory to go green:
when no fixed release exists, the finding is reported, not suppressed.

## 10. GitHub Actions

- `.github/workflows/pr.yml` (on `pull_request` to main; `contents: read`; never `pull_request_target`;
  concurrency per PR): `plan` → `ci` matrix → `ci-pr`. `plan` runs `scripts/ci actions plan pr --json`: the
  matrix is derived from the manifest (a step's job is its `group`, or `actions_job`). It FAILS on a step in
  no job, in two, or excluded without a reason. Each `ci` job (composite action
  `.github/actions/ci-job`) has a `pgvector/pgvector:0.8.0-pg16` service (by digest, from `mirror.gcr.io`: Docker Hub
  refuses the shared runners now and then), the pinned toolchain, and runs
  `scripts/ci pr --only-steps <ids> --budget 0 -j 2 --no-cache --require-base`.
- `ci-pr` (**the one check to require**) needs `plan` and `ci` to be `success` and runs
  `scripts/ci actions verify pr --results … --expect-head $GITHUB_SHA --expect-base <PR base>`: the union of
  steps that actually ran must equal `scripts/ci list pr` minus the exclusions, each exactly once, all
  PASS/CACHED, every job on the PR's base SHA, the merge commit and its exact tree.
- **Which steps share a job.** A pull request waits for its longest job, and all open pull requests share about 20 runners, so a long
  step gets a job of its own or is divided over several, and short steps share one. An ordinary pull request uses at most 18 matrix
  jobs (`SLICETGT` in `scripts/ci_test.sh`):

  | job | steps |
  |---|---|
  | `samen_core_01`, `samen_core_02` | the `samen_core` suite, half of its test files each |
  | `samen_web_01`, `samen_web_02` | the `samen_web` gate, half of its test files each |
  | `gen_flagship_app`, `gen_flagship_prod`, `gen_flagship_sabotage` | one part of the flagship probe each |
  | `gen_release` | the flagship probe's `release` part, `gen_deploy_probe`, `gen_key_store_drill` |
  | `gen_probes` | `gen_post_probe`, `gen_tag_probe`, `gen_agent_probe`, `gen_key_store_app` |
  | `dialyzer_core_adapters` | dialyzer of `samen_core` and three adapters |
  | `dialyzer_web` | dialyzer of `samen_web` and the other three adapters: `samen_resend` and `samen_kms_aws` compile `samen_core` once together, `samen_anthropic` for itself |
  | `verticals` | `demo`, `pawchart`, their verifiers, dialyzer of the three verticals |
  | `app_driftwood` | `driftwood` and its verifiers |
  | `small` | spikes, adapters, the `samen_core` and `samen_web` verifiers, the two selection self-tests |
  | `preflight`, `kms_container_drill` | as named |
  | `upgrade_rehearsal_first`, `upgrade_rehearsal_second` | one leg of the upgrade rehearsal each (nightly) |
  | `sabotage_changed`, `mutation_changed` | the share of the change that runs before the merge (section 7b); `_01` to `_04` when divided |

  **A divided suite.** `scripts/suite_shard.sh --shard i/n` runs every n-th test file of a project under `mix test
  --warnings-as-errors` and prints how many it ran; `ci-pr` adds the counts up and compares them with the lister's total, as it does for
  the corpus slices. The compile and every other check of the step run in each share. `shards_on_actions_only = 1` in the manifest keeps
  the division to Actions: `scripts/ci quick`, `pr` and `full` on a machine run the suite whole, under the same step id. `SUITESPLIT` in
  `scripts/ci_test.sh` proves that the shares hold every test file once.

  **The flagship probe's parts.** `samen_core/priv/gen_app_flagship_probe.exs` declares its phases and the part each belongs to;
  `GEN_FLAGSHIP_PART` picks one, and four steps run one each: `gen_flagship_app` (generate, the app's `ci.sh`, seed, boot, the journey and
  its flip, the empty key directory, `mix setup`), `gen_flagship_prod` (the production build), `gen_flagship_release` (a packaged release)
  and `gen_flagship_sabotage` (the two flips of the app's gate). A part fails unless exactly its phases ran, and prints
  `FLAGSHIP PHASE: <name> took <s>s` for each. `FLAGPARTS` proves that the parts divide the phases and that each has one step in `pr` and in `full`.
  `scripts/ci pr --only gen_flagship_probe` runs all four (it is their group), and the probe without the variable runs everything in one go.
- Job timeouts: `timeout-minutes: ${{ matrix.timeout_min }}` in both workflows; `scripts/ci actions plan` puts
  `timeout_min` on every job from `ci/actions_timeouts.tsv` — twice the slowest successful run seen in
  `gh run list` / `gh run view --json jobs`, floor 15 min, 60 for a job with no row (it was a flat 350 / 120). A row
  that is not that formula of its own observation is refused: change the observation, not the timeout alone.
  Today: preflight, multinode, kms_container_drill and mutation_changed 15, app_driftwood 20, gen_probes 30,
  mutation_watchlist_* 60, sabotage_corpus_* 70, sabotage_changed 60 (the 29.8 min PR that touched the driver), upgrade_rehearsal_first 65, upgrade_rehearsal_second 35. The jobs named since
  2026-12-23 (below) have no row yet and take the 60 min default; add their rows from the first runs. **The table is refreshed from the nightly's own successful
  jobs** (it was left at its 2026-10 numbers while the nightly doubled, and from 2026-11-25 the watch-list slices, 29.8 min
  under a 30 min limit, and the corpus slices, 34.9 min under 35, were cancelled one after the other); the slice counts are
  sized so a slice takes about half its limit at the measured gross cost per item (`ci/steps.conf` comments; `TIMEOUT` in
  `scripts/ci_test.sh` asserts it from the generated counts).
  The work of the two `--changed` jobs is the share that runs before the merge (section 7b). It scales with the diff, not with history, so the PR workflow's `plan` job runs
  `scripts/ci actions plan pr --selection --base <PR base>` (it needs the toolchain: `mutate.sh --list` runs the
  mutation engine): it asks each such step's own lister how many items this diff selects and sets
  `timeout = min(360, max(history value, 5 * ceil(2 * selected * shard_each_s / 60 / 5)))` — twice the lane-seconds at
  the manifest's conservative per-item rate (`shard_each_s`: 32 s per sabotage patch, 30 s per mutant for `mutation_changed`), never below the
  history value, never over GitHub's ceiling. A lister that fails or has no count line REFUSES the plan. Without
  `--selection` (a local `actions plan`) the history value alone applies.
  **`sabotage_changed` is sized per KIND of patch and slices like `mutation_changed`.** A patch's cost is the cost of the
  tests it replays, which its header names: the key is `<APP>:<TEST_FILES, comma-joined>` and `scripts/sabotages/rates.tsv` holds
  the measured seconds per patch for the kinds that cost more than the flat `shard_each_s` (a source for every row; the
  `ci_driver_guard_test.exs` kind = 66 s, from PR #226's cancelled job: 85 such patches in ONE job were 93.5 min). `sabotage.sh
  --list` prints the per-kind counts (`shard_rate_item`), and the plan estimates, limits and slices exactly as for
  `mutation_changed`: past `actions_slice_target_s` (480 s) the step runs as `sabotage_changed_01..k`, each `--slice i/k` = a
  cost-balanced share of the selection's patch numbers (`balanced_chunks` with the step's per-kind cost, the nightly corpus slices' own code path, so
  `ci-pr` sums PROCESSED over the slices against the lister's total as it does there). A kind's row is refused by
  `scripts/sabotage_lint.sh` when its test file no longer exists. Slices are CONTIGUOUS runs of
  patch numbers of near-equal planned cost (`shard_item_kind`: the kind each listed patch is priced by).
  **The nightly corpus slices use the same rates source** (`sabotage_corpus`: `actions_slices = 60`, the same `rates.tsv` and
  `shard_item_kind`), so no slice holds all the slow patches. Balanced by count, corpus slice 10 (the driver-guard patches, 66 s
  each) took 63 min of its 70 while slice 28 took 8.5 (run 49562237801); balanced by cost every slice plans 26-28 min (mean 27.1), and
  `TIMEOUT` in `scripts/ci_test.sh` checks EVERY slice's planned cost against half its limit. When it fails because the corpus grew,
  raise `actions_slices`: 36 slices held 976 planned minutes, 44 (2026-12-24) about 1,260, and 60 (since 2026-12-26) hold about 1,650 at 28 min each, under the
  35 min half of the 70 min limit.
  **`mutation_changed` is sized per TARGET, not at one flat rate.** Targets whose owning tests are slow cost a multiple of
  the flat 20 s (PR #177: 28 `vault.ex` mutants, 48.5 s each; the flat rate gave a 1,120 s limit for ~1,360 s of work and the
  job was cancelled). `scripts/mutation/rates.tsv` holds the measured seconds per mutant per target (a source for every
  row; `vault.ex` = 76); a target with no row costs `shard_each_s`. The plan reads the per-target counts the lister prints
  (`shard_rate_item`), estimates the job as the sum of count x rate, sets the limit to 2 x the estimate (5 min steps) and,
  when the estimate exceeds `actions_slice_target_s` (480 s), splits the step into `ceil(estimate / 480)` matrix slices, at most
  `actions_slice_target_jobs` (4), or `ceil(estimate / 1800)` when that is more (`actions_slice_max_s`: the 2 x rule then gives the 60 min
  a job is allowed). The slices are `mutation_changed_01..k` running `--slice i/k` (= `mutate.sh --shard i/k`,
  a round-robin share of every target; a slice past the last mutant is an empty-slice PASS). Per-target counts that do not
  sum to the lister's total refuse the plan. Because the slice count depends on the diff, the `plan` job publishes
  `plan.json` as the `actions-plan` artifact and `ci-pr` runs `scripts/ci actions verify … --from-plan plan.json`: the
  verifier checks the results against the plan that was actually run (each slice 1..k once, PROCESSED summing to the
  selected total). A row is a measurement, never a guess: `scripts/mutation_lint.sh` refuses a row whose path is not a row of
  `targets.tsv` (a renamed target must not leave a stale rate the lookup silently ignores), a non-positive rate, a duplicate,
  or a source under 20 characters. **When a job is cancelled for time nothing learns from it, and CI never raises a limit
  from its own history.** Instead every `mutate.sh` run prints, as each target finishes and again in its report,
  `seconds per mutant: <path> <rate> (<n> mutants, <s>s)` - the measured wall clock per target (a target's baseline run is
  charged to its first mutant); read it from a slow or cancelled job's log and update the row by hand, citing the run. The ci-job action uploads `_ci/logs` as
  `ci-logs-<job>` when a job FAILS **or is cancelled** (a job stopped by its `timeout-minutes` is `cancelled`, and used to lose exactly this log).
- `.github/workflows/nightly.yml`: cron `17 3 * * *` (03:17 UTC) + `workflow_dispatch`; `scripts/ci full`, the
  same jobs as `pr` minus the two `--changed` jobs, plus `multinode`, 36 corpus slices (`--slice i/36`) and 12
  mutation slices; `ci-full` sums the slices against the lister's total and `ls scripts/sabotages/*.patch`.
- `.github/workflows/after-merge.yml`: cron `41 5,11,17,23 * * *` + `workflow_dispatch`; `scripts/ci merged` from the last commit a
  green run covered, `max-parallel: 6`, read permissions only (section 7b).
- `ci-pr` ends with the state of `main` (section 7b); its token reads contents, actions and pull requests.
- Caches (`actions/cache`): `<proj>/deps`, `<proj>/_build`, dialyzer PLTs, keyed by OS + OTP + Elixir + job
  + `hashFiles('**/mix.lock')`; slices of one step share a cache. A restored `_build` cannot go stale
  against sources (checked, not assumed). `dialyzer_web`'s key also carries `samen_core/lib`, because samen_web's PLT holds samen_core's
  modules: with a matching PLT that step takes about half a minute, otherwise 5 to 9.
  Runs on `main` save the caches and pull requests restore them. A pull request saves one only when it found none at all: GitHub gives such
  a copy to no other pull request, and four of them used to push main's out of the repository's 10 GB (`CACHESHARE`).
- Postgres runs as role `samen_ci` (`USER`/`PGUSER`); nothing may assume the maintainer's role.
- Third-party actions are pinned to full SHAs; no `${{ }}` inside `run:`; no secrets.
- Limits: a PR runs its OWN workflow files, `ci/steps.conf` and driver, so requiring `ci-pr` is only as
  strong as review of `.github/`, `ci/` and `scripts/ci*` (CODEOWNERS or a required workflow from `main`).
  `sabotage_changed` and `mutation_changed` are each cut into jobs of about 480 s of planned work, at most four
  (`actions_slice_target_s`, `actions_slice_target_jobs`); a selection that would still give a job more than 1,800 s gets more slices (above).
- Reading a failure: the job summary has the digest; artifact `ci-result-<job>` holds `last.json`.
  A FLAKY job turning green on a re-run shows as attempt 2 — a human action GitHub records.

## 11. Measured: a typical round

Round = a two-line whitespace edit to `samen_core/lib/samen/custom_fields.ex` (a kernel module, 2 sabotage
patches touch it; no comment, logic-neutral), measured 2026-10-12 on the 10-core 16 GB dev machine, branch
`feat/adr-053-p4-docs` at e9332ab, other sessions running (load averages are `uptime` before each run). Calls
= tool calls (each ≤ 600 s). "Warm" = the cache held a full `pr` PASS of the unedited tree.

| Measurement | Calls | Wall | Load (1 min) |
|---|---:|---:|---:|
| `scripts/ci quick`, warm (19 steps selected, only the edit new) | 1 | 197.5 s | 7.9 |
| `scripts/ci quick`, no change | 1 | 0.4 s | 15.7 |
| `scripts/ci quick --no-cache` (cold) | 1 | 242.4 s | 11.4 |
| `scripts/ci pr`, warm after the edit (the gen probes re-run: serial, ≈ 370 s) | 2 | 438 + 270 = 708 s | 15.7 |
| `scripts/ci pr`, no change | 1 | 0.6 s | 11.4 |
| `scripts/ci pr --no-cache` (cold, all 47 steps) | 2 | 534 + 568 = 1102 s | 16.4 |

Before (ADR-053 §1.1, measured at P1 step 0, same machine): the serial sum of the 46 `pr` steps was 1086 s
cold-ish / 1089 s warm; the old `./ci.sh` ≈ 13 min and could never fit one 600 s call (every agent
hand-segmented it, ≥ 3 calls, ranges drifting), old `./ci-fast.sh` 174–195 s with no diff-awareness, no
caching (a docs-only fix re-ran everything) and no verdict. Sabotage corpus: serial ≈ 79 min
(estimated from per-patch timings; ≈ 4 h wall-clock hand-chunked in ADR-052) vs 51 min through the budgeted
driver (35 min of lane time, 3–4 lanes under load, P3).

| | Before | After |
|---|---|---|
| inside a round | `./ci-fast.sh` 174–195 s, everything | `quick` warm ≈ 3.3 min for a kernel edit; ≈ 0.4 s when nothing changed; a vertical-only edit selects only that vertical |
| before a PR | `./ci.sh` ≈ 13 min, hand-segmented | `pr` cold 18 min / 2 calls; warm after a kernel edit 12 min / 2 calls; no change 0.6 s / 1 call |
| failure | thousands of log lines | digest + `_ci/logs/<id>.log` + `last.json` |
| full sabotage corpus | ≈ 79 min serial / ≈ 4 h by hand | 51 min budgeted (N lanes), nightly sliced in 24 on Actions |

Read the table honestly: the cold paths are not faster. `quick` after a KERNEL edit (≈ 3.3 min) is no faster
than the old `./ci-fast.sh` (2.9–3.25 min) — it runs every dependant app plus `sabotage --changed`, where
`ci-fast.sh` ran spikes, samen_core and samen_web only — and a cold `pr` (18 min) is slower than the old
`./ci.sh` (≈ 13 min) because `pr` runs more (`sabotage`/`mutate --changed`, the selection and driver
self-tests). The win is that every call fits a tool call and resumes, nothing unchanged is paid for twice, a
vertical-only or docs-only edit costs only what it touches, and the verdict is one machine-readable line.

GitHub Actions (`gh run list --workflow pr.yml`, `ubuntu-24.04`, 4 vCPU, `-j 2` per job; wall = created →
updated): cold caches 16.8 min (P2's first run, 38084336919 — it FAILED with 15 of 18 jobs green, so read it
as a floor); warm, small PR 9.0 min (run 38262212285; longest jobs gen_probes 516 s, samen_core 474 s); a PR
whose diff touched ≈ 53 driver-guard patches 30.1 min (run 38307973704: `sabotage_changed` 1785 s, one job,
serial on Actions); a PR with cold dialyzer PLTs 25.4 min (run 38248251069: dialyzer jobs 805–1500 s). Nightly
(`gh run list --workflow nightly.yml`): cold 32.0 min (47 jobs incl. queueing), warm 14.9–23.6 min (four
runs: 14.9, 15.7, 20.6, 23.6). No scheduled (`schedule`) nightly had run yet when measured: the cron only
fires from `main`, so the first one also seeds the default-branch caches.

**P5 (2026-10-13, same machine, branch `feat/adr-053-p5-followups`; `uptime` 1-min load in brackets).** The four
gen probes, `scripts/ci pr --only gen_probes --no-cache --budget 0`: serial (flagship 163.3 s + post 105.7 + deploy
79.0 + agent 5.2) **353.8 s** [2.6 → 8]; flagship/post/deploy concurrent on private registry copies **351.2 s**
[5.5 → 13: flagship 339 s, post 271 s, deploy 237 s: other sessions and a 6-core VM held the cores, so the three
probes (CPU-bound: generated-app dependency compile + test suite) just shared them]; the same concurrent run in a
scratch worktree **215.5 s** [6.2]. Concurrency is correct and proven (isolation proven, two green concurrent runs plus the closing `pr`) but it only converts idle cores into wall-clock: on a quiet 10-core box expect the max of the three probes
(≈ 160-210 s), on a saturated one nothing. The next lever is per-probe CPU: each generated app compiles its own ≈ 62
dependencies (≈ half a probe) — sharing a compiled dependency cache between probes is the follow-up.
`sabotage_changed` on a branch that touches the driver (66 patches, 17 chunks): 5 calls cold (3 → 3 → 2 → 2 → 1
chunks; the plan re-chunked from 17 to 13 chunks mid-run and kept the 5 finished chunks — the old driver voided
them and needed ≥ 6 calls and lost ≈ 30 min in the P3 builder).

Where the time goes now: `pr` after a kernel `lib/` edit is dominated by the three probes' dependency compile and
test suites, then samen_core's tree-wide keys; a test-only edit no longer re-runs the probes or any dialyzer step.

## 12. Troubleshooting

| Symptom | Do |
|---|---|
| `INCOMPLETE k/n` | not a failure: `scripts/ci resume`, repeat. It never says PASS until every planned step is done. |
| `FAIL step=<id>` | read the digest, then `_ci/logs/<id>.log`; fix; re-run the same command. |
| `FLAKY … (passed on rerun)` | the run FAILS by design. Find the nondeterminism (sandbox ownership, ordering, timing); a flake that reproduces only in a full suite is an ordering bug. Known class: a test whose sandbox owner exited before an async insert (`aud_event`) or an `on_exit` call — `** (EXIT) shutdown: "owner … exited"`. Use `Samen.TestSandbox.shared!(Repo)` (a dedicated owner that outlives the test process); the raw `Sandbox.mode(_, {:shared, _})` is forbidden by `Samen.TestSandboxGuardTest`. Second class: a module that leaves the pool in `:auto` (no owner, so nothing ends it) puts every later sync module on an unsandboxed pool until something resets `:manual` (issue #103); the seed does not fix sync-module order, so reproduce by running the two modules together until the order flips. A test that must commit uses `Samen.TestSandbox.auto!(Repo)`; the raw `Sandbox.mode(_, :auto)` is forbidden too. |
| `{:error, :already_up}` / `MatchError` in a test helper, CI bootstrap script or probe, or `Samen.TestDb: could not drop database …` | Symptom seen once on Actions (`ci (app_demo)`): the old helpers discarded the drop's result (`_ = storage_down`), so the cause was never recorded. Two candidates fit: (1) a live session still attached (SQLSTATE 55006), (2) a slow `DROP DATABASE` that `storage_down/1` abandoned after its 15 s client timeout while the server was still dropping, so the next `CREATE DATABASE` saw the old catalog row. Never `storage_down` + `:ok = storage_up` by hand, never `mix ecto.drop … \|\| true`, never a sleep/retry, never `WITH (FORCE)` (it would silently kill another checkout's run on the same database name): use `Samen.TestDb.reset!(config)` / `drop!(config)`. They wait for the server's answer (no client timeout; the step budget bounds it) and raise with the real Postgres error. If a session is attached, the error lists it (pid, role, `application_name`, client address, state, age) and kills nothing: that is another checkout/worktree running this app's tests on the same database name (set `SAMEN_TEST_DB_SUFFIX`), or a psql/iex session. They refuse a database whose name is not `<words>_test[N]` (plus `_lane<N>` / `_<tag>_<N>` scratch suffixes or `_downcheck_<hex>`), and any call without Mix loaded. `Samen.TestDbGuardTest` fails the old patterns (and `ecto.drop`/`dropdb` `\|\| true`) anywhere outside `spikes/`. |
| result looks stale | `scripts/ci explain <step>` (key, inputs, CACHED?); prove with `scripts/ci pr --no-cache`. Failures are never cached, so a stale GREEN means undeclared inputs: fix `inputs`/`reads`. |
| `role "…" does not exist` | the suites connect as `$USER`/`$PGUSER`: `psql -d postgres -c '\du'` lists roles; export `PGUSER` to one that exists (superuser-capable). Never hardcode a role in a migration or test. |
| `pgvector not installed` | `brew install pgvector`, then `CREATE EXTENSION vector` works in your server. |
| `NOT PR-READY: base origin/main is missing` | `git fetch origin main` (or pass `--base`). |
| `apply_check` / `double_sweep` red on a patch | `scripts/sabotage reanchor <n>`; if refused, write its mutation again on the new code and `scripts/sabotage reauthor <n>` (§6). |
| `counts` red | `scripts/counts --write`, commit the CLAUDE.md change. |
| `dep_audit` red | the digest names the project and `<package> <version> - <advisory id>`, `retired (<reason>)`, `could not be audited: <why>` or `<package> has advisories up to <v> and no requirement ... reaches <fixed>`. Advisory or retired: `mix deps.update <package>` in that project (step A6 of `docs/upgrade/from-v0.1.0.md` for hosts), keep the templates on the same versions. Missing floor: add `"~> x.y and >= x.y.z"` to samen_core's `mix.exs`. Could not be audited: reach repo.hex.pm (proxy, VPN), have `openssl` on PATH, and re-run; "the registry signature does not verify" after a hex.pm key rotation means replacing `scripts/dep_audit_hexpm_public_key.pem`. |
| `docs_check` red | the line names the file, line and missing command/step/path; fix the doc. |
| `no_local_paths` red | the line names the file and the local path; replace it with the file's GitHub URL (or describe a file that was never published). |
| `licenses` red | the line names the package or the file. A new package: look at its licence, then `scripts/licenses --write`. One under a licence that is not allowed: use another package. |
| lane leftovers | lane trees `.git/samen-lanes/<key>/<b|c|d>` are kept on purpose (warm `_build`). Drop them with `git worktree remove --force .git/samen-lanes/<key>/b` (then `git worktree prune`) and the `*_scratch_lane_<k>` databases with `psql -d postgres -Atc "select datname from pg_database where datname ~ '_scratch_lane_[0-9]+$'"` → `dropdb <name>` per row. Never while a replay is running. |
| a chunk passed earlier is re-running | its inputs changed (any edit re-keys a `**` step), or `--no-cache` was given: a rising per-item rate alone no longer voids finished chunks (§3, `_ci/partition/`). |
| patch N fails once under lanes, passes alone | the lanes print `scripts/sabotage.sh --range N-N` to re-check it alone; a flaky guard still fails the run — fix the timing dependence (patch 368 is a known compile-vs-run race). |
| a gen probe says `Hex could not be reached` | it asks again by itself, three times, after 5, 15 and 30 s (`scripts/gen_probe_bin/mix`). A resolution that fails or a package Hex does not have is judged once. |
| you want the databases of a gen probe | a probe drops the databases it made when it ends, also after a failure or a signal: each is written down before it is made (`Samen.TestDb.record!/1`, `SAMEN_TEST_DB_RECORD`), and `scripts/gen_probe_guard.sh` drops those and no other. `GEN_PROBE_KEEP_DATABASES=1 scripts/ci pr --only gen_post_probe --no-cache` keeps and names them; drop them yourself with `dropdb <name>`. `warn: databases of this probe were not dropped` names each with the answer of Postgres and does not change the result. A probe started without the guard (`mix run priv/gen_post_probe.exs`) leaves its databases. |
| a gen probe is slow, or you suspect its dependency cache | each probe prints `gen_deps_cache: HIT|MISS|STORED|CORRUPT …` in `_ci/logs/<probe>.log`. `rm -rf ~/.cache/samen/gen_deps` (or `python3 scripts/gen_deps_cache.py clear`) forgets every entry; `SAMEN_GEN_DEPS_CACHE=off scripts/ci pr --only gen_post_probe --no-cache` proves a result without it. A stale entry cannot be served (a different lock/toolchain/env/dependency config is a different key; a damaged entry fails its MANIFEST check), so this is for disk space or curiosity, not correctness. |
| a run is "stuck" | another driver holds the lock (a concurrent driver is refused); `scripts/ci status`. Never start a second one beside it. |

## 13. Known limits and follow-ups

- samen_core's own suite keys on the whole tree (`reads = **`); the gen probes and dialyzer steps re-run on any
  kernel `lib/` edit (but no longer on a test-module-only edit).
- The three concurrent gen probes are CPU-bound. Their hex dependencies are cached (§4, P6); what stays cold on
  every run, by design, is `samen_core` + `samen_web` + the generated app (≈ 12 s alone, more under load), the
  probe's own `ci.sh`, its sabotages and boot checks.
- `sabotage_changed` is one job on Actions per slice (one job up to 480 s of planned work) and there it uses the
  plain harness, so its chunks are cost-weighted only from item costs learned on that runner (Actions starts cold: unknown items are priced at the old per-item
  rate). Per-item costs live in `_ci/timings.json` on the machine that ran the replay.
- Mutation shards are sized by count (`modulo`), not by cost.
- The PITR drill databases of demo and driftwood (`samen_pitr_drill_*`, `driftwood_pitr_drill_*`) take
  `SAMEN_TEST_DB_SUFFIX` like the test databases, so two checkouts can run a drill at the same time; the drill's
  evidence file records the base names.
- `reanchor` needs the patch's pre-image blob in the object database and does not handle
  create/delete/rename patches.
- Branch protection (require `ci-pr`) is the operator's call.
