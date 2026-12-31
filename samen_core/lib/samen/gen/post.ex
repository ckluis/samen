defmodule Samen.Gen.Post do
  @moduledoc """
  The engine behind the POST-APP generators (WS-D D7a; design.md §1.1 "Post-app
  generators"; ACs AC-G4-7 / AC-G26-1 / AC-G26-3): `mix samen.gen.scope` and
  `mix samen.gen.resource`. Where `Samen.Gen.App` scaffolds a whole app from zero,
  these ADD to an app that already exists — the second scope, the second resource —
  so *every resource after the first is scaffolded, not hand-copied against a prose
  checklist* (scope-authoring §10).

  Reuses the `Samen.Gen.App` engine primitives verbatim: the same pure `<%= key %>`
  substitution (`render/2`), the same fail-closed abbrev validation
  (`validate_against!`-shaped rules), and the same append-only registry reservation
  (`reserve_abbrevs!` — the CURRENT mechanism; ADR-023/D8 upgrades it to the
  host-namespaced allocator later, and this module routes through whatever
  `Samen.Gen.App.reserve_abbrevs!/2` becomes). No new template ENGINE.

  ## What `mix samen.gen.scope` emits (into an existing app dir)

  A new authored **domain module** (`<App>.<Scope>` — an `Ash.Domain`), registered in
  BOTH config lists (the app's own `ash_domains` and `:samen_core, :host_domains`, so the verifier
  gate scans it). A scope is a namespace the vertical author owns; `gen.resource` then
  lands Tier-0 resources into it. The scope module is emitted EMPTY (no resources yet)
  and `gen.resource` appends resources + wires the domain's `resources do … end`.

  It ALSO emits (once per app, on the first `gen.scope`) the app-local AUTHN-COVERAGE
  GUARD `test/tenant_authn_coverage_test.exs` and prints an authn-wired router snippet
  (`scope_router_guidance/1`). Together these close the W4-H2 ergonomics gap: adding a
  business-domain vertical (the CRM/Support/Work/Marketing pattern) is now GUIDED toward the
  labeled mount AND CAUGHT (a bare unlabeled tenant mount that reopens the W4 cross-tenant
  PII leak flips the guard at `mix test`) — correct-by-construction via the Batch-7 pattern.

  ## What `mix samen.gen.resource` emits (into an existing scope)

  Per the malleability ladder (scope-authoring §7) the default is a **Tier-0 config
  resource**: org-scoped (OrgScope on reads), **admin-gated writes** (RoleAtLeast
  `:admin` on create/update/destroy — the doc's "bounded-enum + admin-gated" shape),
  a bounded-enum `status` column, plain label columns, and ONE scalar `pii do` vault
  field (so the vault-routing red path is non-vacuous). It emits:

    * the resource module on the `use Samen.Resource` base macro idiom (Tier-3 code
      composition — the malleability ladder's most-capable rung, which a Tier-0
      *resource* is authored on: substrate inherited, only the 20% authored);
    * a `Samen.Migration` (abbrev-prefixed columns + `catalog_sync`) for the table;
    * the abbrev registry append (the current append-only mechanism);
    * the resource wired into its domain's `resources do … end`;
    * the FOUR mandated G26 test files as thin `Samen.RedPath` macro calls
      (policy matrix + masked-by-default PII, RBAC admin-gate red path, vault
      routing, catalog-parity red path) + a per-resource `anti_tautology_probe.exs`.

  The four files target the app's `{Org,User,Membership}` (the framework's Identity, or the
  app's own mount of it: `Samen.Gen.AppSource.identity/2`) as the org anchor / RBAC subjects — the
  same substrate the flagship probe boots against.

  ## Fail-closed

  `validate!/1` refuses: a non-existent app dir, a scope/resource module that already
  exists in the app, a non-3-letter abbrev, an abbrev colliding with a DIFFERENT owner
  in the app's OWN host namespace or the global cross-host net (host-scoped permanence —
  ADR-006/ADR-025, checked via `AbbrevRegistry.validate_host/4`), and (for
  `gen.resource`) a target scope domain that is not present in the app.
  """

  alias Samen.Gen.App
  alias Samen.Gen.AppSource
  alias Samen.Gen.FieldFiles
  alias Samen.Gen.FieldSpec
  alias Samen.Gen.FieldTypeMenu
  alias Samen.Gen.PostTemplates
  alias Samen.AbbrevRegistry

  # ===========================================================================
  # Scope generation
  # ===========================================================================

  defmodule ScopeSpec do
    @moduledoc false
    # A fully-derived `mix samen.gen.scope` spec.
    @enforce_keys [:app_module, :otp_app, :app_dir, :scope, :scope_module]
    defstruct [:app_module, :otp_app, :app_dir, :scope, :scope_module]
  end

  @doc """
  Build a scope spec. `opts`: `:app_dir` (the existing app root), `:scope` (the scope
  base name, e.g. `Crm`). The app module + otp_app are read from the app dir's mix.exs.
  """
  def build_scope_spec(opts) do
    app_dir = Keyword.fetch!(opts, :app_dir) |> Path.expand()
    scope = Keyword.fetch!(opts, :scope) |> to_string()
    {app_module, otp_app} = read_app_identity!(app_dir)

    %ScopeSpec{
      app_module: app_module,
      otp_app: otp_app,
      app_dir: app_dir,
      scope: scope,
      scope_module: "#{app_module}.#{scope}"
    }
  end

  @doc "Fail-closed validation for a scope spec."
  def validate_scope!(%ScopeSpec{} = s) do
    unless File.dir?(s.app_dir) do
      raise ArgumentError, "app dir does not exist: #{s.app_dir}"
    end

    unless Regex.match?(~r/\A[A-Z][A-Za-z0-9]*\z/, s.scope) do
      raise ArgumentError, "--scope must be a valid Elixir module alias (got #{inspect(s.scope)})"
    end

    scope_file = scope_file_path(s)

    if File.exists?(scope_file) do
      raise ArgumentError,
            "scope #{s.scope_module} already exists (#{scope_file}). Refusing to overwrite."
    end

    :ok
  end

  @doc """
  Write the scope domain module + register it in both domain lists (`ash_domains` + `:host_domains`) + emit the
  app-local AUTHN-COVERAGE GUARD test (W4-H2 defense-in-depth; idempotent — written once,
  on the first `gen.scope`, left as-is on later runs). The guard is the failing-until-wired
  half of the ergonomics fix: the moment an author adds a business-domain tenant mount
  WITHOUT `labels: @current_org_labels`, it trips at `mix test` (the guided half is
  `scope_router_guidance/1`, printed by the task).
  """
  def write_scope!(%ScopeSpec{} = s) do
    b = scope_bindings(s)
    dest = scope_file_path(s)
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, App.render(Samen.Gen.PostTemplates.scope_module(), b))

    register_domain!(s.app_dir, s.scope_module)
    write_authn_coverage_guard!(s, b)
    :ok
  end

  @doc """
  The AUTHN-WIRED router snippet `mix samen.gen.scope` prints so an author copies the SAFE
  (labeled) tenant mount, never a BARE one (the W4 BLOCKER-1 leak). The `labels:
  @current_org_labels` merge is the load-bearing seam — a bare `samen_*_routes` mount reopens
  the unauthenticated cross-tenant PII read (ADR-031). Illustrative for a business-domain
  scope; the author picks the framework module kind matching this scope.
  """
  def scope_router_guidance(%ScopeSpec{} = s) do
    kind = Macro.underscore(s.scope)

    """
    To expose #{s.scope} on the TENANT plane, add an AUTHN-WIRED mount to
    lib/#{s.otp_app}_web/router.ex inside the bare `scope "/"` block. CARRY
    `labels: @current_org_labels` so the `:authn` prod gate governs actor resolution — a BARE
    unlabeled tenant mount is the pawchart cross-tenant PII leak (dogfood W4 BLOCKER-1, ADR-031):

        samen_module_routes(:#{kind}, #{s.scope_module}, repo: #{s.app_module}.Repo, labels: @current_org_labels)

    The emitted guard test/tenant_authn_coverage_test.exs FAILS until every tenant mount
    carries the seam.
    """
  end

  # Emit the app-local authn-coverage guard test — idempotent (a first-run artifact; later
  # `gen.scope` runs leave the existing guard untouched, so it is authored ONCE per app).
  @doc false
  def write_authn_coverage_guard!(%ScopeSpec{} = s, bindings \\ nil) do
    bindings = bindings || scope_bindings(s)
    dest = Path.join(s.app_dir, "test/tenant_authn_coverage_test.exs")

    unless File.exists?(dest) do
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, App.render(Samen.Gen.PostTemplates.tenant_authn_coverage_test(), bindings))
    end

    :ok
  end

  # ===========================================================================
  # Resource generation
  # ===========================================================================

  defmodule ResourceSpec do
    @moduledoc false
    # A fully-derived `mix samen.gen.resource` spec.
    @enforce_keys [
      :app_module,
      :otp_app,
      :app_dir,
      :scope,
      :scope_module,
      :resource,
      :resource_module,
      :abbrev,
      :table
    ]
    defstruct [
      :app_module,
      :otp_app,
      :app_dir,
      :scope,
      :scope_module,
      :resource,
      :resource_module,
      :abbrev,
      :table,
      :migration_ts,
      # WS-D D7a `--live`: also scaffold index/show/form LiveViews on `Samen.UI`.
      live?: false,
      # ADR-036 H7 (T15): the `pii do` vault field's LOGICAL type, one of
      # `Samen.Gen.FieldTypeMenu.menu/0`. Defaults to "string" — byte-identical to
      # pre-T15 output when `--field-type` is omitted.
      field_type: "string",
      # ADR-040 §5.8 (T37h) `--archivable`: emit the resource with `archivable: true`
      # (full E6 soft-delete substrate) + the migration's `archived_at` column.
      # Defaults to `false` — byte-identical to pre-T37h output when omitted.
      archivable?: false,
      # ADR-043 §8a (A3): the resource's catalog description (`mix samen.gen.resource --description`). `nil` only for a
      # spec built by a caller that never emits the resource; `validate_resource!/2` refuses it.
      description: nil,
      # The fields stated on the command line (`Samen.Gen.FieldSpec`). `[]`: the scaffold's own fields.
      fields: []
    ]
  end

  @doc """
  Build a resource spec. `opts`: `:app_dir`, `:scope` (the target scope base name),
  `:resource` (the resource base name, e.g. `Widget`), `:abbrev` (3 lowercase letters),
  `:field_type` (optional — one of `Samen.Gen.FieldTypeMenu.menu/0`, default `"string"`;
  ADR-036 H7/T15's full type menu for the ONE scalar `pii do` vault field), `:fields` (optional — a list of
  `Samen.Gen.FieldSpec`; the resource then has exactly these fields instead of the scaffold's).
  """
  def build_resource_spec(opts) do
    app_dir = Keyword.fetch!(opts, :app_dir) |> Path.expand()
    scope = Keyword.fetch!(opts, :scope) |> to_string()
    resource = Keyword.fetch!(opts, :resource) |> to_string()
    abbrev = Keyword.fetch!(opts, :abbrev) |> to_string() |> String.downcase()
    field_type = Keyword.get(opts, :field_type, "string") |> to_string()
    {app_module, otp_app} = read_app_identity!(app_dir)

    scope_module = "#{app_module}.#{scope}"

    %ResourceSpec{
      app_module: app_module,
      otp_app: otp_app,
      app_dir: app_dir,
      scope: scope,
      scope_module: scope_module,
      resource: resource,
      resource_module: "#{scope_module}.#{resource}",
      abbrev: abbrev,
      table: "#{abbrev}_#{Macro.underscore(resource)}",
      migration_ts: Keyword.get(opts, :migration_ts, next_migration_ts(app_dir)),
      live?: Keyword.get(opts, :live, false),
      field_type: field_type,
      archivable?: Keyword.get(opts, :archivable, false),
      description: Keyword.get(opts, :description),
      fields: opts |> Keyword.get(:fields, []) |> FieldFiles.resolve_refs!(app_dir, app_module, scope)
    }
  end

  @doc """
  Why `description` cannot be the catalog description of the resource `resource` (table `table`): `[]` when it can.
  A missing one is `["is missing"]`. The quality rules are `Samen.CatalogMeaning.description_problems/2` — the very
  function `mix samen.verify.catalog_meaning` applies, so the generator refuses exactly what the verifier would flag.
  """
  @spec description_problems(String.t() | nil, String.t(), String.t()) :: [String.t()]
  def description_problems(nil, _resource, _table), do: ["is missing"]

  def description_problems(description, resource, table) when is_binary(description) do
    Samen.CatalogMeaning.description_problems(description, [resource, Macro.underscore(resource), table])
  end

  @doc """
  Fail-closed validation for a resource spec. Optionally pass a registry map
  (`validate_resource!/2`) to make the abbrev-collision rule unit-testable without
  touching the committed registry.

  The registry map is the resource's OWN host namespace (`%{abbrev => owner}`) — the
  same host (`s.otp_app`) the allocator (`reserve_abbrevs!/2`) writes into. The
  abbrev-collision rule is routed through `AbbrevRegistry.validate_host/4` (ADR-025
  D7/D8-P2-1) so validate and reserve share ONE rule and the refusal message names the
  correct location (host namespace vs. GLOBAL cross-host net), not a blanket "global
  registry". Because the committed registry has no `hosts` key yet, `load/0`'s flattened
  view equals the legacy flat map, so `validate_resource!/1` is unchanged in behavior.
  """
  def validate_resource!(%ResourceSpec{} = s), do: validate_resource!(s, AbbrevRegistry.load(AbbrevRegistry.path_for(s.app_dir)))

  def validate_resource!(%ResourceSpec{} = s, registry) when is_map(registry) do
    unless File.dir?(s.app_dir) do
      raise ArgumentError, "app dir does not exist: #{s.app_dir}"
    end

    unless Regex.match?(~r/\A[A-Z][A-Za-z0-9]*\z/, s.resource) do
      raise ArgumentError,
            "--resource must be a valid Elixir module alias (got #{inspect(s.resource)})"
    end

    unless Regex.match?(~r/\A[a-z]{3}\z/, s.abbrev) do
      raise ArgumentError, "--abbrev must be exactly 3 lowercase letters (got #{inspect(s.abbrev)})"
    end

    # ADR-036 H7 (T15) — closed-world: an unknown --field-type is refused, not
    # silently defaulted (the same fail-closed discipline `Samen.CustomFields`
    # applies to its own type menu).
    unless Samen.Gen.FieldTypeMenu.valid?(s.field_type) do
      raise ArgumentError,
            "--field-type must be one of #{inspect(Samen.Gen.FieldTypeMenu.menu())} " <>
              "(got #{inspect(s.field_type)})"
    end

    # The target scope must already be a registered domain in the app (gen.scope first).
    unless File.exists?(scope_file_path_for(s.app_dir, s.app_module, s.scope)) do
      raise ArgumentError,
            "target scope #{s.scope_module} does not exist. Run " <>
              "`mix samen.gen.scope --scope #{s.scope}` first."
    end

    resource_file = resource_file_path(s)

    if File.exists?(resource_file) do
      raise ArgumentError,
            "resource #{s.resource_module} already exists (#{resource_file}). Refusing to overwrite."
    end

    # ADR-006 permanence, host-scoped (ADR-025 D7/D8-P2-1): route the collision rule
    # through `AbbrevRegistry.validate_host/4` so validate and the allocator's reserve
    # share ONE rule. The passed `registry` IS this app's host namespace (the same host
    # `s.otp_app` the reserve path writes into), so a cross-host abbrev the allocator
    # would namespace fine is no longer refused, and the refusal message names the host
    # namespace (not a blanket "global registry"). `validate_host/4` still fails closed
    # on a different owner in this host OR in the global cross-host net.
    host = to_string(s.otp_app)
    namespaced = %{global: %{}, hosts: %{host => registry}}

    case AbbrevRegistry.validate_host(namespaced, host, s.abbrev, s.resource_module) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message
    end

    validate_description!(s)
    validate_fields!(s)
  end

  defp validate_fields!(%ResourceSpec{fields: fields, field_type: field_type}) do
    if fields != [] and field_type != "string" do
      raise ArgumentError, "--field-type is the type of the scaffold's vault field; with field specs, state the field: `secret:#{field_type}:vault`"
    end

    for f <- fields, problems = FieldSpec.description_problems(f), problems != [] do
      raise ArgumentError, "the description of the field #{f.name} #{Enum.join(problems, "; ")} (the rules of `mix samen.verify.catalog_meaning`)"
    end

    :ok
  end

  defp validate_description!(%ResourceSpec{description: description, resource: resource, table: table}) do
    case description_problems(description, resource, table) do
      [] ->
        :ok

      problems ->
        raise ArgumentError,
              "--description #{Enum.join(problems, "; ")} " <>
                "(the catalog-meaning rules of `mix samen.verify.catalog_meaning`; ADR-043 §8a)"
    end
  end

  @doc "The single `{abbrev, owner}` pair this resource reserves."
  def reserved_pairs(%ResourceSpec{} = s), do: [{s.abbrev, s.resource_module}]

  @doc """
  Reserve the resource's abbrev via the ADR-023 allocator (`Samen.Abbrev.Allocator`),
  writing into the app's HOST namespace (`s.otp_app`) — the human never hand-edits
  `abbrev_registry.json`. Append-only + idempotent + fail-closed on cross-owner collision
  within the host namespace *or* the global cross-host net. `path` defaults to the
  registry of the app (`AbbrevRegistry.path_for/1`: its own, or the shared one); probes/tests pass a scratch copy.
  """
  def reserve_abbrevs!(%ResourceSpec{} = s, path \\ nil) do
    path = path || AbbrevRegistry.path_for(s.app_dir)

    for {abbrev, owner} <- reserved_pairs(s) do
      Samen.Abbrev.Allocator.reserve!(to_string(s.otp_app), abbrev, owner, path)
    end

    :ok
  end

  @doc """
  Write the resource module + its migration + the FOUR G26 test files + the
  per-resource anti-tautology probe, and wire the resource into its scope domain.
  """
  def write_resource!(%ResourceSpec{} = s) do
    b = resource_bindings(s)

    files = [
      {:resource, resource_rel_path(s), Samen.Gen.PostTemplates.resource_module()},
      {:migration, "priv/repo/migrations/#{s.migration_ts}_add_#{Macro.underscore(s.resource)}.exs",
       Samen.Gen.PostTemplates.resource_migration()},
      {:policy_matrix, "test/#{test_stem(s)}_policy_matrix_test.exs",
       Samen.Gen.PostTemplates.policy_matrix_test()},
      {:rbac, "test/#{test_stem(s)}_rbac_red_path_test.exs", Samen.Gen.PostTemplates.rbac_red_path_test()},
      {:vault_routing, "test/#{test_stem(s)}_vault_routing_test.exs",
       Samen.Gen.PostTemplates.vault_routing_test()},
      {:catalog_parity, "test/#{test_stem(s)}_catalog_parity_red_path_test.exs",
       Samen.Gen.PostTemplates.catalog_parity_red_path_test()},
      {:anti_tautology, "priv/#{test_stem(s)}_anti_tautology_probe.exs",
       Samen.Gen.PostTemplates.anti_tautology_probe()}
    ]

    # A resource without a vault field has no vault routing to prove.
    files = if s.fields != [] and not Enum.any?(s.fields, & &1.vault?), do: List.keydelete(files, :vault_routing, 0), else: files

    for {kind, rel, template} <- files, do: write_file!(s, kind, rel, template, b)

    if s.fields != [],
      do: write_app_file!(s, "test/#{test_stem(s)}_fields_test.exs", FieldFiles.field_test(s, s.fields, screens?: s.live?, open?: true))

    wire_resource_into_domain!(s)
    if s.live?, do: write_resource_live!(s, b)
    :ok
  end

  defp write_file!(s, kind, rel, template, bindings) do
    source = App.render(template, bindings)
    write_app_file!(s, rel, if(s.fields == [], do: source, else: FieldFiles.fill(kind, source, s)))
  end

  defp write_app_file!(s, rel, source) do
    dest = Path.join(s.app_dir, rel)
    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, source)
  end

  @doc """
  Emit the three CRUD LiveViews (index/show/form) on the `Samen.UI` kit + a mount-smoke
  test, and wire the four `live/3` routes into the generated app's router — the `--live`
  half of `mix samen.gen.resource`. Correct-by-construction: the surfaces compile under
  `--warnings-as-errors` and render off a disconnected socket; the 🔒 vault field resolves
  through `Samen.Api.PiiResolution` on the actor's plane (never hand-masked).
  """
  def write_resource_live!(%ResourceSpec{} = s, bindings) do
    web_dir = Path.join(["lib", "#{s.otp_app}_web", Macro.underscore(s.scope)])
    stem = "#{Macro.underscore(s.resource)}"

    live_files = [
      {:index, Path.join(web_dir, "#{stem}_index_live.ex"), Samen.Gen.PostTemplates.resource_index_live()},
      {:show, Path.join(web_dir, "#{stem}_show_live.ex"), Samen.Gen.PostTemplates.resource_show_live()},
      {:form, Path.join(web_dir, "#{stem}_form_live.ex"), Samen.Gen.PostTemplates.resource_form_live()}
    ]

    for {kind, rel, template} <- live_files, do: write_file!(s, kind, rel, template, bindings)
    write_gettext!(s, bindings)

    # With stated fields, the field test drives the screens.
    if s.fields == [],
      do: write_file!(s, :live_smoke, "test/#{test_stem(s)}_live_smoke_test.exs", Samen.Gen.PostTemplates.resource_live_smoke_test(), bindings)

    wire_live_routes!(s)
    :ok
  end

  # The screens say their texts through `<App>.Gettext`. A generated app has it; one that was made before gets it with its first screens.
  defp write_gettext!(s, bindings) do
    module = ~r/^defmodule #{Regex.escape(s.app_module)}\.Gettext do/m
    there? = [s.app_dir, "lib/**/*.ex"] |> Path.join() |> Path.wildcard() |> Enum.any?(&(File.read!(&1) =~ module))
    unless there?, do: write_app_file!(s, "lib/#{s.otp_app}/gettext.ex", App.render(Samen.Gen.Templates.gettext_ex(), bindings))
  end

  @doc """
  The relative test-file stem — lowercased `<scope>_<resource>` (e.g. `crm_widget`) —
  the four mandated files and the probe are named from it.
  """
  def test_stem(%ResourceSpec{} = s) do
    "#{Macro.underscore(s.scope)}_#{Macro.underscore(s.resource)}"
  end

  # ===========================================================================
  # Bindings
  # ===========================================================================

  @doc false
  def scope_bindings(%ScopeSpec{} = s) do
    %{
      "module" => s.app_module,
      "otp_app" => to_string(s.otp_app),
      "scope" => s.scope,
      "scope_module" => s.scope_module
    }
  end

  @doc false
  def resource_bindings(%ResourceSpec{} = s) do
    %{
      "module" => s.app_module,
      "identity" => AppSource.identity(s.app_dir, s.app_module) || "#{s.app_module}.Operator",
      "otp_app" => to_string(s.otp_app),
      "scope" => s.scope,
      "scope_module" => s.scope_module,
      "resource" => s.resource,
      "resource_module" => s.resource_module,
      "abbrev" => s.abbrev,
      "table" => s.table,
      "test_stem" => test_stem(s),
      # `--live` bindings: underscored path segments for the emitted LiveViews' routes.
      "scope_path" => Macro.underscore(s.scope),
      "resource_path" => Macro.underscore(s.resource),
      # ADR-036 H7 (T15) — the `pii do` vault field's menu-selected type + its
      # type-appropriate sample literals (Samen.Gen.FieldTypeMenu; "string" is
      # byte-identical to pre-T15 output).
      "field_type" => s.field_type,
      "field_ash_type" => FieldTypeMenu.ash_type(s.field_type),
      "field_dynamic_sample" => FieldTypeMenu.dynamic_sample(s.field_type, s.abbrev),
      "field_vault_sample" => FieldTypeMenu.vault_sample(s.field_type, s.abbrev),
      "field_vault_plaintext" => FieldTypeMenu.vault_plaintext(s.field_type, s.abbrev),
      # attempt-2 fix: the migration's physical column name must match
      # MaterializePii's OWN scalar-vs-composite routing (D4) — see
      # FieldTypeMenu's moduledoc "T15 attempt-1 defect" note.
      "field_vault_column" => FieldTypeMenu.vault_column(s.field_type, s.abbrev),
      # ADR-043 §8a (A3): the resource description as an Elixir string literal (escaped by `inspect/1`).
      # `printable_limit: :infinity`: the default (4096 codepoints) cuts a long description to `"…" <> ...`, which does not
      # compile, and the rules count graphemes (300), not codepoints. `App.render/2` is single-pass, so a description
      # holding `<%= key %>` is emitted as written.
      "description_literal" => inspect(s.description, printable_limit: :infinity),
      # ADR-040 §5.8 (T37h) `--archivable`: pre-resolved (not re-templated) insertion
      # strings so the tiny `<%= key %>` engine (single-pass, no conditionals) can emit
      # the E6 substrate ONLY when requested — "" leaves pre-T37h output byte-identical.
      "archivable_opt" => if(s.archivable?, do: ",\n        archivable: true", else: ""),
      "archived_at_migration_line" =>
        if(s.archivable?,
          do: "\n          add(:#{s.abbrev}_archived_at, :utc_datetime_usec)",
          else: ""
        ),
      # ADR-066: in an app with the second lock on, the new table gets the policy in the migration that makes it
      "row_security_migration_lines" =>
        if(Samen.RowSecurity.enabled?(),
          do: "\n\n        # ---- ADR-066: the second lock covers the new table ----\n        flush()\n        Samen.RowSecurity.Migration.up(repo())",
          else: ""
        ),
      # `--live --archivable`: the generated index LiveView's restore + archived-filter
      # affordance (§5.8's UI clause) — empty/plain-delete when not archivable, so a
      # plain `--live` resource keeps its pre-T37h behavior. Resolved with the CONCRETE
      # `resource_path` now (Elixir string interpolation), never left as a literal
      # `<%= key %>` for the outer single-pass engine to (maybe) catch on a later key —
      # the substitution order over a map is not guaranteed.
      "archivable_live_events" =>
        PostTemplates.archivable_live_events(s.archivable?, Macro.underscore(s.resource)),
      "archivable_live_toggle_button" =>
        PostTemplates.archivable_live_toggle_button(s.archivable?, Macro.underscore(s.resource)),
      "archivable_live_row_action" =>
        PostTemplates.archivable_live_row_action(s.archivable?, Macro.underscore(s.resource)),
      "archivable_read_records_fn" => PostTemplates.archivable_read_records_fn(s.archivable?)
    }
  end

  # ===========================================================================
  # App-identity + domain-registration helpers (operate on the app tree)
  # ===========================================================================

  @doc """
  Read `{app_module_string, otp_app_atom}` from an app dir's mix.exs — the `app:`
  key and the `mod: {<Module>.Application, []}` line.
  """
  def read_app_identity!(app_dir) do
    mix_exs = Path.join(app_dir, "mix.exs")

    unless File.exists?(mix_exs) do
      raise ArgumentError, "not a mix app dir (no mix.exs): #{app_dir}"
    end

    src = File.read!(mix_exs)

    otp_app =
      case Regex.run(~r/app:\s*:([a-z0-9_]+)/, src) do
        [_, app] -> String.to_atom(app)
        _ -> raise ArgumentError, "could not read `app:` from #{mix_exs}"
      end

    app_module =
      case Regex.run(~r/mod:\s*\{([A-Za-z0-9_.]+)\.Application/, src) do
        [_, mod] -> mod
        _ -> Macro.camelize(to_string(otp_app))
      end

    {app_module, otp_app}
  end

  # Register a new domain in BOTH domain lists in config/config.exs (the app's
  # own ecto/ash registration + the `:samen_core` list the verifier gate scans). The
  # edit is idempotent — a domain already listed is left as-is.
  defp register_domain!(app_dir, domain_module) do
    config = Path.join(app_dir, "config/config.exs")
    src = File.read!(config)

    if String.contains?(src, domain_module) do
      :ok
    else
      # Two lists (the app's own `ash_domains` + the `:samen_core, :host_domains` gate list). Both emit
      # in single-line (headless) OR multi-line (--web) form; the LAST element is the app's
      # last domain. Append the new domain as the last element of BOTH lists, format-
      # agnostically: find each list body, append the domain, and re-emit.
      File.write!(config, list_domain(src, config, domain_module))
      :ok
    end
  end

  # Append `domain_module` as the last element of every `ash_domains: [ … ]` list in the
  # config source, handling both single-line and multi-line list forms. Fails closed if
  # the expected two lists are not both found.
  @doc false
  def list_domain(src, config, domain_module) do
    # Match `ash_domains: [ … ]` (own list) and `:host_domains, [ … ]` (samen_core list),
    # non-greedy over the bracket body (which may span lines but never nests a `[`).
    re = ~r/((?:ash_domains|host_domains)(?::\s*|,\s*)\[)([^\[\]]*?)(\])/s

    {new_src, count} =
      Regex.replace(re, src, fn _whole, open, body, close ->
        # `body` is the element list — append the new domain, matching the existing
        # separator style (multi-line indented vs. single-line comma-joined).
        trimmed = String.trim_trailing(body)

        appended =
          if String.contains?(trimmed, "\n") do
            # Multi-line: infer the element indentation from the last element line.
            indent =
              case Regex.run(~r/\n([ \t]+)\S[^\n]*\z/, trimmed) do
                [_, ws] -> ws
                _ -> "  "
              end

            # The closing bracket keeps its place.
            [closing] = Regex.run(~r/[ \t]*\z/, body)
            trimmed <> ",\n#{indent}#{domain_module}\n#{closing}"
          else
            trimmed <> ", #{domain_module}"
          end

        open <> appended <> close
      end)
      |> then(fn s -> {s, length(Regex.scan(re, src))} end)

    if count < 2 do
      raise ArgumentError,
            "expected an `ash_domains` and a `host_domains` list in #{config} to register the new domain; " <>
              "found #{count}."
    end

    new_src
  end

  # Wire the resource into its scope domain's `resources do … end` block.
  defp wire_resource_into_domain!(%ResourceSpec{} = s) do
    scope_file = scope_file_path_for(s.app_dir, s.app_module, s.scope)
    src = File.read!(scope_file)

    if String.contains?(src, "resource(#{s.resource_module})") do
      :ok
    else
      # Find the `resources do … end` block and insert the resource just before its
      # closing `end`, matching the closing `end`'s indentation (+2 for the new line).
      # Works whether the block is empty (`resources do\n<i>end`) or already populated.
      re = ~r/(resources do\n(?:[^\n]*\n)*?)([ \t]*)(end)/

      unless Regex.match?(re, src) do
        raise ArgumentError,
              "could not find the `resources do … end` block in #{scope_file} to wire " <>
                "#{s.resource_module} into."
      end

      updated =
        Regex.replace(
          re,
          src,
          fn _whole, head, indent, endkw ->
            "#{head}#{indent}  resource(#{s.resource_module})\n#{indent}#{endkw}"
          end,
          global: false
        )

      File.write!(scope_file, updated)
      :ok
    end
  end

  # Wire the four `live/3` routes for the emitted CRUD LiveViews into the generated app's
  # router — mirroring how the generated app already mounts its browser surfaces (the
  # aliased `scope "/", <App>Web do … pipe_through(:browser)` block; `import
  # Phoenix.LiveView.Router` is already present). The routes resolve alias-relative under
  # the `<App>Web` scope, so `<Scope>.<Resource>IndexLive` → `<App>Web.<Scope>.<...>`.
  # Idempotent (a route already present is left as-is). `/new` precedes `/:id` so the
  # literal segment wins.
  defp wire_live_routes!(%ResourceSpec{} = s) do
    router = Path.join(s.app_dir, "lib/#{s.otp_app}_web/router.ex")
    src = File.read!(router)

    marker = "#{s.scope}.#{s.resource}IndexLive"

    if String.contains?(src, marker) do
      :ok
    else
      sp = Macro.underscore(s.scope)
      rp = Macro.underscore(s.resource)

      block =
        "\n" <>
          "    # mix samen.gen.resource --live — #{s.resource_module} CRUD screens on Samen.UI.\n" <>
          "    live(\"/#{sp}/#{rp}\", #{s.scope}.#{s.resource}IndexLive, :index)\n" <>
          "    live(\"/#{sp}/#{rp}/new\", #{s.scope}.#{s.resource}FormLive, :new)\n" <>
          "    live(\"/#{sp}/#{rp}/:id/edit\", #{s.scope}.#{s.resource}FormLive, :edit)\n" <>
          "    live(\"/#{sp}/#{rp}/:id\", #{s.scope}.#{s.resource}ShowLive, :show)\n"

      # Insert just inside the aliased browser scope, right after its `pipe_through(:browser)`.
      re = ~r/(scope\s+"\/",\s+#{Regex.escape(s.app_module)}Web do\n[ \t]*pipe_through\(:browser\)\n)/

      unless Regex.match?(re, src) do
        raise ArgumentError,
              "could not find the aliased `scope \"/\", #{s.app_module}Web do` browser block " <>
                "in #{router} to wire the --live routes into."
      end

      updated = Regex.replace(re, src, fn _whole, head -> head <> block end, global: false)
      File.write!(router, updated)
      :ok
    end
  end

  # ===========================================================================
  # Path helpers
  # ===========================================================================

  defp scope_file_path(%ScopeSpec{} = s),
    do: scope_file_path_for(s.app_dir, s.app_module, s.scope)

  defp scope_file_path_for(app_dir, app_module, scope) do
    otp_app = Macro.underscore(app_module)
    Path.join([app_dir, "lib", otp_app, "#{Macro.underscore(scope)}.ex"])
  end

  defp resource_file_path(%ResourceSpec{} = s), do: Path.join(s.app_dir, resource_rel_path(s))

  defp resource_rel_path(%ResourceSpec{} = s) do
    Path.join([
      "lib",
      Macro.underscore(s.app_module),
      Macro.underscore(s.scope),
      "#{Macro.underscore(s.resource)}.ex"
    ])
  end

  # The next migration timestamp — one second past the LATEST existing migration, so a
  # generated resource migration always sorts AFTER the app's substrate migrations
  # (and after any earlier gen'd resource) regardless of wall-clock.
  @doc false
  def next_migration_ts(app_dir) do
    dir = Path.join(app_dir, "priv/repo/migrations")

    latest =
      case File.ls(dir) do
        {:ok, files} ->
          files
          |> Enum.map(&(String.split(&1, "_") |> hd()))
          |> Enum.filter(&Regex.match?(~r/\A\d{14}\z/, &1))
          |> Enum.map(&String.to_integer/1)
          |> Enum.max(fn -> 20_260_705_010_000 end)

        _ ->
          20_260_705_010_000
      end

    Integer.to_string(latest + 1)
  end
end
