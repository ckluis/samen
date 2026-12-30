defmodule Mix.Tasks.Samen.Gen.App do
  @shortdoc "Scaffold a new Samen vertical app (correct-by-construction, gate-green on first run)."

  @moduledoc """
  `mix samen.gen.app` — the T6.4 GENERATOR (WS-D D2: emits a RUNNING product, ADR-022).
  Scaffolds a new Samen vertical app shaped exactly like `demo` / `driftwood` / `pawchart`:
  a sibling Mix project that depends on `samen_core` (`path: "../samen_core"`), mounts one
  universal scope AS-IS, authors one vertical resource with a `pii do` scalar-vault field,
  defines one token-blind aggregate projection, ships all substrate migrations + a
  catalog-in-transaction resource migration (`Samen.Migration`), and wires its own `ci.sh`
  to the FULL samen_core verifier gate.

  By DEFAULT (`--web`, ADR-022) the app is a running product: the 5-file `*_web/` tree
  (thin emitted endpoint, router of `Samen.Web.Router` macro mounts, `use Samen.Web.Layouts`
  one-liner, page controller with `/healthz`, error html), the framework's own domains
  (people and sign-in, notifications, files, flags, approvals: ADR-058), an ADR-010 OPERATOR namespace, the web deps + web plane +
  endpoint/pubsub config. By DEFAULT WITH the web layer (`--api`, WS-D D3) it also ships
  the public `/api/v1` JSON:API: the 3-file `*_web/api/` tree (AshJsonApi router, Plug
  endpoint with KeyAuthPlug → the inherited `Samen.Web.Api.PageLimitClamp`, the two-key-
  class bearer resolver), a DENY-BY-DEFAULT `json_api` allowlist + BOUNDED `:api_read`
  (default_limit 50 / max_page_size 200) on the authored resource, the gen'd
  bounded/clamp/allowlist red-path suite, a committed `api_contract.v1.json` snapshot and
  the `api_contract` ci.sh step. `--headless` reproduces the original data-only output
  exactly.

  The generated app is **correct-by-construction**: after generation it PASSES its own
  `ci.sh` immediately, with no hand-editing. That is the load-bearing claim of this task —
  the generator's output is the gate's own reference for "shaped right."

  ## Usage

      mix samen.gen.app --module Widgetco --prefix wg --abbrev wid \\
        --target /path/to/parent_of_samen_core

  Options:

    * `--module`  (required) — the app's base module, e.g. `Widgetco`. The otp_app is the
      Macro.underscore of this (`:widgetco`).
    * `--prefix`  (required) — a **2-letter lowercase** app prefix. The aggregate's permanent abbrev is `<p>a`. It must not be
      reserved already (checked; fails closed on collision). The framework's domains bring their own abbrevs.
    * `--abbrev`  (required) — the **3-letter lowercase** abbrev for the authored vertical
      resource (e.g. `wid`). Reserved permanently in the registry.
    * `--target`  (optional) — the PARENT directory the new app dir is created under. Defaults
      to the parent of `samen_core` (i.e. the monorepo root) so `../samen_core` resolves.
    * `--web` / `--no-web` (default: `--web`, ADR-022) — emit the web layer (the `*_web/`
      tree, the framework's domains, samen_web/phoenix deps,
      web plane + endpoint config).
    * `--api` / `--no-api` (default: follows `--web`, WS-D D3) — emit the public `/api/v1`
      JSON:API layer (the `*_web/api/` tree, the deny-by-default allowlist + bounded
      `:api_read` on the authored resource, the API red-path tests, the `api_contract.v1.json`
      snapshot + ci.sh step). REQUIRES the web layer (the host router forwards `/api/v1`);
      `--no-web --api` fails closed.
    * Every web app has a `config/runtime.exs` whose prod block requires `SECRET_KEY_BASE` (the
      endpoint secret and the keyset signing key come from it); dev and test carry fixed local values.
    * `--deploy` (default: OFF, WS-D D10 / ADR-024) — emit the FAIL-HONEST deploy layer:
      `fly.toml`, `Dockerfile`, `rel/env.sh.eex`, `lib/<app>/release.ex`, a fail-CLOSED
      `config/runtime.exs` (adds to the block above a named error on any missing `DATABASE_URL` /
      `PHX_HOST` setting rather than booting insecurely; the key store's own variable is checked by the boot guard),
      and a per-app `docs/runbooks/deploy.md` with an explicit operator-TODO block. These
      artifacts compile/parse but do NOT claim a live deploy — real Fly/Neon accounts and the master key stay
      operator work. REQUIRES the web layer (`--no-web --deploy` fails closed).
    * `--key-store` (default: `file`) — where the app keeps each person's key, encrypted (ADR-057). `file`: a key directory outside
      the database (`Samen.Kms.FileBacked`); production needs a volume, and `SAMEN_KMS_KEY_DIR` names it. `database`: the managed
      key store (`Samen.Kms.DatabaseBacked`); no volume, the master key is `SAMEN_KMS_MASTER_KEYS`, a database backup holds the keys
      in encrypted form until it expires, and after a restore the erasures made since the backup are applied again. An app changes
      stores later with `mix samen.kms.import` (docs/upgrade/from-v0.1.0.md, step D42).
    * `--row-security` (default: OFF, ADR-066) — Postgres itself also limits each query to the rows of one organisation, as a second
      lock behind the framework's own policies. It emits the switch in `config/config.exs`, the migration with the policies and a test
      that proves them table by table. A production database then has two users, one that owns the tables and migrates and one the app
      serves with (the runbook of `--deploy` makes them), and each statement outside a transaction takes three more round trips.
      Another app turns it on later (`docs/guides/row-security.md`).
    * `--modules` (optional, default: none) — a comma-separated selection of the framework
      END-USER surfaces to ALSO mount over the generated app's existing mounts, at ≈0
      authored LOC (WS-E). Known surfaces: `files`, `search`, `csv`, `settings`, `billing`, `chat`.
      Passing e.g. `--modules files,search,settings` mounts those framework LiveViews AND
      surfaces them as a real MENU (a `Samen.UI` app-shell landing at `/`, via
      `<app>Web.HomeLive`). Each mountable surface mounts over what the app already
      has: `files`/`search`/`settings` over the framework's domains, `csv` over the authored
      `Vertical` domain, `billing` (the suite in which
      an organisation bills its OWN customers) over the framework's Billing: its pages are always in
      the router, and without `billing` here the app starts with `config :samen_core, Samen.Suites, off: [:billing]`. `chat` is
      RECOGNIZED but NOT auto-mounted — it needs `Samen.Scopes.Chat` in the domain lists, with its tables,
      plus a `Samen.Web.Chat.Presence` server in the supervision tree, which is beyond an
      ≈0-LOC adoption; requesting it emits a documented prerequisite comment in the router
      (see the surface→macro table in `docs/guides/generators.md`) rather than half-mounting.
      Requires the web layer (`--modules` with `--no-web`/`--headless` fails closed). Default
      OFF.
    * `--billing <provider>` (optional, default: none) — organisations pay for the app through this provider
      (each directory of `samen_core/priv/templates/payments/` is one; an unknown name is refused with the known ones). It
      emits `lib/<app>/plans.ex` (the plans, with example amounts), `mix <app>.plans.sync` (in `mix setup`), the page
      `/plan`, the setup wizard's choices, `POST /webhooks/:provider`, the configuration that writes the provider's events to
      the operator organisation's book, and `test/plans_test.exs`. The two keys are read in `config/runtime.exs`: with neither
      set the app runs and `/plan` says that payments are not set up; one without the other refuses the start.
    * `--headless` — the escape hatch: all product layers off; emits the
      data-only app (AC-G4-10). Conflicts with an explicit
      `--web`/`--api`/`--deploy`.
    * `--tag vX.Y.Z` (default: none, the app names Samen by path) — depend on the release tag of Samen (ADR-062). It must be the release
      this generator is of. The app can then live anywhere, `mix.lock` records the commit, and with `--deploy` the image is built from
      the app alone. The first such release is `v0.9.0`.
    * `--repo <address>` (with `--tag`) — the git repository the tag is in, for a fork or a mirror.
    * `--port` (optional, default 4050) — the dev HTTP port wired into the endpoint config.
    * `--no-reserve-abbrevs` — write the app's `priv/abbrev_registry.json` without a row.
      Produces an app whose resource abbrev is
      UNRESERVED — used by the red-path test to prove the compile-time gate catches a
      missing abbrev. (Default: reserve.)

  ## What it produces

      <app>/
        mix.exs                 # samen_core (+ samen_web/phoenix/bandit under --web,
                                # + ash_json_api under --api) deps
        config/{config,dev,test}.exs
        lib/<app>/{application,repo,<resource_domain>,aggregate}.ex
        lib/<app>_web/{endpoint,router,layouts,page_controller,error_html}.ex   # --web
        lib/<app>_web/api/{router,endpoint,key_auth_plug}.ex                    # --api
        priv/abbrev_registry.json  # the app's own storage abbrevs (ADR-062), named in config/config.exs
        priv/repo/migrations/…  # the substrate tables + catalog-in-tx resource migrations
        priv/ci_bootstrap.exs
        priv/anti_tautology_probe.exs
        test/{test_helper,<resource>_vault_test}.exs + test/support/data_case.ex
        test/record_api_test.exs + test/support/api_case.ex                     # --api
        test/{api_key_scope_guard,mcp_parity}_test.exs                          # --api
        schema.dict.json        # committed drift baseline (dumped from the compiled app)
        api_contract.v1.json    # --api: committed structural-break snapshot (post-compile)
        openapi.v1.json         # --api: the API as an OpenAPI document (post-compile)
        ci.sh                   # the full verifier gate, wired to the app

  The app keeps its abbrevs in a file of its own (`Samen.AbbrevRegistry`, ADR-062), so two apps may have the same one. The
  command writes nothing outside the new app.

  ## Correct-by-construction post-steps

  When `--compile` is set (the default), after writing files the generator:

    1. `mix deps.get` + `mix compile --warnings-as-errors` in the new app,
    2. dumps `schema.dict.json` (`mix samen.catalog.dump`) so the drift check is green,
    3. with `--api`, dumps `api_contract.v1.json` (`mix samen.verify.api_contract --update`)
       and `openapi.v1.json` (`mix samen.verify.openapi --update`) so the gate's `api_contract` and
       `openapi` steps are green.

  Pass `--no-compile` to only emit files (used when the caller drives compile itself).
  """

  use Mix.Task

  alias Samen.Gen.App, as: Gen

  @switches [
    module: :string,
    prefix: :string,
    abbrev: :string,
    target: :string,
    reserve_abbrevs: :boolean,
    compile: :boolean,
    web: :boolean,
    api: :boolean,
    deploy: :boolean,
    headless: :boolean,
    key_store: :string,
    row_security: :boolean,
    modules: :string,
    billing: :string,
    port: :integer,
    tag: :string,
    repo: :string
  ]

  @impl Mix.Task
  def run(argv) do
    opts = Samen.Gen.Args.parse!("samen.gen.app", argv, @switches)

    module = require_opt!(opts, :module)
    prefix = require_opt!(opts, :prefix)
    abbrev = require_opt!(opts, :abbrev)

    reserve? = Keyword.get(opts, :reserve_abbrevs, true)
    compile? = Keyword.get(opts, :compile, true)

    target = Keyword.get(opts, :target) || Gen.default_target()

    # WS-D D2 (ADR-022): web ON by default; `--headless` turns the product layers off.
    # An explicit `--web --headless` (or `--api --headless`) is contradictory — fail closed.
    headless? = Keyword.get(opts, :headless, false)

    if headless? and Keyword.get(opts, :web) == true do
      Mix.raise("mix samen.gen.app: --headless conflicts with an explicit --web")
    end

    if headless? and Keyword.get(opts, :api) == true do
      Mix.raise("mix samen.gen.app: --headless conflicts with an explicit --api")
    end

    if headless? and Keyword.get(opts, :deploy) == true do
      Mix.raise("mix samen.gen.app: --headless conflicts with an explicit --deploy")
    end

    if headless? and Keyword.get(opts, :modules) not in [nil, ""] do
      Mix.raise("mix samen.gen.app: --headless conflicts with --modules (surfaces need the web layer)")
    end

    if headless? and Keyword.get(opts, :billing) not in [nil, ""] do
      Mix.raise("mix samen.gen.app: --headless conflicts with --billing (it mounts /plan and the webhook endpoint)")
    end

    web? = if headless?, do: false, else: Keyword.get(opts, :web, true)

    # WS-D D3: the JSON:API layer follows the web layer by default (`--no-api` opts out;
    # `--api` without the web layer fails closed in Gen.validate!/1).
    api? = if headless?, do: false, else: Keyword.get(opts, :api, web?)

    # WS-D D10 (ADR-024): the deploy layer is OPT-IN (default OFF). It requires the web
    # layer — `--deploy` without the web layer fails closed in Gen.validate!/1.
    deploy? = if headless?, do: false, else: Keyword.get(opts, :deploy, false)

    spec =
      Gen.build_spec(
        module: module,
        prefix: prefix,
        abbrev: abbrev,
        target: target,
        web: web?,
        api: api?,
        deploy: deploy?,
        key_store: Keyword.get(opts, :key_store),
        row_security: Keyword.get(opts, :row_security, false),
        modules: Keyword.get(opts, :modules),
        billing: Keyword.get(opts, :billing),
        port: Keyword.get(opts, :port, 4050),
        tag: Keyword.get(opts, :tag),
        repo: Keyword.get(opts, :repo)
      )

    Gen.validate!(spec)

    if :chat in spec.modules do
      Mix.shell().info(
        "samen.gen.app: `chat` recognized but NOT auto-mounted (it needs a materialized " <>
          "Samen.Scopes.Chat mount + a Samen.Web.Chat.Presence server). A prerequisite " <>
          "comment was written into the router — see docs/guides/generators.md."
      )
    end

    if reserve?, do: Gen.reserve_abbrevs!(spec)

    Gen.write_app!(spec)

    Mix.shell().info("samen.gen.app: wrote #{spec.app_dir}")

    if compile? do
      Gen.compile_and_dump!(spec)

      dumped =
        if spec.api?, do: "schema.dict.json + api_contract.v1.json + openapi.v1.json", else: "schema.dict.json"

      Mix.shell().info("samen.gen.app: compiled + dumped #{dumped} — app is gate-ready.")
    end

    :ok
  end

  defp require_opt!(opts, key) do
    case Keyword.get(opts, key) do
      nil -> Mix.raise("mix samen.gen.app: missing required --#{key}")
      "" -> Mix.raise("mix samen.gen.app: --#{key} may not be empty")
      val -> val
    end
  end
end
