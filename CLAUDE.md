# Samen — house conventions (read before touching anything)

Elixir/Ash SaaS foundry. Layout: `samen_core` (kernel: vault/PII, policy, catalog, engines,
verifiers, generators) · `samen_web` (framework UI library: LiveViews, Mount/Plane, kit) ·
`demo` (dogfood host, API-only) · `driftwood` (freight vertical) · `pawchart` (vet vertical) ·
`spikes/` (frozen mechanism spikes). Design records live in `docs/adr/` + per-workstream
`docs/ws-*/{design,build-plan}.md` — consult the ADR before changing anything it governs.

## Code exploration — codemunch FIRST when it is available
Before you Read/Grep/Glob to orient yourself in this tree, use codemunch (`codemunch:explore`/`search`/`fetch`/`refs`)
— agents keep defaulting to raw multi-file Read/Grep sweeps, and that is what it replaces. It fires when you are about
to read >1 source file to understand something, or to grep/glob `samen_core/`, `samen_web/`, `driftwood/`, `pawchart/`,
`demo/` or `docs/` for a symbol/caller/structure. A single grep for one exact string in a known file is fine.
Rules + decision tree: `driftwood/CLAUDE.md`.
- **No codemunch** (plugin missing, other harness, subagent without plugins) **or a stale index**: fall back to targeted
  `rg -n 'defmodule X'` / `rg -n 'def name'` and read only the file you need. Never stall for want of the plugin.
- **Stale?** `.claude/codemunch/index.json` records the `commit` it was built at: if `git rev-list --count <commit>..HEAD`
  is large or the file you need is newer, treat results as hints and verify with `rg`; `codemunch:index` rebuilds it.
- **Blind spot:** it indexes `def`/`defmodule`/macros, NOT Spark/Ash DSL entities (`attribute`, `actions`, `policies`,
  `pii do`, `postgres do`) — where most resource meaning lives. Find those with `rg -n 'attribute :x'` or by reading
  the resource file.

## Suites / CI (local Postgres + pgvector required) — reference: `docs/ci.md`
Use the driver; never hand-segment `ci.sh`, never background a run and poll it (run each call in the foreground).
- `scripts/ci quick` during a round (diff-aware vs origin/main incl. untracked files; NEVER PR-ready) ·
  `scripts/ci pr` before a PR: each call is budgeted to 540 s, so run it with a tool timeout of at least 600000 ms (the default 120 s kills it); on `INCOMPLETE n/m` run `scripts/ci resume`
  until the last line is `CI(pr): PASS n/n … — PR-READY` · `scripts/ci full` = nightly/opt-in (whole corpus +
  watch-list; Actions runs it nightly). `./ci.sh` / `./ci-fast.sh` are unbudgeted wrappers over the same steps.
- A red step prints a digest + `_ci/logs/<step>.log`; `scripts/ci status` · `explain <step>` · `list pr`;
  verdict in `_ci/last.json`. Content-cached (`--no-cache` forces); a FAIL is never cached and a FLAKY test
  still fails the run — fix the flake. Steps live in `ci/steps.conf`; a step must declare every path it reads.
- Never weaken a gate, ledger, ignore-file or test to go green. CI compiles with `--warnings-as-errors`.
- Sabotages (`scripts/sabotages/*.patch`, header APP / TEST_FILES / MUST_FAIL): add one with `scripts/sabotage
  new` — `git add` your fix FIRST, make ONLY the sabotage edit unstaged, then run it. `MUST_FAIL` is a literal test
  name, never interpolated. Patches follow the code: one that stopped applying is re-anchored (`scripts/sabotage
  reanchor <n>`) or re-authored by hand and verified (`scripts/sabotage reauthor <n>`) WITHOUT asking, if its header is
  byte-identical and a replay still turns its named test red. Retire one only together with a replacement proving the
  same guarantee on the new code (the commit message names old and new numbers); never drop or weaken one.
  Replay: `scripts/sabotage.sh` (filters) / `scripts/sabotage-lanes.sh` (N lanes). Unfiltered runs need `scripts/ci full`.
