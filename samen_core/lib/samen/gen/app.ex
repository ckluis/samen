defmodule Samen.Gen.App do
  @moduledoc """
  The engine behind `mix samen.gen.app` (T6.4). Pure-ish helpers that build a spec,
  validate it fail-closed, reserve its abbrevs in its own registry, render the templated
  file set, and (optionally) compile + dump the schema dict so the app is gate-green.

  Kept out of the Mix.Task module so the generator is unit-testable without invoking the
  task's argv parsing.

  ## The generated shape (parametrized `pawchart`)

  A generated app mirrors `pawchart` — the proven, correct-by-construction reference:

    * ONE authored vertical resource with a `pii do` scalar vault field (masked by default,
      `:reveal_*` chokepoint, crypto-shreddable) + OrgScope policy.
    * ONE token-blind aggregate projection (so the C7 / aggregate-privacy verifiers scan a
      real aggregate plane).
    * the framework's own domains (ADR-058), listed in `config/config.exs` and nothing else. The app has no module, no abbrev and
      no migration of its own for them: `<ts>_samen_kernel.exs` calls the framework, which creates their tables. Every app lists
      `Samen.Scopes.Approvals` and `Samen.Scopes.Billing`.
    * ALL substrate migrations + a catalog-in-transaction resource migration (`Samen.Migration`).
    * A `ci.sh` wired to the full verifier gate + an anti-tautology probe on the vault path.

  ## The web layer (WS-D D2, ADR-022 — default ON)

  With `web?: true` (the default; `--headless` turns it off) the app is a RUNNING product:

    * the 5-file `*_web/` tree (thin emitted endpoint — the builder owns their salts/port/
      secret_key_base, ADR-022 — router of `Samen.Web.Router` macro mounts ONLY, a
      `use Samen.Web.Layouts` one-liner, page controller with `/healthz`, error html),
    * also `Samen.Scopes.Identity`, `Samen.Scopes.Primitives` and `Samen.Scopes.Support` in the list of domains. Billing and
      Support hold what the SaaS company sells and answers for (the operator workspace, ADR-010) in the rows of the operator
      organisation. What an organisation sells to its own customers is in that organisation's rows; its pages are in the
      router and answer 404 while Billing is in `off:` of `config :samen_core, Samen.Suites`, where a new app has it
      (`--modules billing` leaves it out),
    * web deps (`samen_web`/`phoenix`/`phoenix_live_view`/`phoenix_html`/`bandit`/
      `phoenix_pubsub`), the web plane in `application.ex`, endpoint/pubsub config.

  Two abbrevs come from the options: `--abbrev` (the authored resource) and `<prefix>a` (the aggregate). A collision, internal or
  against the committed registry, FAILS CLOSED in `validate!/1`; pick a different `--prefix` or `--abbrev`.

  ## The JSON:API layer (WS-D D3, ADR-022 — default ON with the web layer)

  With `api?: true` (defaults to `web?`; `--headless`/`--no-api` turn it off) the app also
  ships the public `/api/v1` JSON:API surface — the demo/driftwood shape:

    * `*_web/api/{router,endpoint,key_auth_plug}.ex` — the AshJsonApi router over the
      authored `Vertical` domain, the `Plug.Builder` pipeline (KeyAuthPlug →
      `Samen.Web.Api.PageLimitClamp` → Router; the clamp is the CANONICAL samen_web plug,
      inherited — never re-emitted, design §3 drift guard), and the two-key-class
      `Authorization: Bearer` resolver over the framework's `Samen.Scopes.Identity.ApiKey`,
    * a per-resource DENY-BY-DEFAULT `json_api` allowlist on the authored resource (a
      field absent from `show_fields` is absent from every payload — the vault field
      `secret` and `org_id` are deliberately NOT allowlisted) bound to a BOUNDED
      `:api_read` (keyset, default_limit 50 / max_page_size 200),
    * `test/support/api_case.ex` + `test/record_api_test.exs` — the gen'd bounded/clamp/
      allowlist red-path suite,
    * the MCP server at `/mcp` (`samen_mcp_route/1`: the API's read routes as tools, for the same
      key), with `test/mcp_parity_test.exs` and `test/api_key_scope_guard_test.exs`, and
    * a committed `api_contract.v1.json` snapshot + the `api_contract` ci.sh step, and the OpenAPI
      document `openapi.v1.json` + the `openapi` step
      (dumped by `compile_and_dump!/1` post-compile).

  `--api` REQUIRES the web layer (the host router forwards `/api/v1`); an `api?: true,
  web?: false` spec fails closed in `validate!/1`.
  """

  alias Samen.AbbrevRegistry

  @enforce_keys [:module, :otp_app, :prefix, :abbrev, :target, :app_dir]
  defstruct [
    :module,
    :otp_app,
    :prefix,
    :abbrev,
    :target,
    :app_dir,
    # derived resource naming
    :resource_module,
    :resource_name,
    :resource_table,
    # derived aggregate abbrev / table
    :agg_abbrev,
    :agg_table,
    # WS-D D2 (ADR-022): the web layer — flag + port
    web?: true,
    port: 4050,
    # WS-D D3 (ADR-022): the public JSON:API layer — default ON with the web layer.
    api?: true,
    # WS-D D10 (ADR-024): the fail-honest deploy layer — default OFF, opt-in via
    # `--deploy` / `mix samen.gen.deploy`. Requires the web layer (fails closed otherwise).
    deploy?: false,
    # ADR-057: where the app keeps each person's key, `:file` (a key directory) or `:database` (the managed key store).
    key_store: :file,
    # ADR-066: whether Postgres limits the rows as well (`--row-security`).
    row_security?: false,
    # WS-E: the selected framework END-USER surfaces to ALSO mount (`--modules`), as a list
    # of atoms from `@known_modules`. Default `[]` — OFF-by-default: an app generated WITHOUT
    # `--modules` is byte-for-byte unchanged. The mountable ones mount over mounts the app
    # already authors; `chat` is documented-not-mounted (needs a Chat scope + Presence).
    modules: [],
    # The payment provider an organisation pays the app through (`--billing`), or nil: no plans, no payment adapter.
    billing: nil,
    # ADR-062 section 5: the release tag of Samen the app depends on, and the repository it is in; nil = by path.
    tag: nil,
    repo: nil
  ]

  # `v0.1.0` has a tag too, but an app on it needs rows in the framework's own registry
  @first_tagged "0.9.0"
  @repo "https://github.com/ckluis/samen.git"
  @version Mix.Project.config()[:version]

  # The key stores `--key-store` recognizes.
  @key_stores %{"file" => :file, "database" => :database}

  # The framework end-user surfaces `--modules` recognizes (WS-E router macros).
  @known_modules [:chat, :files, :csv, :search, :settings, :billing]

  # The subset the generated app can mount at ≈0 authored LOC over its EXISTING mounts:
  #   * files/search — over the framework's Primitives (`File`, `SearchIndex`)
  #   * csv          — over the authored `Vertical` domain (deny-by-default resource resolve)
  #   * settings     — over the framework's Identity (`User`/`ApiKey`/`Membership`)
  #   * billing      — over the framework's Billing: an organisation bills ITS customers (what an organisation pays
  #                    the app is `--billing`, another thing)
  # `chat` is NOT here: it needs `Samen.Scopes.Chat` in the domain lists, its tables, and a running
  # `Samen.Web.Chat.Presence` — a prerequisite the generated app does not author (documented
  # in docs/guides/generators.md, emitted as a router prerequisite comment, never half-mounted).
  @mountable_modules [:files, :csv, :search, :settings, :billing]

  # The surfaces the `/menu` page lists itself: the Billing suite is in the kit's own navigation.
  @menu_modules @mountable_modules -- [:billing]

  @doc "The framework surfaces `--modules` recognizes (`chat`/`files`/`csv`/`search`/`settings`/`billing`)."
  def known_modules, do: @known_modules

  @doc "The subset of `known_modules/0` the generated app mounts at ≈0 LOC (all but `chat`)."
  def mountable_modules, do: @mountable_modules

  @doc """
  The default parent directory a generated app is created under: the parent of the
  samen_core SOURCE root, so a generated sibling's `{:samen_core, path: "../samen_core"}`
  resolves.

  `:code.priv_dir(:samen_core)` points at the app's build copy of `priv`, which is a
  SYMLINK back to the source `priv` — so `Path.expand` on the realpath of that symlink
  lands in the true source tree (not `_build`). We resolve the symlink explicitly because
  the naive `priv/../..` would otherwise sit inside `_build/<env>/lib`.
  """
  def default_target do
    priv = :code.priv_dir(:samen_core) |> to_string()

    src_priv =
      case File.read_link(priv) do
        {:ok, link_target} -> Path.expand(link_target, Path.dirname(priv))
        {:error, _} -> priv
      end

    # src_priv = .../samen_core/priv ; samen_core root = its parent ; target = grandparent.
    Path.expand(Path.join([src_priv, "..", ".."]))
  end

  @doc "Build a fully-derived generation spec from the raw options."
  def build_spec(opts) do
    module = Keyword.fetch!(opts, :module)
    prefix = Keyword.fetch!(opts, :prefix) |> to_string() |> String.downcase()
    abbrev = Keyword.fetch!(opts, :abbrev) |> to_string() |> String.downcase()
    target = Keyword.fetch!(opts, :target)

    otp_app = Macro.underscore(module) |> String.to_atom()
    app_dir = Path.join(target, to_string(otp_app))

    # The authored resource is "Record" (the clinical/domain noun); its table is
    # <abbrev>_record.
    resource_module = "#{module}.Vertical.Record"
    resource_name = "Record"
    resource_table = "#{abbrev}_record"

    agg_abbrev = prefix <> "a"
    agg_table = "#{agg_abbrev}_record_count"

    # WS-D D2 (ADR-022): the web layer is ON by default; `--headless` (web: false)
    # reproduces the original data-only output exactly.
    web? = Keyword.get(opts, :web, true)
    # WS-D D3 (ADR-022): the JSON:API layer defaults to the web flag (`--api` is ON with
    # `--web`, OFF under `--headless`). An explicit api-without-web fails in validate!/1.
    api? = Keyword.get(opts, :api, web?)
    # WS-D D10 (ADR-024): the deploy layer is OPT-IN (default OFF). It requires the web
    # layer; `deploy?: true, web?: false` fails closed in validate_against!/2.
    deploy? = Keyword.get(opts, :deploy, false)
    # WS-E: the selected end-user surfaces. Accepts a comma-separated STRING (the CLI form),
    # a list of atoms/strings, or nil/"" → []. Membership is checked fail-closed in
    # `validate_against!/2` (an unknown surface raises there, the testable guardrail).
    modules = normalize_modules(Keyword.get(opts, :modules))
    billing = if (value = Keyword.get(opts, :billing)) not in [nil, ""], do: value |> String.trim() |> String.downcase()
    # ADR-057: `--key-store file|database`; another value is refused in `validate_against!/2`.
    key_store = Map.get(@key_stores, to_string(Keyword.get(opts, :key_store) || :file), Keyword.get(opts, :key_store))
    port = Keyword.get(opts, :port, 4050)

    %__MODULE__{
      module: module,
      otp_app: otp_app,
      prefix: prefix,
      abbrev: abbrev,
      target: target,
      app_dir: app_dir,
      resource_module: resource_module,
      resource_name: resource_name,
      resource_table: resource_table,
      agg_abbrev: agg_abbrev,
      agg_table: agg_table,
      web?: web?,
      api?: api?,
      deploy?: deploy?,
      key_store: key_store,
      row_security?: Keyword.get(opts, :row_security, false) == true,
      modules: modules,
      billing: billing,
      port: port,
      tag: Keyword.get(opts, :tag),
      repo: Keyword.get(opts, :repo) || @repo
    }
  end

  # Normalize the `--modules` value to a list of atoms. A comma-separated string is the CLI
  # form; a list (atoms or strings) is accepted for programmatic callers; nil/"" → []. The
  # mapping is whitelist-first (known surface names → their atoms) so arbitrary CLI text does
  # not mint atoms; an unrecognized token is kept as an atom so `validate_against!/2` reports
  # it fail-closed (the single, unit-testable guardrail).
  defp normalize_modules(nil), do: []
  defp normalize_modules(""), do: []

  defp normalize_modules(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&to_module_atom/1)
    |> Enum.uniq()
  end

  defp normalize_modules(value) when is_list(value) do
    value
    |> Enum.map(fn
      atom when is_atom(atom) -> atom
      str when is_binary(str) -> to_module_atom(String.downcase(String.trim(str)))
    end)
    |> Enum.uniq()
  end

  defp to_module_atom(str) do
    Enum.find(@known_modules, fn known -> Atom.to_string(known) == str end) ||
      String.to_atom(str)
  end

  @doc """
  All abbrevs the generated app reserves, as `{abbrev, owner_module_string}` pairs: the aggregate and the authored resource. The
  framework's domains bring their reserved abbrevs. Load-bearing for both reservation and collision validation.
  """
  def reserved_pairs(%__MODULE__{} = s), do: [{s.agg_abbrev, "#{s.module}.Aggregate.RecordCountBySegment"}, {s.abbrev, s.resource_module}]

  @doc """
  Fail-closed validation. Raises on: bad module name, non-2-letter prefix, non-3-letter
  abbrev, any derived abbrev that collides with a DIFFERENT owner already in the registry,
  or duplicate abbrevs among the app's own derived set.
  """
  def validate!(%__MODULE__{} = s) do
    # a new app starts with an empty registry of its own; the names of the framework are refused all the same
    validate_against!(s, %{}, registry_path(s))

    if File.dir?(s.app_dir) do
      raise ArgumentError,
            "target app dir already exists: #{s.app_dir}. Refusing to overwrite."
    end

    :ok
  end

  @doc """
  The registry-parametrized core of `validate!/1` — shape checks, internal-collision
  detection, and existing-owner collision against a passed-in registry map. Pure (no file
  IO, no filesystem checks) so the generator's fail-closed rules are unit-testable without
  touching the committed registry.
  """
  def validate_against!(%__MODULE__{} = s, registry, source \\ "the registry")
      when is_map(registry) and is_binary(source) do
    with {:error, reason} <- check_tag(s), do: raise(ArgumentError, reason)

    # WS-D D3: the JSON:API surface is FORWARDED from the host web router
    # (`forward "/api/v1", …Web.Api.Endpoint`) — there is no API without the web layer.
    if s.api? and not s.web? do
      raise ArgumentError,
            "--api requires the web layer (the host router forwards /api/v1 to the API " <>
              "endpoint). Drop --no-web / --headless, or pass --no-api."
    end

    # WS-D D10 (ADR-024): the deploy layer's runtime.exs + fly.toml read PHX_HOST + the
    # endpoint port the web plane owns — there is no deploy scaffold without the web layer.
    if s.deploy? and not s.web? do
      raise ArgumentError,
            "--deploy requires the web layer (the emitted config/runtime.exs and fly.toml " <>
              "read PHX_HOST and the endpoint port the web plane owns). Drop " <>
              "--no-web / --headless."
    end

    unless s.key_store in Map.values(@key_stores) do
      raise ArgumentError,
            "--key-store must be file (a key directory outside the database, the default) or database (the managed key store), " <>
              "got #{inspect(s.key_store)}"
    end

    # WS-E: `--modules` mounts framework LiveViews over the web layer's mounts — no web,
    # no surfaces. And every requested surface must be a KNOWN one (fail closed on typos).
    if s.modules != [] and not s.web? do
      raise ArgumentError,
            "--modules requires the web layer (the surfaces are mounted over the app's " <>
              "Vertical and the framework's domains). Drop --no-web / --headless."
    end

    # `--billing` mounts a page and an endpoint, and names an adapter the generator has templates for.
    if s.billing && not s.web? do
      raise ArgumentError, "--billing requires the web layer (it mounts /plan and the webhook endpoint). Drop --no-web / --headless."
    end

    if s.billing && s.billing not in Samen.Gen.Templates.payment_providers() do
      raise ArgumentError,
            "--billing #{inspect(s.billing)} is not a payment provider the generator knows: " <>
              "#{Enum.join(Samen.Gen.Templates.payment_providers(), ", ")}."
    end

    unknown = s.modules -- @known_modules

    unless unknown == [] do
      raise ArgumentError,
            "--modules has unknown surface(s): #{inspect(unknown)}. Known surfaces are " <>
              "#{inspect(@known_modules)} (mountable at ≈0 LOC: #{inspect(@mountable_modules)}; " <>
              "`chat` is documented-with-prerequisite, not auto-mounted)."
    end

    unless Regex.match?(~r/\A[A-Z][A-Za-z0-9]*\z/, s.module) do
      raise ArgumentError,
            "--module must be a valid Elixir module alias (got #{inspect(s.module)})"
    end

    unless Regex.match?(~r/\A[a-z]{2}\z/, s.prefix) do
      raise ArgumentError,
            "--prefix must be exactly 2 lowercase letters (got #{inspect(s.prefix)})"
    end

    unless Regex.match?(~r/\A[a-z]{3}\z/, s.abbrev) do
      raise ArgumentError,
            "--abbrev must be exactly 3 lowercase letters (got #{inspect(s.abbrev)})"
    end

    pairs = reserved_pairs(s)
    abbrevs = Enum.map(pairs, &elem(&1, 0))

    dupes = abbrevs -- Enum.uniq(abbrevs)

    unless dupes == [] do
      raise ArgumentError,
            "generated abbrev set has internal collisions: #{inspect(Enum.uniq(dupes))}. " <>
              "Pick a different --prefix / --abbrev."
    end

    for {abbrev, owner} <- pairs do
      case Map.get(registry, abbrev) do
        nil ->
          if reason = Samen.Abbrev.Framework.refusal(abbrev, owner), do: raise(ArgumentError, "the app's abbrevs come from --prefix and --abbrev: #{reason}")

        ^owner -> :ok
        other ->
          raise ArgumentError, collision_message(s, abbrev, other, source)
      end
    end

    :ok
  end

  # Names the abbrev, its owner, the host(s) holding it, the registry file that was ACTUALLY read (`source`), and
  # the option the abbrev came from.
  defp collision_message(s, abbrev, other, source) do
    hosts =
      try do
        for {h, ns} <- AbbrevRegistry.load_namespaced(source).hosts, Map.get(ns, abbrev) == other, do: h
      rescue
        _ -> []
      end

    held_by =
      case hosts do
        [] -> "in the global map"
        hs -> "in host " <> Enum.map_join(hs, ", ", &inspect/1)
      end

    cause =
      if abbrev == s.agg_abbrev,
        do: "Cause: the aggregate's abbrev is --prefix (#{inspect(s.prefix)}) and an \"a\". Pick a different --prefix. ",
        else: "Pick a different --abbrev. "

    "abbrev #{inspect(abbrev)} is already reserved to #{other} #{held_by} of #{source} " <>
      "(the registry file that was read). Abbrevs are permanent and never recycled. " <> cause
  end

  @doc """
  Whether the app can take Samen by `--tag`: only the release this generator is of, because the templates are written for it. The first
  one is v0.9.0.
  """
  @spec check_tag(%__MODULE__{}, String.t()) :: :ok | {:error, String.t()}
  def check_tag(s, version \\ @version)

  def check_tag(%__MODULE__{tag: nil, repo: repo}, _version) do
    if repo in [nil, @repo], do: :ok, else: {:error, "--repo says where --tag is: pass both, or neither for an app that names Samen by path"}
  end

  def check_tag(%__MODULE__{tag: tag, repo: repo}, version) do
    cond do
      Version.compare(version, @first_tagged) == :lt -> {:error, "--tag: Samen has no release to depend on before v#{@first_tagged} (this is #{version}). Leave it out: the app names Samen by path"}
      tag != "v" <> version -> {:error, "--tag must be v#{version}, the release this generator is of (got #{inspect(tag)}). Check out the release you want and run its generator"}
      repo =~ ~r/["\\\s]|\A-/ -> {:error, "--repo is the address of a git repository, got #{inspect(repo)}"}
      true -> :ok
    end
  end

  @doc "The app's own abbrev registry (ADR-062), which its `config/config.exs` names."
  @spec registry_path(%__MODULE__{}) :: String.t()
  def registry_path(%__MODULE__{} = s), do: Path.join(s.app_dir, "priv/abbrev_registry.json")

  @doc """
  Reserve the app's abbrevs in its own registry (`registry_path/1`) through the allocator, which makes the file when it is not there.
  A row that is there is a byte no-op, and an abbrev of another owner or of the framework is refused. No other file is written.
  """
  def reserve_abbrevs!(%__MODULE__{} = s) do
    path = own_registry!(s)
    for {abbrev, owner} <- reserved_pairs(s), do: Samen.Abbrev.Allocator.reserve!(to_string(s.otp_app), abbrev, owner, path)
    :ok
  end

  # an app without a row still has the file: its config names it, and a build without it stops
  defp own_registry!(s) do
    path = registry_path(s)
    if not File.exists?(path), do: Samen.Abbrev.Allocator.write_own!(path, to_string(s.otp_app), %{})
    path
  end

  @doc "Render + write the full file set for the app (conditional on the web flag — WS-D D2)."
  def write_app!(%__MODULE__{} = s) do
    b = bindings(s)

    for {rel_path, template} <- files(s) do
      dest = Path.join(s.app_dir, render(rel_path, b))
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, render(template, b))
    end

    own_registry!(s)

    # ci.sh must be executable.
    File.chmod!(Path.join(s.app_dir, "ci.sh"), 0o755)
    :ok
  end

  @doc """
  Compile the generated app + dump its `schema.dict.json` so the committed drift baseline
  matches the compiled schema (the gate's step 1b). With the API layer (WS-D D3) also
  dumps the committed `api_contract.v1.json` structural-break snapshot and the OpenAPI document
  `openapi.v1.json`, so the generated ci.sh's `samen.verify.api_contract` and `samen.verify.openapi`
  steps are green on first run. Runs in the app dir via
  `System.cmd` so it does not disturb the generator's own build. `run` (`fn spec, mix_args -> :ok end`) is the
  seam a test replaces to record the invocations without compiling an app.
  """
  def compile_and_dump!(%__MODULE__{} = s, run \\ &run_mix!/2) when is_function(run, 2) do
    run.(s, ["deps.get"])
    deps_cache!(s, "seed")
    run.(s, ["compile", "--warnings-as-errors"])
    deps_cache!(s, "store")

    for args <- dump_steps(s), do: run.(s, args)

    if s.api? do
      run.(s, ["samen.verify.api_contract", "--version", "v1", "--update"])
      run.(s, ["samen.verify.openapi", "--router", "#{s.module}Web.Api.Router", "--version", "v1", "--update"])
    end

    :ok
  end

  @doc """
  The `mix` invocations `compile_and_dump!/1` runs AFTER the compile, in order (ADR-043 §8a, A3). The catalog dump
  comes first; then `samen.verify.catalog_meaning`, strict: a new app has no `catalog_meaning.baseline`, so a table or
  field without a description, of the app's own or of a mounted scope, stops the generator. With the
  API layer the structural-break snapshot follows (run by `compile_and_dump!/1` itself). Pure so a test can pin the
  order without compiling an app.
  """
  @spec dump_steps(%__MODULE__{}) :: [[String.t()]]
  def dump_steps(%__MODULE__{}) do
    [
      ["samen.catalog.dump", "--output", "schema.dict.json"],
      ["samen.verify.catalog_meaning"]
    ]
  end

  # ADR-053 P6 — opt-in, set only by scripts/gen_probe_guard.sh for the gen probes: seed the app's `_build` with the
  # COMPILED HEX dependencies of an earlier identical build before `compile`, store them after a green one.
  # scripts/gen_deps_cache.py is best-effort acceleration (any problem = compile from scratch) and never touches
  # samen_core / samen_web / the app: those are compiled from source by the `compile` below, every time.
  defp deps_cache!(%__MODULE__{app_dir: dir}, sub) do
    case System.get_env("SAMEN_GEN_DEPS_CACHE_HELPER") do
      nil ->
        :ok

      helper ->
        {out, _code} = System.cmd("python3", [helper, sub, dir, "--env", "test"], stderr_to_stdout: true)
        IO.write(out)
    end
  end

  defp run_mix!(%__MODULE__{app_dir: dir} = s, args) do
    env = [{"MIX_ENV", "test"}, {"MIX_QUIET", "1"}]

    case System.cmd("mix", args, cd: dir, env: env, stderr_to_stdout: true) do
      {_out, 0} ->
        :ok

      {out, code} ->
        raise "samen.gen.app post-step `mix #{Enum.join(args, " ")}` failed (exit #{code}) " <>
                "in #{s.app_dir}:\n#{out}"
    end
  end

  # ------------------------------------------------------------------ helpers

  @doc false
  # The template variable bindings. Every `<%= key %>` in a template is replaced by
  # bindings[key] (string). A tiny, dependency-free substitution engine (no EEx) keeps the
  # generator's own compile free of the target app's runtime.
  def bindings(%__MODULE__{} = s) do
    base = %{
      "module" => s.module,
      "otp_app" => to_string(s.otp_app),
      # the module name Mix looks a task up by: `mix <otp_app>.x` is `Mix.Tasks.<Macro.camelize(otp_app)>.X`, which is
      # not the app's module when that has capitals inside (`GenflagEA` is `genflag_ea`, so `GenflagEa`)
      "task_module" => Macro.camelize(to_string(s.otp_app)),
      "samen_core_path" => samen_core_rel_path(s),
      "samen_core_dep" => dep(s, "samen_core"),
      # in the base set: the headless `ci.sh` has the seam too, and renders it as ""
      "routes_step" => routes_step_binding(s),
      "text_step" => text_step_binding(s),
      "prefix" => s.prefix,
      "abbrev" => s.abbrev,
      "resource_module" => s.resource_module,
      "resource_name" => s.resource_name,
      "resource_table" => s.resource_table,
      "agg_abbrev" => s.agg_abbrev,
      "agg_table" => s.agg_table
    }

    if s.web?, do: Map.merge(base, web_bindings(s)), else: base
  end

  # WS-D D2 (ADR-022): the web-layer bindings. The endpoint salts are emitted as visible LOCAL
  # DEV/DOGFOOD constants (the pawchart idiom) — the builder OWNS them (the ADR-022 thin-endpoint
  # decision). The secret_key_base is a fixed local value emitted into config/dev.exs and
  # config/test.exs only; a production build reads SECRET_KEY_BASE in config/runtime.exs.
  defp web_bindings(%__MODULE__{} = s) do
    %{
      "samen_web_dep" => dep(s, "samen_web"),
      "samen_adapter_dep" => adapter_dep(s),
      "http_port" => to_string(s.port),
      # ≥64 bytes by construction (pad to 72), deterministic per app.
      "secret_key_base" =>
        String.pad_trailing("#{s.otp_app}_local_dogfood_secret_key_base_", 72, "0"),
      # The well-known operator org anchor (ADR-010; `Samen.Web.Operator.org_id/1`
      # resolution step 2 reads it from app env). Seeds (`--seeds`, D4) anchor the
      # operator book of business on this id.
      "operator_org_id" => "0f000000-0000-4000-8000-0000000000aa",
      # WS-E `--modules` seams. Each is "" for a default (no-`--modules`) app, so the
      # rendered router/landing are byte-for-byte unchanged; they carry content only when a
      # surface is selected. Values are computed with `s.module` interpolated DIRECTLY (never
      # via a nested `<%= module %>`) so `render/2`'s single substitution pass is exact.
      "module_mounts" => module_mounts_binding(s),
      "suites_off" => suites_off_binding(s),
      "menu_route" => menu_route_binding(s),
      "api_public_route" => api_public_route_binding(s),
      "api_suites" => api_suites_binding(s),
      "menu_nav_items" => menu_nav_items_binding(s)
    }
    |> Map.merge(payment_bindings(s))
    |> Map.merge(files_bindings(s))
  end

  # The `--billing` seams, each "" without it. A part is rendered here with the names it uses, because `render/2` never
  # scans a substituted value again.
  defp payment_bindings(%__MODULE__{} = s) do
    names = %{"module" => s.module, "otp_app" => to_string(s.otp_app), "samen_adapter_dep" => adapter_dep(s), "http_port" => to_string(s.port)}
    parts = for {name, text} <- Samen.Gen.Templates.payment_parts(s.billing), into: %{}, do: {"payments_" <> name, if(s.tag && name in ["dockerfile_mix", "dockerfile_src"], do: "", else: render(text, names))}

    Map.merge(parts, %{
      "payments_setup" => if(s.billing, do: ~s("#{s.otp_app}.plans.sync", ), else: ""),
      "onboarding_labels" =>
        if(s.billing, do: "Map.put(@current_org_labels, :plan_labels, {#{s.module}.Plans, :choices, []})", else: "@current_org_labels")
    })
  end

  # The seams of `--modules files`, each "" without it: what an upload needs (`Samen.Files`), and in production the directory it is
  # kept in. Without SAMEN_FILES_DIR a production app starts and its Files page says that it cannot take files.
  defp files_bindings(%__MODULE__{} = s) do
    parts = %{
      "files_config" => files_config(s),
      "files_runtime" => files_runtime(s),
      "files_fly" => files_fly(s),
      "files_runbook" => files_runbook(s),
      "files_readme" => files_readme()
    }

    if :files in s.modules, do: parts, else: Map.new(parts, fn {key, _} -> {key, ""} end)
  end

  defp files_config(s) do
    """


    # Uploads (`/files`): which files the app takes, and where it keeps them. Any other type is refused. In development and test they go to
    # a folder under the system temp directory; in production config/runtime.exs reads the directory from SAMEN_FILES_DIR.
    # An uploaded file is locked until a virus scanner calls it clean. Samen has none of its own: choose one in production with
    # SAMEN_FILE_SCANNER (config/runtime.exs), or name a module of yours here (`scanner:`, `Samen.Files.Scanner`).
    config :samen_core, Samen.Files,
      file_module: Samen.Scopes.Primitives.File,
      repo: #{s.module}.Repo,
      storage: Samen.Files.Storage.Local,
      max_bytes: 26_214_400,
      allowed_content_types: ~w(image/png image/jpeg application/pdf text/plain text/csv)\
    """
  end

  defp files_runtime(s) do
    """


      # --- uploaded files (SAMEN_FILES_DIR) --------------------------------------------------
      # An absolute path on storage that outlives a deploy (a mounted volume in a container), writable by the user the app runs as.
      # Without it the app starts and the Files page says that it cannot take files: nothing is kept in a temporary folder.
      # `root_must_exist`: a volume that is not mounted is noticed, instead of files being written to a disk the next deploy throws away.
      files_dir = String.trim(System.get_env("SAMEN_FILES_DIR") || "")

      if files_dir != "" do
        if Path.type(files_dir) != :absolute do
          raise "#{s.module}: SAMEN_FILES_DIR must be an absolute path, got \#{inspect(files_dir)}."
        end

        config :samen_core, Samen.Files, storage_config: %{root: files_dir, root_must_exist: true}
      end

      # --- virus scanner (SAMEN_FILE_SCANNER) ------------------------------------------------
      # "clamav": a ClamAV you installed as a program of its own; SAMEN_CLAMAV_ADDRESS is its host:port or the path of its socket. "none", or
      # nothing: uploaded files stay locked. A scanner of your own is named in config/config.exs (`Samen.Files.Scanner`); leave this unset then.
      case String.trim(System.get_env("SAMEN_FILE_SCANNER") || "") do
        "" ->
          :ok

        "none" ->
          config :samen_core, Samen.Files, scanner: Samen.Files.Scanner.Reject

        "clamav" ->
          address = String.trim(System.get_env("SAMEN_CLAMAV_ADDRESS") || "")

          if Samen.Files.Scanner.ClamAV.address(address) == {:error, :not_configured} do
            raise "#{s.module}: SAMEN_FILE_SCANNER is clamav, so SAMEN_CLAMAV_ADDRESS must be its host:port or the absolute path of its socket."
          end

          config :samen_core, Samen.Files, scanner: Samen.Files.Scanner.ClamAV, scanner_config: %{address: address}

        _other ->
          raise "#{s.module}: SAMEN_FILE_SCANNER must be clamav or none. A scanner of your own is named in config/config.exs."
      end\
    """
  end

  defp files_fly(%__MODULE__{key_store: :file}) do
    """

    # Uploaded files need a volume too, and a Fly Machine takes ONE volume. Mount it one level up and give each its own directory:
    #   destination = "/data", SAMEN_KMS_KEY_DIR = "/data/keys", SAMEN_FILES_DIR = "/data/files"
    # (docs/runbooks/deploy.md, "Uploaded files").
    """
  end

  defp files_fly(%__MODULE__{}) do
    """

    # Uploaded files are kept on a volume (docs/runbooks/deploy.md, "Uploaded files"). Create a volume named data, uncomment the mount and
    # set SAMEN_FILES_DIR = "/data/files".
    # [mounts]
    #   source = "data"
    #   destination = "/data"
    """
  end

  defp files_runbook(s) do
    """


    ## Uploaded files

    - [ ] `SAMEN_FILES_DIR` — the directory uploaded files are kept in: an absolute path on storage that outlives a deploy (a mounted volume in
          a container). Without it the app starts, and its Files page says that it cannot take files. A path that is not absolute refuses the start.

    Make the directory once and give it to the user the app runs as (`nobody`, uid 65534, in the image). The app does not make it itself: when it
    is not there, because the volume is not mounted, an upload is refused. As root on the machine:

        mkdir -p <files_dir> && chown 65534 <files_dir> && chmod 700 <files_dir>

    On Fly a machine takes one volume. The key directory, if the app has one, and the files are two directories on it, for example `/data/keys` and
    `/data/files` with the volume mounted at `/data`. Back the files up together with the database: a row without its file cannot be opened.

    ### Choose a virus scanner

    An uploaded file is locked, and nobody can open it, until a virus scanner calls it clean. `#{s.module}` brings none. Choose one:

    - [ ] **None.** Do nothing. People can upload, and nobody can open what they upload; the Files page says so.
    - [ ] **ClamAV.** A free scanner under a licence of its own (GPL version 2). It is not part of this app: you install and update it as a program
          of its own ([docs.clamav.net](https://docs.clamav.net)), on the same machine or in the same private network, and the app asks it over a
          socket. Set `SAMEN_FILE_SCANNER=clamav` and `SAMEN_CLAMAV_ADDRESS` to its `host:port` or to the path of its socket.
          In its `clamd.conf` set `StreamMaxLength 100M` (more than the largest file the app takes) and `AlertExceedsMax yes`. It has no
          password: nobody but the app may reach its port. It keeps its list of viruses in memory, so give it a few gigabytes.
    - [ ] **A scanner of your own.** Write a module with `@behaviour Samen.Files.Scanner`, name it in `config/config.exs`
          (`config :samen_core, Samen.Files, scanner: ...`) and leave `SAMEN_FILE_SCANNER` unset.

    Then ask the running app whether the scanner works. It sends a harmless line and the test file every scanner knows, and answers `:ok`:

        bin/#{s.otp_app} rpc 'IO.inspect(Samen.Files.check_scanner())'

    Files uploaded before there was a scanner are scanned within a quarter of an hour. When the scanner is away, new files wait, locked.\
    """
  end

  defp files_readme do
    """


    ## Uploaded files (`/files`)

    `config/config.exs` lists the types and the size the app takes. In production set `SAMEN_FILES_DIR` to an absolute path on storage that outlives a
    deploy, and make the directory first; without it the Files page says that the app cannot take files. An uploaded file is
    locked until a virus scanner calls it clean. The app brings none: `SAMEN_FILE_SCANNER=clamav` with `SAMEN_CLAMAV_ADDRESS` asks a ClamAV you
    installed yourself, or name a module of your own (`Samen.Files.Scanner`).\
    """
  end

  # The `<%= routes_step %>` seam of `ci.sh`: a headless app has no router to judge ("" there).
  defp routes_step_binding(%__MODULE__{web?: false}), do: ""

  defp routes_step_binding(%__MODULE__{}) do
    """


    # 13f. Every route comes from a framework macro, asks who is there before it answers, or is public with a written reason in
    #     `config :samen_core, :public_routes`.
    echo "--- step 13f/18: mix samen.verify.routes (no open route without a reason)"
    mix samen.verify.routes
    echo "    PASSED"\
    """
  end

  # The `<%= text_step %>` seam of `ci.sh`: the texts and the dates of the pages. A headless app has none.
  defp text_step_binding(%__MODULE__{web?: false}), do: ""

  defp text_step_binding(%__MODULE__{}) do
    """


    # 13h. A text for people passes through Gettext (`{gettext("Save")}`), so the app can say it in another language. The texts that do not are counted
    #     per file in priv/text_baseline.tsv, which has none in a new app and only goes down.
    echo "--- step 13h/18: mix samen.verify.text (texts pass through Gettext)"
    mix samen.verify.text
    echo "    PASSED"

    # 13i. A date or a time for people is written by Samen.Format, in the reader's language and time zone. The ones written by hand are counted per file in
    #     priv/dates_baseline.tsv, which has none in a new app and only goes down.
    echo "--- step 13i/18: mix samen.verify.dates (dates pass through Samen.Format)"
    mix samen.verify.dates
    echo "    PASSED"\
    """
  end

  # The `<%= api_public_route %>` seam of `config/config.exs`: the JSON:API is one more route the router itself does not guard.
  defp api_public_route_binding(%__MODULE__{api?: true}),
    do: ~s|,\n  "* /api/v1" => "the API checks the key itself (KeyAuthPlug in its endpoint); without a key it answers no rows"|

  defp api_public_route_binding(%__MODULE__{}), do: ""

  # The `<%= api_suites %>` seam of `config/config.exs`: the framework's resources that the app's JSON:API serves.
  defp api_suites_binding(%__MODULE__{api?: true}),
    do: "\n\n# A program with an API key sends and lists the feedback of its organization: `/api/v1/feedback`.\nconfig :samen_core, Samen.Scopes.Support, json_api: true"

  defp api_suites_binding(%__MODULE__{}), do: ""

  # --------------------------------------------------------------- WS-E `--modules` seams

  # True when the app should ship the `Samen.UI` menu landing (`HomeLive` at `/menu`): the web
  # layer is on AND at least one MOUNTABLE surface was selected (a `chat`-only request mounts
  # nothing, so no menu is emitted).
  defp home?(%__MODULE__{web?: web?, modules: mods}),
    do: web? and Enum.any?(mods, &(&1 in @menu_modules))

  defp selected_mountable(%__MODULE__{modules: mods}),
    do: Enum.filter(@mountable_modules, &(&1 in mods))

  # The `<%= module_mounts %>` router block: the framework surface macro calls (files/search
  # csv over Vertical, all others over the framework's domains), plus — when `chat` was
  # requested — a documented prerequisite comment (NOT a mount). "" when nothing was selected.
  defp module_mounts_binding(%__MODULE__{web?: false}), do: ""

  defp module_mounts_binding(%__MODULE__{module: mod} = s), do: selected_mounts(s) <> if(:billing in s.modules, do: "", else: billing_mount(mod))

  # The billing pages of a new app are there and switched off (`suites_off_binding/1`): one word in the config turns them on.
  defp billing_mount(mod) do
    "\n\n" <>
      "    # The pages for an organisation that bills its own customers. They answer 404 while Billing is in `off:` of\n" <>
      "    # `config :samen_core, Samen.Suites` (config/config.exs).\n" <> mount_line(:billing, mod)
  end

  # The `<%= suites_off %>` seam of `config/config.exs`: Billing, unless `--modules billing` asks for its pages.
  defp suites_off_binding(%__MODULE__{modules: modules}), do: if(:billing in modules, do: "[]", else: "[:billing]")

  defp selected_mounts(%__MODULE__{modules: []}), do: ""

  defp selected_mounts(%__MODULE__{module: mod} = s) do
    mounts = Enum.map(selected_mountable(s), &mount_line(&1, mod))
    chat = if :chat in s.modules, do: [chat_prerequisite_comment(mod)], else: []

    body = mounts ++ chat

    case body do
      [] ->
        ""

      lines ->
        joined = Enum.map_join(s.modules, ",", &Atom.to_string/1)

        "\n\n" <>
          "    # --- Selected end-user surfaces (--modules #{joined}) — WS-E framework\n" <>
          "    #     macros, mounted over this app's existing mounts at ≈0 authored LOC.\n" <>
          Enum.join(lines, "\n")
    end
  end

  # Each mountable surface carries the `@current_org_labels` seam (the `:authn`
  # prod gate — see the router template) so a generated prod app never resolves an
  # arbitrary org/user via `?org=`/`?user=`.
  #
  # B-SEC (luminary pre-merge) — that seam alone was NOT the whole guarantee it claimed to
  # be: `Samen.Web.CurrentOrg.resolve/3` runs in `mount/3`, and every framework tenant
  # LiveView then re-derived the org from `params["org"]` in `handle_params/3`, which LV
  # 1.2.9 runs on the initial DEAD RENDER. The seam is now backed by two structural
  # controls the route macros themselves emit — `{Samen.Web.TenantAuthz, :require_tenant}`
  # on every tenant `live_session` (the on_mount halt that preempts `handle_params`) and
  # `Samen.Web.CurrentOrg.reresolve/2` in every tenant `handle_params` (a `?org=` may only
  # SELECT among the principal's authorized orgs) — so the claim holds by construction and
  # a generated app inherits both at ≈0 authored LOC. The settings mount ALSO opts into
  # `spine_totp: true`: this app mounts the framework Identity spine, so its
  # `/settings/security` surface exposes the REAL TOTP-enrollment route
  # (`/settings/security/2fa`) instead of the honest "managed by your identity
  # provider" placeholder — 2FA is reachable, not dormant (Addendum 2).
  defp mount_line(:files, mod),
    do: "    samen_files_routes(:files, Samen.Scopes.Primitives, repo: #{mod}.Repo, labels: @current_org_labels)"

  defp mount_line(:search, mod),
    do: "    samen_search_routes(:search, Samen.Scopes.Primitives, repo: #{mod}.Repo, labels: @current_org_labels)"

  defp mount_line(:csv, mod),
    do: "    samen_csv_routes(:csv, #{mod}.Vertical, repo: #{mod}.Repo, labels: @current_org_labels)"

  defp mount_line(:settings, mod),
    do:
      "    samen_settings_routes(:settings, Samen.Scopes.Identity,\n" <>
        "      repo: #{mod}.Repo,\n" <>
        "      labels: @current_org_labels,\n" <>
        "      spine_totp: true,\n" <>
        "      spine_sessions: true\n" <>
        "    )"

  defp mount_line(:billing, mod),
    do: "    samen_module_routes(:billing, Samen.Scopes.Billing, repo: #{mod}.Repo, labels: @current_org_labels)"

  defp chat_prerequisite_comment(mod) do
    "    # chat requested but NOT auto-mounted: it needs Samen.Scopes.Chat in both domain lists of the config,\n" <>
      "    # a migration to the version of the framework's schema that has its tables, and {Samen.Web.Chat.Presence,\n" <>
      "    # pubsub_server: #{mod}.PubSub} in the supervision tree. After those, mount it with\n" <>
      "    #   samen_chat_routes(:chat, Samen.Scopes.Chat, repo: #{mod}.Repo, labels: %{pubsub: #{mod}.PubSub})\n" <>
      "    # See docs/guides/generators.md → \"Mountable surfaces\"."
  end

  # The `<%= menu_route %>` seam: `/` is always the signed-out page (`PageController.index`, one call into
  # `Samen.Web.Home.RootPage`). The `Samen.UI` menu (`HomeLive`) of a `--modules` app is served at `/menu`, and
  # only when a mountable surface is selected; "" otherwise.
  # NB: the route lives inside `scope "/", <App>Web do`, which ALIASES the scope — so the LiveView is named
  # RELATIVE to `<App>Web` (a fully-qualified `<App>Web.HomeLive` would double-prefix to
  # `<App>Web.<App>Web.HomeLive`). Same reason `PageController` is bare here.
  defp menu_route_binding(%__MODULE__{} = s) do
    if home?(s), do: ~s|\n    live("/menu", HomeLive)|, else: ""
  end

  # The `<%= menu_nav_items %>` seam: the `Samen.UI.nav_item`s for the `:extra` "Product" nav
  # group in `HomeLive` (only emitted when `home?/1`). "" otherwise. The `\#{@org_id}` is a
  # LITERAL HEEx interpolation preserved into the emitted template (escaped so it is not
  # interpolated here at generation time).
  defp menu_nav_items_binding(%__MODULE__{} = s) do
    @menu_modules
    |> Enum.filter(&(&1 in s.modules))
    |> Enum.map_join("\n", &nav_item_line/1)
  end

  defp nav_item_line(:files),
    do: ~s|                <.nav_item label={gettext("Files")} href={"/files?org=\#{@org_q}"} />|

  defp nav_item_line(:search),
    do: ~s|                <.nav_item label={gettext("Search")} href={"/search?org=\#{@org_q}"} />|

  defp nav_item_line(:csv),
    do: ~s|                <.nav_item label={gettext("CSV import")} href={"/csv/import/record?org=\#{@org_q}"} />|

  defp nav_item_line(:settings),
    do: ~s|                <.nav_item label={gettext("Settings")} href={"/settings?org=\#{@org_q}"} />|

  # What follows the name of a package of Samen in `deps`. Each package names samen_core by path; `override: true` says that all of them
  # get the app's one. Git fetches the whole repository for each package, so the paths between them hold.
  defp dep(%__MODULE__{tag: nil} = s, "samen_core"), do: ~s(path: "#{samen_core_rel_path(s)}")
  defp dep(%__MODULE__{tag: nil} = s, "samen_web"), do: ~s(path: "#{samen_web_rel_path(s)}")
  defp dep(%__MODULE__{} = s, "samen_core"), do: git_dep(s, "samen_core") <> ", override: true"
  defp dep(%__MODULE__{} = s, package), do: git_dep(s, package)

  # Up to the name of the package: the kernel names no vendor, the template that takes an adapter does (ADR-038 §8.3).
  defp adapter_dep(%__MODULE__{tag: nil} = s), do: ~s(path: "#{samen_web_rel_path(s)}/../)
  defp adapter_dep(%__MODULE__{} = s), do: ~s(git: "#{s.repo}", tag: "#{s.tag}", subdir: ")

  defp git_dep(s, package), do: adapter_dep(s) <> package <> ~s(")

  @doc """
  The relative path from the generated app dir to the samen_core SOURCE root, used for the
  `{:samen_core, path: ...}` dep. Computed so a generated app resolves samen_core no matter
  where it is placed (a direct sibling → `../samen_core`; a nested scratch dir → the correct
  deeper relative path). An app that takes Samen by its tag has the source below its own `deps/`.
  """
  def samen_core_rel_path(%__MODULE__{tag: tag}) when tag != nil, do: "deps/samen_core/samen_core"

  def samen_core_rel_path(%__MODULE__{app_dir: app_dir}) do
    samen_core_root = Path.join(default_target(), "samen_core") |> Path.expand()
    rel_path(Path.expand(app_dir), samen_core_root)
  end

  @doc """
  As `samen_core_rel_path/1`, for the samen_web SOURCE root (a sibling of samen_core) —
  the `{:samen_web, path: ...}` dep of a `--web` app (WS-D D2 / ADR-009).
  """
  def samen_web_rel_path(%__MODULE__{app_dir: app_dir}) do
    samen_web_root = Path.join(default_target(), "samen_web") |> Path.expand()
    rel_path(Path.expand(app_dir), samen_web_root)
  end

  # Relative path FROM `from_dir` TO `to_dir`, emitting `..` segments as needed (unlike
  # `Path.relative_to/2`, which returns the absolute path when `to` is not a descendant of
  # `from`). Both args must be absolute.
  defp rel_path(from_dir, to_dir) do
    from = Path.split(from_dir)
    to = Path.split(to_dir)
    common = common_prefix_length(from, to, 0)

    ups = List.duplicate("..", length(from) - common)
    downs = Enum.drop(to, common)

    case ups ++ downs do
      [] -> "."
      parts -> Path.join(parts)
    end
  end

  defp common_prefix_length([h | t1], [h | t2], n), do: common_prefix_length(t1, t2, n + 1)
  defp common_prefix_length(_, _, n), do: n

  @doc false
  def render(template, bindings) do
    # ONE pass over the template: a substituted value is never scanned again, so a value that itself holds `<%= key %>`
    # (a free-text `--description`) is emitted literally instead of being expanded by whichever binding comes later. A
    # key with no binding is left as written; for a duplicated key the first binding wins (as the sequential form did).
    lookup = Enum.reduce(bindings, %{}, fn {k, v}, acc -> Map.put_new(acc, to_string(k), v) end)

    Regex.replace(~r/<%= (\w+) %>/, template, fn whole, key ->
      case lookup do
        %{^key => value} -> to_string(value)
        _ -> whole
      end
    end)
  end

  # ------------------------------------------------------------------ file set
  # {relative_path_template, contents_template}
  defp files(%__MODULE__{web?: web?, api?: api?, deploy?: deploy?} = s) do
    base = Samen.Gen.Templates.files(web?, api?, deploy?, s.key_store, if(s.tag, do: :tag, else: :path), s.row_security?)

    # WS-E: the `Samen.UI` menu landing rides ONLY when a mountable surface was selected —
    # so a default (no-`--modules`) app emits the exact same file set as today. Appended (not
    # threaded through Templates.files/4) so the file-set unit tests stay byte-exact.
    home = if home?(s), do: [{"lib/<%= otp_app %>_web/home_live.ex", Samen.Gen.Templates.home_live_ex()}], else: []
    base ++ home ++ Samen.Gen.Templates.payment_files(s.billing)
  end
end