- Two tiers of proof. Tier one = harms that cannot be undone: PII exposure, tenant isolation, authorization, keys,
  erasure, audit integrity, data loss — a RED-first test + a sabotage per guarantee + the mutation gate. Tier two =
  everything else (pages, generators, docs, counts, headers, status output): ordinary tests and end-to-end probes, no
  sabotage per behaviour. Both tiers: never weaken a gate, ledger or test to go green; failures are loud, no silent skips.
- The `pr` plan has a time budget (`[budget pr]` in `ci/steps.conf`, checked by `scripts/ci list pr` and the driver
  selftest); slow whole-corpus sweeps run nightly in `full`, not in `pr`.
- Counts are generated (`scripts/counts --write`, never by hand): <!--count:sabotages-->1772<!--/count--> sabotages
  (driver red paths `scripts/ci_test.sh` <!--count:driver_sabotages-->496–1545<!--/count-->), watch-list <!--count:watchlist_modules-->23<!--/count-->
  modules / <!--count:watchlist_mutants-->507<!--/count--> mutants, corpus <!--count:corpus_targets-->483<!--/count--> targets /
  <!--count:corpus_mutants-->8,710<!--/count--> mutants.
- Toolchain floor `.tool-versions` (Elixir 1.20.4 / OTP 29.1.1); the `toolchain` step fails on older — raise the pin
  when upgrading. Prerequisite: Postgres WITH `pgvector` (`brew install pgvector`; ADR-043 §7.1/M3) — else the
  samen_core suite fails at setup with "pgvector not installed". `node` must be on `PATH` (`confirm_interlock_test.exs`).
- Tests needing a shared Ecto sandbox call `Samen.TestSandbox.shared!(Repo)`; a raw `Sandbox.mode(_, {:shared, _})` fails
  `Samen.TestSandboxGuardTest` (it made the test process the owner: the `owner exited` flake). A test whose writes must
  COMMIT calls `Samen.TestSandbox.auto!(Repo)`; a raw `Sandbox.mode(_, :auto)` fails the same guard (nothing switched it
  back, so later sync modules ran unsandboxed: #103). A step may drop
  `<app>/test/*_test.exs` from its key only if it never runs ExUnit on that app (`NARROW` proves it).
- Dialyzer (`dialyzer_*` steps; `scripts/dialyzer_gate.sh [app…]`): a warning not in that project's
  `.dialyzer_ignore.exs` fails, and so does an UNUSED entry. Fix it or add it WITH its reason — never a bare
  entry. PLTs (`*/priv/plts/`) are gitignored — never commit them (#77).

## Mutation gate (ADR-049) — the converse question the sabotage corpus cannot ask
Sabotages prove the guarantees we CLAIM; the gate asks whether some OTHER change to the same file survives its
owning tests. `./scripts/mutate.sh` scores the tier-1 watch-list (`scripts/mutation/targets.tsv`; `--list`,
`--changed` runs in `pr`, chunk with `--shard i/n`); owning tests are declared ∪ derived (a proof file that never
names the module needs `# MUTATION_OWNS: <lib path>`). Ends `MUTATION GATE: ALL PASSED`.
- NEVER weaken it: baseline green before scoring; a kill is a NAMED test failure (a compiler refusal is
  `BUILD-REFUSED`, not a kill); byte-exact SHA-256 restore; an unexempt survivor fails the run; full report, then fail.
- Close a survivor by writing the test that kills it, or — only if the mutation provably cannot change behaviour —
  a `scripts/mutation/ledger.tsv` row (`EQUIVALENT` + proof, or `ACCEPTED_GAP` + `ref=`; rows are content-pinned).
  Never widen a target's owning tests to turn red green. Promotion: `--emit-patches <dir>` → write the test, fill
  `MUST_FAIL`, move the patch into `scripts/sabotages/`.
- After a tier-one change run the gate over the whole touched watch-list file (`./scripts/mutate.sh --file <path>`,
  sharded) before `scripts/ci pr`: `--changed` finds survivors one shard at a time.

## Fail-honest adapter contract (ADR-014, ADR-024, ADR-026)
An unconfigured/unimplemented adapter NEVER returns `{:ok, _}` for work it did not do —
it returns `{:error, :not_configured | :not_implemented}`. Precedents: `Samen.Delivery.Smtp`,
`Samen.Files.Storage.S3`, the `--deploy` runtime raises on missing secrets. A stub that
claims success is the exact lie the gates sabotage-test for
(`samen_core/test/files_storage_test.exs`). Never "make it pass" by faking an ok.

## Per-plane masking tests (the masking watch-list discipline)
Every surface rendering a vault-routed (🔒) field ships THREE proofs — green: tenant plane
(and operator-with-grant) resolves plaintext; red: operator-without-grant renders `••••`,
NEVER plaintext, NEVER a `vt_*` token in DOM/CSV/API; sabotage twin: the mask assertion is
proven refutable (plane flip goes clear; a modeled leak IS detected). Use `Samen.MaskingCase`
(`use Samen.MaskingCase` — `resolve_on_plane/4`, `assert_plane_clear!/2`,
`assert_plane_masked!/2`, `assert_masked_dom!/2`, `assert_leak_detected!/2`). Reference
tests: `samen_web/test/samen/web/file_preview_masking_test.exs` (first consumer),
`samen_web/test/samen/web/notifications_masking_test.exs`. All reads resolve through
`Samen.Api.PiiResolution` on the actor's plane — never bypass it, never hand-mask.

## Chokepoints / guards (governed-by-construction — never weaken to make a test pass)
- Files: `Samen.Files.upload/3` is the ONLY path minting a `storage_key`;
  `Samen.Files.ChokepointGuard` structurally refuses direct creates/updates. Fresh files
  are `:quarantined` (fail-closed); promotion only via a clean scan (`Scanner.Reject` default).
- PII writes: through governed actions only — `Samen.Pii.WriteGuard` + `Samen.Vault.Change`;
  `Samen.Type.VaultField` is the last-line guard refusing raw plaintext.
- Vault tokens: `Vault.Change` binds every changed `%Masked{}` to the record's subject (its PK), vault and field, and a raw
  string is always plaintext (`VaultField` never reads `vt_…` as a token); `PiiResolution` reveals bound-only (ADR-001 §6.2).
- Reads: org-scoped (`Samen.Policy.OrgScope`) + keyset-bounded via the Reads helpers.
- Test infra ships in lib: `Samen.RedPath`, `Samen.Factory`, `Samen.MaskingCase` — every
  red-path pairs denial with a positive control (anti-tautology; a test that cannot fail is a bug).

## Abbrev registry — HANDS-OFF
NEVER add/edit rows in any `priv/abbrev_registry.json` by hand. Allocation goes through the
sanctioned allocator only (`mix samen.abbrev.reserve`, driven by `mix samen.gen.*`; ADR-023).
Any probe/script touching the registry must restore it SHA-256 byte-exact on every exit path
— INCLUDING an OS-level interrupt (SIGINT/SIGTERM), not just normal/error returns (T107).
Enforced by `run_gen_probe` (`scripts/gen_probe_guard.sh`) around each `samen_core/priv/gen_*_probe.exs` of the four
`gen_*_probe` steps: the probe works on a PRIVATE copy of the registry (`SAMEN_ABBREV_REGISTRY`), so flagship/post/deploy
run concurrently (`gen_agent_probe` stays serial) and the committed file is never written; the guard still snapshots it
and, in a trap covering SIGINT/SIGTERM/ERR/EXIT (SIGINT is not trappable inside the BEAM at all), verifies it
byte-identical — a difference is repaired from the snapshot and FAILS the probe. `GEN_PROBE_SHARED_REGISTRY=1` is the old
in-place mode, used only by the T107 interrupt harness. `Samen.AbbrevRegistry` refuses `SAMEN_ABBREV_REGISTRY` unless the
guard's companion `SAMEN_ABBREV_REGISTRY_GUARD` is set, and `scripts/ci` strips all three from every step — never export them.

## Framework-first, ≈0-LOC vertical mounts
Features live in samen_core/samen_web; verticals adopt via one router/macro call
(e.g. `samen_files_routes`) or a scope mount at ≈0 authored LOC. Never re-implement
framework behavior inside demo/driftwood/pawchart — that fails the leverage guard.

## Agents / process
Serialized agents: ONE deliverable per agent call, fan-out concurrency 1. A tier-one phase ends with an adversarial
gate (sabotages flip named tests and revert byte-exact; mutation gate green); a tier-two phase ends with its tests and
probes green. Suites + every ci.sh green before/after. Phase commits follow `git log --oneline -5` house style.
