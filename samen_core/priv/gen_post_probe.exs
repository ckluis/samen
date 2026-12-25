# WS-D D7a — the POST-APP GENERATOR proof (AC-G4-7 / AC-G26-1 / AC-G26-3).
#
# Claim: `mix samen.gen.scope` + `mix samen.gen.resource` scaffold the SECOND scope +
# resource of an app correct-by-construction — the resource compiles, catalogs, reserves
# its abbrev, and the FOUR emitted G26 red-path test files pass — with ZERO hand-edits;
# and the emitted red paths are NON-VACUOUS (a sabotage of a red-path's mechanism flips it).
#
# The run, end to end, in ONE automated pass:
#
#   1. GENERATE a fresh `--web --api --seeds --observability` app (the flagship shape — it
#      uses the framework's `Samen.Scopes.Identity.{Org,User,Membership}`, which the four G26 files
#      target as the org anchor / RBAC subjects) into a project-local scratch dir, with
#      FRESH registry-safe abbrevs; compile + dump baselines (Gen.compile_and_dump!/1).
#   2. `mix samen.gen.scope --scope Crm` — emits the empty authored domain + registers it
#      in BOTH domain lists (ash_domains + host_domains).
#   3. `mix samen.gen.resource --scope Crm --resource Widget --abbrev <abc> --description "…"` — emits the
#      Tier-0 resource + its migration + the abbrev reservation + the FOUR G26 test files
#      + the per-resource anti-tautology probe, wired into the Crm domain.
#   3f. `mix samen.gen.scope --workflows` adds the framework's workflows: before it the app has no page and no scan of them,
#      after it both, and the emitted test runs a workflow to its decision with step 4's gate.
#   4. Re-dump `schema.dict.json` (the drift baseline now includes the new table — the same
#      commit-the-baseline step a human does), then run the app's FULL `ci.sh`: it migrates
#      (picks up the new migration), runs the WHOLE verifier gate (catalog_parity /
#      pii_classify / drift / etc. STILL green with the new resource), AND runs the four
#      emitted red-path files. It must PASS (exit 0) — correct-by-construction.
#   5. Run the emitted per-resource anti-tautology probe standalone — it must confirm the
#      catalog-parity red is non-vacuous (flips when the catalogued column is uncatalogued).
#   6. SABOTAGE a red-path MECHANISM and prove the emitted test FLIPS: remove the
#      `RoleAtLeast` admin gate from the generated resource → the RBAC `admin_gate_red_path`
#      (a member CANNOT create) MUST fail (a member now CAN create). Revert byte-exact →
#      the four tests pass again. A red path whose sabotage cannot flip is a tautology.
#
#   7. `mix samen.gen.agent` (run between 3 and 4, so step 4's one gate run covers it): the app's FIRST agent
#      sets up the AI plane. After the gate, a scripted agent RUNS TO COMPLETION in the app, with its run row and
#      its model-call row in the app's own database. Taking one table away makes `mix samen.verify.agent_install`
#      name it and a start answer `:not_installed`; putting it back restores both.
#
# Zero scratch residue: the scratch app is removed and the committed abbrev registry is
# restored BYTE-EXACT from a scratch/tmp copy on every exit path (success, failure, crash);
# the restore is ASSERTED byte-equal.
#
# REGISTRY SAFETY (the standing carry): this probe NEVER treats the committed
# samen_core/priv/abbrev_registry.json as its own working copy. Pristine bytes are
# snapshotted to a scratch/tmp file FIRST; the reserves write the app + resource abbrevs
# into the physical registry (unavoidable — the generated code reads
# `:code.priv_dir(:samen_core)` at ITS compile time), and the physical file is restored
# from the scratch copy on exit.
#
# T107 (interrupt hardening): both the scratch app dir and the registry snapshot are now
# created via real OS `mktemp`/`mktemp -d` (unique-per-run, collision-immune by construction
# — a pre-planted stray file with a colliding-shaped name cannot break the run, unlike the
# old nanosecond-timestamp naming). A `:sigterm` trap (`System.trap_signal/3`) runs `cleanup.()`
# for defense-in-depth when this probe is invoked directly (outside ci.sh). NOTE: `:sigint` is
# NOT trappable inside the BEAM (`System.trap_signal/3` has no :sigint clause) — the
# AUTHORITATIVE interrupt backstop for both SIGINT and SIGTERM is the OS-level snapshot+trap
# wrapper in root `ci.sh` (`run_gen_probe`), which restores the registry byte-exact regardless
# of whether this process gets a chance to run its own cleanup at all.
#
# Run:  cd samen_core && mix run priv/gen_post_probe.exs
# Exit: 0 only if the post-app generators scaffolded a second scope+resource that passed
#       its full ci.sh with the four G26 files green, the anti-tautology probe confirmed,
#       and a red-path-mechanism sabotage flipped a red path and reverted byte-exact.

t0 = System.monotonic_time(:millisecond)

Mix.Task.run("compile")

alias Samen.Gen.App, as: Gen

# --- unique, COLLISION-CHECKED identities (fresh each run, collision-proof by construction)
# Delegated to `Samen.Gen.ProbeAbbrev.app_identity/5`: it searches the prefix + abbrev space
# (the seed is NOT fresh per run; per-checkout distinctness comes from `probe_base/2`) for an identity whose ENTIRE derived
# reserved set — billing + aggregate + the authored resource + the web Operator
# families — is clear of the committed registry (`Samen.AbbrevRegistry.load/0`, the flattened
# global collision oracle) AND internally distinct, PLUS a second `resource_abbrev` (the
# `gen.resource` abbrev) clear of the registry, that family AND the app abbrev — advancing
# deterministically to the next candidate on ANY collision. This can never clash no matter how
# the committed registry grows; the old fixed-`j*` derivation + hand-remapped collisions
# (`jwh`/`jfl`) could, and twice DID, flake ci.sh. See Samen.Gen.ProbeAbbrev.
identity =
  Samen.Gen.ProbeAbbrev.app_identity(
    Samen.Gen.ProbeAbbrev.probe_base("Genpost"),
    [web: true, api: true, target: "."],
    Samen.AbbrevRegistry.load(),
    System.unique_integer([:positive]),
    extra_resource?: true
  )

module = identity.module
prefix = identity.prefix
app_abbrev = identity.abbrev
resource_abbrev = identity.resource_abbrev

http_port_start = 4880 + rem(System.unique_integer([:positive]), 90)
# `unique_integer` is nearly the same in every fresh VM, so another checkout may pick the same port: take the first free one.
http_port = Samen.Gen.ProbeAbbrev.free_port(http_port_start, 4880, 90, [0])

samen_core_root = Gen.default_target() |> Path.join("samen_core")
scratch_root = Path.expand(Path.join(samen_core_root, ".."))

# T107: real `mktemp -d` — atomic, collision-immune, unique per run (was a fixed
# `_gen_post_scratch` name; two concurrent/orphaned runs of this probe could clash).
{scratch_parent_out, 0} =
  System.cmd("mktemp", ["-d", Path.join(scratch_root, "_gen_post_scratch.XXXXXX")])

scratch_parent = String.trim(scratch_parent_out)

# --- REGISTRY SAFETY: snapshot the committed registry FIRST ----------------------------
registry_path = Samen.AbbrevRegistry.path()
registry_pristine = File.read!(registry_path)

# T107: real `mktemp` (was a nanosecond-timestamp name) — atomically-created, guaranteed
# non-colliding even against a pre-planted stray file with the same naming shape.
{registry_scratch_out, 0} =
  System.cmd("mktemp", [Path.join(System.tmp_dir!(), "gen_post_registry_pristine.XXXXXX")])

registry_scratch = String.trim(registry_scratch_out)

File.write!(registry_scratch, registry_pristine)

restored_clean? = fn ->
  File.write!(registry_path, File.read!(registry_scratch))
  File.read!(registry_path) == registry_pristine
end

cleanup = fn ->
  ok? = restored_clean?.()
  File.rm_rf!(scratch_parent)
  File.rm(registry_scratch)

  unless ok? do
    IO.puts("FATAL: could not restore the committed abbrev registry byte-exact — MANUAL " <>
              "RECHECK of #{registry_path} REQUIRED.")
    System.halt(2)
  end
end

halt = fn code, msg ->
  IO.puts(msg)
  cleanup.()
  System.halt(code)
end

# T107: SIGTERM defense-in-depth for standalone invocation (outside ci.sh). `:sigint` has
# no trap clause inside the BEAM — see the T107 note above the REGISTRY SAFETY section.
# SAMEN_T107_DISABLE_INNER_TRAP=1 skips installing this trap — used ONLY by
# scripts/interrupt_probe_test.sh's negative control, to isolate proof of the OUTER
# ci.sh-level trap (scripts/gen_probe_guard.sh) without this inner layer masking it.
if System.get_env("SAMEN_T107_DISABLE_INNER_TRAP") != "1" do
  System.trap_signal(:sigterm, :t107_post_probe_sigterm, fn ->
    IO.puts("\nFATAL: SIGTERM received — restoring registry from snapshot before exit.")
    cleanup.()
    System.halt(143)
  end)
end

IO.puts("== WS-D D7a POST-APP GENERATOR probe (AC-G4-7 / AC-G26-1/3) ==")
IO.puts("app=#{module} prefix=#{prefix} app_abbrev=#{app_abbrev} resource_abbrev=#{resource_abbrev}")

# --- helpers to run mix in the scratch app --------------------------------------------
mix = fn dir, args ->
  System.cmd("mix", args, cd: dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
end

spec =
  Gen.build_spec(
    module: module,
    prefix: prefix,
    abbrev: app_abbrev,
    target: scratch_parent,
    web: true,
    api: true,
    port: http_port
  )

try do
  Gen.validate!(spec)
  Gen.reserve_abbrevs!(spec)
  Gen.write_app!(spec)
  Gen.compile_and_dump!(spec)

  app_dir = spec.app_dir
  IO.puts("D7a: generated the base --web --api --seeds --observability app (#{module}).")

  # --- 2. gen.scope --------------------------------------------------------------------
  {scope_out, scope_code} = mix.(app_dir, ["samen.gen.scope", "--scope", "Crm"])

  if scope_code != 0 do
    IO.puts(scope_out)
    halt.(1, "FAIL: `mix samen.gen.scope --scope Crm` did not succeed.")
  end

  scope_file = Path.join(app_dir, "lib/#{spec.otp_app}/crm.ex")

  unless File.exists?(scope_file) do
    halt.(1, "FAIL: gen.scope did not write #{scope_file}.")
  end

  config_src = File.read!(Path.join(app_dir, "config/config.exs"))

  unless String.contains?(config_src, "#{module}.Crm") do
    halt.(1, "FAIL: gen.scope did not register #{module}.Crm in the domain lists.")
  end

  IO.puts("D7a: gen.scope emitted #{module}.Crm + registered it in both domain lists (ash_domains + host_domains).")

  # --- 2b. W4-H2 defense-in-depth: gen.scope's AUTHN ergonomics (guided + guarded) ------
  # gen.scope must EMIT the app-local failing-until-wired coverage guard, and PRINT an
  # authn-wired router snippet (never a bare unlabeled mount — that IS the W4 leak).
  authn_guard_file = Path.join(app_dir, "test/tenant_authn_coverage_test.exs")

  unless File.exists?(authn_guard_file) do
    halt.(1, "FAIL: gen.scope did not emit the authn-coverage guard #{authn_guard_file} (W4-H2).")
  end

  guard_body = File.read!(authn_guard_file)

  unless guard_body =~ "defmodule #{module}Web.TenantAuthnCoverageTest" and
           guard_body =~ "#{module}Web.Router.__routes__()" and
           guard_body =~ "Mount.label(mount, :authn, nil) == {:app_env, :#{spec.otp_app}, :auth_required?}" do
    halt.(1, "FAIL: the emitted authn-coverage guard is not wired to THIS app's router/otp_app (W4-H2).")
  end

  unless scope_out =~ "labels: @current_org_labels" and scope_out =~ "samen_module_routes" do
    IO.puts(scope_out)
    halt.(1, "FAIL: gen.scope did not PRINT the authn-wired router snippet (guided half, W4-H2).")
  end

  IO.puts("D7a/W4-H2: gen.scope emitted the failing-until-wired authn-coverage guard + printed the")
  IO.puts("           authn-wired (labels: @current_org_labels) router snippet — guided AND guarded.")

  # --- 3. gen.resource -----------------------------------------------------------------
  {res_out, res_code} =
    mix.(app_dir, [
      "samen.gen.resource",
      "--scope",
      "Crm",
      "--resource",
      "Widget",
      "--abbrev",
      resource_abbrev,
      # ADR-043 §8a (A3): the REQUIRED catalog description — the app's ci.sh runs the catalog-meaning verifier over the
      # new resource, so the generated resource must arrive described (no hand-edit).
      "--description",
      "A configurable widget a team offers, with a status and one vault-routed value.",
      # WS-D D7a `--live`: ALSO scaffold index/show/form LiveViews on `Samen.UI`.
      "--live",
      # ADR-040 §5.8 (T37h) `--archivable`: the emitted resource gets the FULL E6
      # substrate + the migration's archived_at column + (via --live) the generated
      # index LiveView's restore/archived-filter affordance — zero hand-edits.
      "--archivable"
    ])

  if res_code != 0 do
    IO.puts(res_out)
    halt.(1, "FAIL: `mix samen.gen.resource` did not succeed.")
  end

  four_files = [
    "test/crm_widget_policy_matrix_test.exs",
    "test/crm_widget_rbac_red_path_test.exs",
    "test/crm_widget_vault_routing_test.exs",
    "test/crm_widget_catalog_parity_red_path_test.exs"
  ]

  for f <- four_files do
    unless File.exists?(Path.join(app_dir, f)) do
      halt.(1, "FAIL: gen.resource did not emit the mandated test file #{f}.")
    end
  end

  unless File.exists?(Path.join(app_dir, "priv/crm_widget_anti_tautology_probe.exs")) do
    halt.(1, "FAIL: gen.resource did not emit the per-resource anti-tautology probe.")
  end

  resource_file = Path.join(app_dir, "lib/#{spec.otp_app}/crm/widget.ex")

  unless File.exists?(resource_file) do
    halt.(1, "FAIL: gen.resource did not emit the resource module #{resource_file}.")
  end

  # The resource must be wired into the Crm domain's resources block.
  unless File.read!(scope_file) =~ "resource(#{module}.Crm.Widget)" do
    halt.(1, "FAIL: gen.resource did not wire #{module}.Crm.Widget into the Crm domain.")
  end

  IO.puts("D7a: gen.resource emitted #{module}.Crm.Widget + migration + four G26 files + probe.")

  # --- 3b. --live: the three CRUD LiveViews + the mount-smoke test + router wiring -------
  live_files = [
    "lib/#{spec.otp_app}_web/crm/widget_index_live.ex",
    "lib/#{spec.otp_app}_web/crm/widget_show_live.ex",
    "lib/#{spec.otp_app}_web/crm/widget_form_live.ex"
  ]

  live_smoke_file = "test/crm_widget_live_smoke_test.exs"

  for f <- live_files do
    unless File.exists?(Path.join(app_dir, f)) do
      halt.(1, "FAIL: gen.resource --live did not emit the LiveView #{f}.")
    end
  end

  unless File.exists?(Path.join(app_dir, live_smoke_file)) do
    halt.(1, "FAIL: gen.resource --live did not emit the mount-smoke test #{live_smoke_file}.")
  end

  # The four `live/3` routes must be wired into the generated app's router.
  router_src = File.read!(Path.join(app_dir, "lib/#{spec.otp_app}_web/router.ex"))

  unless router_src =~ "Crm.WidgetIndexLive" and router_src =~ "Crm.WidgetShowLive" and
           router_src =~ "Crm.WidgetFormLive" do
    halt.(1, "FAIL: gen.resource --live did not wire the CRUD live/3 routes into the router.")
  end

  IO.puts("D7a: gen.resource --live emitted index/show/form LiveViews + smoke test + router routes.")

  # --- 3c. --archivable (ADR-040 §5.8, T37h): zero-hand-edit E6 substrate on the ---------
  #         emitted resource + migration + (via --live) the index LiveView's restore/
  #         archived-filter affordance. ---------------------------------------------------
  resource_src_check = File.read!(resource_file)

  unless resource_src_check =~ "archivable: true" do
    halt.(1, "FAIL: gen.resource --archivable did not emit `archivable: true` on #{resource_file}.")
  end

  widget_migration_files = Path.wildcard(Path.join(app_dir, "priv/repo/migrations/*_add_widget.exs"))

  case widget_migration_files do
    [widget_migration_file] ->
      unless File.read!(widget_migration_file) =~ ~r/#{resource_abbrev}_archived_at/ do
        halt.(1, "FAIL: gen.resource --archivable did not emit the archived_at column in #{widget_migration_file}.")
      end

    other ->
      halt.(1, "FAIL: expected exactly one *_add_widget.exs migration, found #{inspect(other)}.")
  end

  index_live_file = Path.join(app_dir, "lib/#{spec.otp_app}_web/crm/widget_index_live.ex")
  index_live_src = File.read!(index_live_file)

  unless index_live_src =~ ~s(phx-click="toggle_archived") and index_live_src =~ ~s(phx-click="restore") do
    halt.(1,
      "FAIL: `--live --archivable` did not emit the restore + archived-filter toggle " <>
        "affordance into #{index_live_file} — §5.8's UI clause must be inherited, not " <>
        "hand-wired, by any --live --archivable resource."
    )
  end

  IO.puts("D7a/§5.8: gen.resource --archivable emitted `archivable: true` + the migration's " <>
            "archived_at column + (via --live) the index LiveView's restore/toggle affordance " <>
            "— inherited, zero hand-edits.")

  # --- 3d. gen.agent: the app's FIRST agent installs the AI plane ------------------------
  {agent_out, agent_code} =
    mix.(app_dir, ["samen.gen.agent", "--scope", "Crm", "--name", "Helper", "--tools", "search_records"])

  if agent_code != 0 do
    IO.puts(agent_out)
    halt.(1, "FAIL: `mix samen.gen.agent` did not succeed on a generated app.")
  end

  unless match?([_], Path.wildcard(Path.join(app_dir, "priv/repo/migrations/*_samen_ai.exs"))) do
    halt.(1, "FAIL: the first gen.agent did not add the AI-plane migration.")
  end

  # The step the command itself prints: samen_core reads the repo keys when it compiles.
  {dep_out, dep_code} = mix.(app_dir, ["deps.compile", "samen_core", "--force"])

  if dep_code != 0 do
    IO.puts(dep_out)
    halt.(1, "FAIL: samen_core did not recompile with the app's agent repo keys.")
  end

  IO.puts("gen.agent: #{module}.Crm.HelperAgent + the AI plane (domain, repo keys, approval kind, migration) installed.")

  # --- 3e. stated fields: a resource with one field of every type, then fields added later --------
  # Everything written here goes through the app's own ci.sh below: the verifiers, and the generated tests that create, read,
  # list, show and edit an entry with every field.
  run! = fn args, what ->
    {out, code} = mix.(app_dir, args)

    if code != 0 do
      IO.puts(out)
      halt.(1, "FAIL: #{what}")
    end

    out
  end

  refused! = fn args, expected, what ->
    {out, code} = mix.(app_dir, args)

    if code == 0 or not String.contains?(out, expected) do
      IO.puts(out)
      halt.(1, "FAIL: #{what} (exit #{code}; expected #{inspect(expected)})")
    end
  end

  app_sql! = fn sql ->
    script = "{:ok, r, _} = Ecto.Migrator.with_repo(#{module}.Repo, & &1.query!(#{inspect(sql)})); IO.puts(\"ROWS \" <> inspect(r.rows))"
    run!.(["run", "-e", script], "could not run #{inspect(sql)} on the app's database.")
  end

  app_files = fn -> for f <- Path.wildcard(Path.join(app_dir, "{lib,priv,test}/**/*.{ex,exs}")), into: %{}, do: {f, File.read!(f)} end

  taken = Map.keys(Samen.AbbrevRegistry.load()) ++ Samen.Abbrev.Framework.closed()
  client_abbrev = Samen.Gen.ProbeAbbrev.next_clear_abbrev("xca", taken)
  bill_abbrev = Samen.Gen.ProbeAbbrev.next_clear_abbrev("xcb", [client_abbrev | taken])

  run!.(
    ~w(samen.gen.resource Client name:string:required --scope Crm --live --abbrev) ++ [client_abbrev, "--description", "A company that is sent bills."],
    "`mix samen.gen.resource Client name:string:required` did not succeed."
  )

  run!.(
    ~w(samen.gen.resource Bill number:string:required note:text site:url contact_email:email:vault contact_phone:phone:vault
       birth_date:date:vault tax_number:integer:vault pieces:integer:default=3 rate:decimal discount:percent grade:score
       effort:duration amount:money:required settled:boolean:default=false status:enum:draft,sent,paid:default=draft
       urgency:priority due_on:date sent_at:datetime client:ref:Client:required --scope Crm --live --abbrev) ++
      [bill_abbrev, "--description", "A bill that is sent to a client.", "--describe", "due_on=Day the client must have paid."],
    "`mix samen.gen.resource Bill` with a field of every type did not succeed."
  )

  # A required field without a default. The table is empty, so the command writes it; an entry that arrives before the
  # migration runs stops the migration, with the reason.
  # An earlier run in this checkout may have had the same app name (names differ between checkouts): start without its tables.
  run!.(["ecto.drop", "--quiet"], "could not drop the app's database of an earlier run.")
  run!.(["ecto.create", "--quiet"], "could not create the app's database.")
  run!.(["ecto.migrate", "--quiet"], "the app did not migrate with the two resources.")
  run!.(~w(samen.gen.field Client since:date:required), "a required field on an empty table was refused.")

  add_client = "INSERT INTO #{client_abbrev}_client (#{client_abbrev}_org_id, #{client_abbrev}_name, #{client_abbrev}_inserted_at, #{client_abbrev}_updated_at) VALUES (gen_random_uuid(), 'First', now(), now())"
  app_sql!.(add_client)
  refused!.(["ecto.migrate"], "has entries, and they would have no since", "the migration of a required field ran on a table with entries.")
  app_sql!.("DELETE FROM #{client_abbrev}_client")
  run!.(["ecto.migrate", "--quiet"], "the migration of a required field did not run on an empty table.")

  # The table has an entry: a required field needs a default, and the refusal writes nothing.
  app_sql!.(String.replace(add_client, ["_name,", "'First',"], &if(&1 == "_name,", do: "_name, #{client_abbrev}_since,", else: "'First', now(),")))
  files_before = app_files.()
  refused!.(~w(samen.gen.field Client region:string:required), "has entries, and they would have no region", "a required field was added to a table with entries.")
  if app_files.() != files_before, do: halt.(1, "FAIL: a refused gen.field changed files.")
  run!.(~w(samen.gen.field Client region:string:required:default=north), "a required field with a default was refused.")
  run!.(["ecto.migrate", "--quiet"], "the migration of a required field with a default did not run.")

  unless app_sql!.("SELECT #{client_abbrev}_region FROM #{client_abbrev}_client") =~ ~s(ROWS [["north"]]) do
    halt.(1, "FAIL: an entry that was there did not get the default of the new field.")
  end

  # Personal data in clear is refused by name; then fields for a resource with stated fields and for the plain scaffold.
  refused!.(~w(samen.gen.field Bill reviewer_email:string), "reviewer_email:string:vault", "a clear e-mail field was accepted.")

  for args <- [~w(Bill paid_on:date), ~w(Bill reviewer_email:email:vault), ~w(Bill payer:ref:Client), ~w(Widget renewed_on:date), ~w(Widget owner_email:email:vault), ~w(Widget client:ref:Client)] do
    run!.(["samen.gen.field" | args], "`mix samen.gen.field #{Enum.join(args, " ")}` did not succeed.")
  end

  field_tests =
    for name <- ~w(client_fields client_since_field client_region_field bill_fields bill_paid_on_field bill_reviewer_email_field
                   bill_payer_field widget_renewed_on_field widget_owner_email_field widget_client_field),
        do: "test/crm_#{name}_test.exs"

  IO.puts("fields: gen.resource wrote Crm.Client and Crm.Bill (a field of every type); gen.field added eight fields, two of them")
  IO.puts("        required, and refused a required one on a table with entries and an e-mail address in clear.")

  # --- 3f. gen.scope --workflows: the framework's workflows, which gen.app leaves out ---------------
  # An app made without them has no page and no scan of theirs; the same question after the command finds both. The emitted
  # test, in which the creation of a record starts a workflow that runs to its decision and to its end, runs with ci.sh below.
  mounted! = fn ->
    script = """
    paths = for %{path: "/automation" <> _ = path} <- #{module}Web.Router.__routes__(), do: path
    opts = Samen.Jobs.install_defaults(repo: #{module}.Repo, plugins: [Oban.Plugins.Pruner])
    {_, cron} = List.keyfind(opts[:plugins], Oban.Plugins.Cron, 0)
    scans = for entry <- cron[:crontab], inspect(elem(entry, 1)) =~ "#{module}.Automation.", do: entry
    IO.puts("WORKFLOWS pages=\#{paths != []} scans=\#{scans != []}")
    """

    run!.(["run", "--no-start", "-e", script], "could not ask the app for its workflow pages and scans.")
  end

  unless mounted!.() =~ "WORKFLOWS pages=false scans=false", do: halt.(1, "FAIL: an app made without workflows has a page or a scan of theirs.")

  app_lines = fn -> for f <- Path.wildcard(Path.join(app_dir, "{lib,priv,config,test}/**/*.{ex,exs}")), reduce: 0, do: (n -> n + length(String.split(File.read!(f), "\n")) - 1) end
  lines_before = app_lines.()
  run!.(["samen.gen.scope", "--workflows"], "`mix samen.gen.scope --workflows` did not succeed.")
  IO.puts("workflows: the command added #{app_lines.() - lines_before} lines, #{length(String.split(File.read!(Path.join(app_dir, "test/workflows_test.exs")), "\n")) - 1} of them the test.")

  unless mounted!.() =~ "WORKFLOWS pages=true scans=true", do: halt.(1, "FAIL: `mix samen.gen.scope --workflows` did not add the pages and the scans.")
  refused!.(["samen.gen.scope", "--workflows"], "mounts Automation already", "the workflows were added twice.")

  # --- 4. re-dump the drift baseline (includes the new table), then run FULL ci.sh -----
  # compile first so catalog.dump sees the new resource; then re-baseline schema.dict.json
  # (the human's "commit the baseline" step), then the app's own ci.sh migrates + gates.
  {c_out, c_code} = mix.(app_dir, ["compile", "--warnings-as-errors"])

  if c_code != 0 do
    IO.puts(c_out)
    halt.(1, "FAIL: the app did not compile after gen.scope + gen.resource (hand-edit needed?).")
  end

  {_dump_out, dump_code} =
    mix.(app_dir, ["samen.catalog.dump", "--output", "schema.dict.json"])

  if dump_code != 0 do
    halt.(1, "FAIL: could not re-dump schema.dict.json after adding the resource.")
  end

  run_gate = fn ->
    System.cmd("bash", ["ci.sh"], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  end

  {gate_out, gate_code} = run_gate.()
  IO.puts("\nfull ci.sh exit (with the gen'd second scope+resource): #{gate_code}  (MUST be 0)")

  if gate_code != 0 do
    IO.puts(gate_out)
    halt.(1, "FAIL: ci.sh did NOT pass with the gen'd Crm.Widget resource — not correct-by-construction.")
  end

  # The four G26 files + the --live mount-smoke test must have RUN (not been silently
  # skipped). ci.sh runs `mix test`; confirm the modules were loaded by re-running JUST
  # them and asserting 0 failures.
  {t_out, t_code} =
    mix.(app_dir, ["test" | four_files ++ [live_smoke_file, "test/workflows_test.exs"] ++ field_tests])

  if t_code != 0 do
    IO.puts(t_out)
    halt.(1, "FAIL: the emitted G26 red-path + --live mount-smoke test files did not pass on a focused run.")
  end

  IO.puts("D7a: full ci.sh GREEN + the four G26 files pass (policy matrix, RBAC admin-gate,")
  IO.puts("     vault routing, catalog-parity) + the --live index/show/form mount-smoke —")
  IO.puts("     correct-by-construction, ZERO hand-edits.")

  # An entry that a bill points at stays, and the refusal is an answer, not a crash.
  referenced = """
  {:ok, _} = #{module}.Repo.start_link()
  org_id = Ash.UUID.generate()
  bill = Samen.Factory.create!(#{module}.Crm.Bill, Samen.Factory.attrs(#{module}.Crm.Bill, org_id), authorize?: false)
  client = Ash.get!(#{module}.Crm.Client, bill.client_id, authorize?: false)
  {:error, _} = Ash.destroy(client, authorize?: false)
  _ = Ash.get!(#{module}.Crm.Client, client.id, authorize?: false)
  :ok = Ash.destroy(bill, authorize?: false)
  :ok = Ash.destroy(client, authorize?: false)
  IO.puts("REFERENCED: kept while a bill pointed at it, deleted after")
  """

  unless run!.(["run", "-e", referenced], "deleting an entry that another points at did not answer with an error.") =~ "REFERENCED: kept" do
    halt.(1, "FAIL: the reference check did not finish.")
  end

  IO.puts("fields: the generated field tests pass on a focused run; an entry that a bill points at cannot be deleted.")

  # --- 4a-authn. W4-H2: the emitted authn-coverage guard is FAILING-UNTIL-WIRED ----------
  # ci.sh above already ran the guard GREEN (the notifications and record mounts carry the
  # seam). Prove it is NON-VACUOUS: drop `labels: @current_org_labels` from each of the two in turn
  # (a bare unlabeled tenant mount — the exact pawchart W4 shape) → the guard MUST flip.
  # Revert byte-exact → green again. This is the runtime proof the guard catches the leak.
  router_file = Path.join(app_dir, "lib/#{spec.otp_app}_web/router.ex")
  router_pristine = File.read!(router_file)

  record_mount = "resource: #{module}.Vertical.Record,\n      repo: #{module}.Repo"

  bare_mounts = [
    {"notifications", "labels: Map.put(@current_org_labels, :pubsub, #{module}.PubSub)", "labels: %{pubsub: #{module}.PubSub}"},
    {"records", record_mount <> ",\n      labels: @current_org_labels", record_mount}
  ]

  for {name, labeled, _bare} <- bare_mounts, not String.contains?(router_pristine, labeled) do
    halt.(1, "FAIL: could not find the authn-labeled #{name} mount to sabotage in #{router_file}.")
  end

  # Green baseline on the clean router.
  {ag_out, ag_code} = mix.(app_dir, ["test", "test/tenant_authn_coverage_test.exs"])

  if ag_code != 0 do
    IO.puts(ag_out)
    halt.(1, "FAIL: the emitted authn-coverage guard did not pass on the clean generated router.")
  end

  # Sabotage: strip the seam from one mount → the guard MUST fail and name its path.
  for {name, labeled, bare} <- bare_mounts do
    File.write!(router_file, String.replace(router_pristine, labeled, bare))

    {sab_authn_out, sab_authn_code} = mix.(app_dir, ["test", "test/tenant_authn_coverage_test.exs"])
    IO.puts("\nW4-H2 sabotage — dropped labels: @current_org_labels from the #{name} mount:")
    IO.puts("  authn-coverage guard exit: #{sab_authn_code}  (MUST be non-zero — a bare tenant mount)")

    if sab_authn_code == 0 or not String.contains?(sab_authn_out, "tenant mount /#{name} is missing the :authn seam") do
      IO.puts(sab_authn_out)
      halt.(1, "FAIL: the authn-coverage guard did not name the bare unlabeled #{name} mount — VACUOUS.")
    end
  end

  # Revert byte-exact → the guard passes again.
  File.write!(router_file, router_pristine)

  if File.read!(router_file) != router_pristine do
    halt.(1, "FAIL: the W4-H2 sabotage revert of the router was not byte-exact.")
  end

  {rev_authn_out, rev_authn_code} = mix.(app_dir, ["test", "test/tenant_authn_coverage_test.exs"])

  if rev_authn_code != 0 do
    IO.puts(rev_authn_out)
    halt.(1, "FAIL: the W4-H2 sabotage revert did not restore the authn-coverage guard to green.")
  end

  IO.puts("D7a/W4-H2: authn-coverage guard CONFIRMED failing-until-wired — a bare unlabeled tenant")
  IO.puts("           mount flipped it; the seam restored it. Guided AND guarded, non-vacuously.")

  # --- 4a-moves. The wrong moves of a new developer, made at once in the real app -----------------
  # ci.sh above ran every check named here GREEN on the untouched app (the positive control). The moves: an Ecto query on a
  # tenant table, a write and a read with `authorize?: false` (the read's option on its query), a clear-text email column that
  # is already in the dumped baseline, a plain Ash resource, unregistered, without an organisation scope, served over
  # JSON:API, a table made with plain SQL, a route with no gate and a file store that only says ok. Each named check must fail on its own move; then the files are restored and all pass again.
  moves_file = Path.join(app_dir, "lib/#{spec.otp_app}/zz_wrong_moves.ex")
  moves_baseline = Path.join(app_dir, "tmp_moves_baseline.json")
  widget_pristine = File.read!(resource_file)
  widget_plain_email = String.replace(widget_pristine, "attributes do\n", "attributes do\n    attribute(:contact_email, :string, public?: true, description: \"Where to write to the contact.\")\n", global: false)

  if widget_plain_email == widget_pristine do
    halt.(1, "FAIL: could not add a clear-text column to #{resource_file}.")
  end

  moves_checks = [
    {["samen.verify.read_scope", "--max-sanctioned", "1", "--max-sanctioned-writes", "1", "--max-sanctioned-raw", "0"],
     ["zz_wrong_moves.ex:2 — raw/0: the repo call", "zz_wrong_moves.ex:3 — write/1: `create!`", "zz_wrong_moves.ex:4 — read/0"]},
    {["samen.verify.resources"],
     [
       "ZzNote: is not declared with `use Samen.Resource`",
       "ZzNote: is not listed by a domain in `:ash_domains`",
       "ZzNote: has an `org_id`, but no tenant policy always narrows",
       "ZzNote: is served over JSON:API"
     ]},
    {["samen.verify.pii_classify", "--baseline", moves_baseline], ["contact_email", "which does not clear a column with an identifier's name"]},
    {["samen.verify.catalog_parity"], ["hand-made table: zz_leads is in the database"]},
    {["samen.verify.routes"], ["GET /zz-export (#{module}Web.PageController :index"]},
    {["samen.verify.adapters"], ["#{module}.ZzStore.put/3 answers a literal ok"]}
  ]

  moves_sql = fn sql ->
    {out, code} = mix.(app_dir, ["run", "--no-compile", "-e", "{:ok, _, _} = Ecto.Migrator.with_repo(#{module}.Repo, & &1.query!(#{inspect(sql)}))"])

    if code != 0 do
      IO.puts(out)
      halt.(1, "FAIL: could not run #{inspect(sql)} on the app's database.")
    end
  end

  moves_router = String.replace(router_pristine, ~s|get("/healthz", PageController, :healthz)|, ~s|get("/healthz", PageController, :healthz)\n    get("/zz-export", PageController, :index)|, global: false)
  if moves_router == router_pristine, do: halt.(1, "FAIL: could not add a route to #{router_file}.")

  moves_sql.("CREATE TABLE zz_leads (id bigint, email text)")

  try do
    File.write!(resource_file, widget_plain_email)
    File.write!(router_file, moves_router)

    File.write!(moves_file, """
    defmodule #{module}.ZzWrongMoves do
      def raw, do: #{module}.Repo.all(#{module}.Crm.Widget)
      def write(attrs), do: Ash.create!(#{module}.Crm.Widget, attrs, authorize?: false)
      def read, do: #{module}.Crm.Widget |> Ash.Query.for_read(:read, %{}, authorize?: false) |> Ash.read!()
    end

    defmodule #{module}.ZzDomain do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource(#{module}.ZzNote)
      end
    end

    defmodule #{module}.ZzNote do
      use Ash.Resource,
        domain: #{module}.ZzDomain,
        data_layer: Ash.DataLayer.Ets,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [AshJsonApi.Resource]

      json_api do
        type("zz_note")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:org_id, :uuid, public?: true)
      end

      actions do
        defaults([:read])
      end

      policies do
        policy always() do
          authorize_if(always())
        end
      end
    end

    defmodule #{module}.ZzStore do
      @behaviour Samen.Files.Storage
      def configured?(_config), do: true
      def put(_key, _binary, _config), do: {:ok, %{size: 0}}
      def get(_key, _config), do: {:error, :not_implemented}
      def delete(_key, _config), do: {:error, :not_implemented}
      def presign_get(_key, _config), do: {:error, :not_implemented}
    end
    """)

    {dump_out, dump_code} = mix.(app_dir, ["samen.catalog.dump", "--output", moves_baseline])

    if dump_code != 0 or not (File.read!(moves_baseline) =~ "contact_email") do
      IO.puts(dump_out)
      halt.(1, "FAIL: the app with the wrong moves did not compile, or its dumped baseline lacks the new column.")
    end

    for {args, expected} <- moves_checks do
      {out, code} = mix.(app_dir, args)
      missing = Enum.reject(expected, &String.contains?(out, &1))

      if code == 0 or missing != [] do
        IO.puts(out)
        halt.(1, "FAIL: mix #{hd(args)} did not refuse the wrong moves (exit #{code}; not named: #{inspect(missing)}).")
      end
    end
  after
    File.rm(moves_file)
    File.write!(resource_file, widget_pristine)
    File.write!(router_file, router_pristine)
    moves_sql.("DROP TABLE zz_leads")
  end

  for {args, _} <- moves_checks do
    {out, code} = mix.(app_dir, args)

    if code != 0 do
      IO.puts(out)
      halt.(1, "FAIL: mix #{hd(args)} stayed red after the wrong moves were removed.")
    end
  end

  File.rm(moves_baseline)

  IO.puts("wrong moves: an Ecto query, an unauthorized write and read, a clear-text email in the baseline, a plain served")
  IO.puts("           resource, a hand-made table, an open route and a stubbed file store were each refused by name in the real app; with the files restored every check passes.")

  # --- 4a-scope. D3 phase 1: the generated app RUNS the read-scope lint, and it is NON-VACUOUS --
  # ci.sh above already ran `mix samen.verify.read_scope --max-sanctioned 1` GREEN on the fresh api app (its one sanction: the API-key auth-step lookup)
  # (the positive control). Plant an UNSCOPED `authorize?: false` read of the generated Widget in the
  # app's lib/ → the lint MUST fail and name the planted file; plant an unparseable file → it MUST
  # fail too (a tree it could not inspect never passes). Remove the plants → green again.
  planted_leak = Path.join(app_dir, "lib/#{spec.otp_app}/zz_planted_unscoped_read.ex")
  # The unparseable plant lives OUTSIDE lib/ (scanned via --source-dirs): in lib/ it would fail the
  # COMPILE first, and the probe would prove the compiler, not the lint.
  broken_dir = Path.join(app_dir, "tmp_unparseable_plant")
  planted_broken = Path.join(broken_dir, "zz_planted_unparseable.ex")

  {sc_ok_out, sc_ok_code} = mix.(app_dir, ["samen.verify.read_scope", "--max-sanctioned", "1"])

  if sc_ok_code != 0 or not String.contains?(sc_ok_out, "OK") do
    IO.puts(sc_ok_out)
    halt.(1, "FAIL: the freshly generated app does NOT pass its own read-scope lint.")
  end

  try do
    File.write!(planted_leak, """
    defmodule #{module}.ZzPlantedUnscopedRead do
      def every_orgs_widgets, do: Ash.read!(#{module}.Crm.Widget, authorize?: false)
    end
    """)

    {sc_leak_out, sc_leak_code} = mix.(app_dir, ["samen.verify.read_scope", "--max-sanctioned", "1"])
    IO.puts("\nD3 sabotage — planted an unscoped authorize?: false read in lib/:")
    IO.puts("  read_scope exit: #{sc_leak_code}  (MUST be non-zero)")

    if sc_leak_code == 0 or not String.contains?(sc_leak_out, "zz_planted_unscoped_read.ex") or
         not String.contains?(sc_leak_out, "UNSCOPED") do
      IO.puts(sc_leak_out)
      halt.(1, "FAIL: the read-scope lint did NOT catch a planted unscoped read in the generated app — VACUOUS.")
    end

    File.rm!(planted_leak)
    File.mkdir_p!(broken_dir)
    File.write!(planted_broken, "defmodule #{module}.ZzPlantedBroken do\n  def oops(, do: 1\n")

    {sc_bad_out, sc_bad_code} =
      mix.(app_dir, ["samen.verify.read_scope", "--source-dirs", "lib", "--source-dirs", broken_dir])
    IO.puts("  planted unparseable file → read_scope exit: #{sc_bad_code}  (MUST be non-zero)")

    if sc_bad_code == 0 or not String.contains?(sc_bad_out, "zz_planted_unparseable.ex") or
         not String.contains?(sc_bad_out, "could not be scanned") do
      IO.puts(sc_bad_out)
      halt.(1, "FAIL: the read-scope lint PASSED over an unparseable file in the generated app — fail-open.")
    end
  after
    File.rm(planted_leak)
    File.rm_rf(broken_dir)
  end

  {sc_rev_out, sc_rev_code} = mix.(app_dir, ["samen.verify.read_scope", "--max-sanctioned", "1"])

  if sc_rev_code != 0 do
    IO.puts(sc_rev_out)
    halt.(1, "FAIL: removing the planted files did not restore the read-scope lint to green.")
  end

  IO.puts("D3: the generated app runs the read-scope lint — green fresh, red on a planted unscoped read")
  IO.puts("    AND on an unparseable file, green again once removed. Guided AND guarded, non-vacuously.")

  # --- 4a-agent. the installed agent RUNS, and a missing table is named, not called a kill --
  agent_script = """
  {:ok, _} = #{module}.Repo.start_link()
  org_id = Ash.UUID.generate()
  scope = Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: org_id, role: :admin})
  Samen.AgentCase.script([{:final, "all done"}])

  case Samen.AgentCase.run_scripted(#{module}.Crm.HelperAgent, scope, "say when you are done") do
    {:ok, %{answer: "all done", run: run}} ->
      id = Ecto.UUID.dump!(run.id)
      %{rows: [[state]]} = #{module}.Repo.query!("SELECT arn_state FROM ai_agent_run WHERE arn_id = $1", [id])
      %{rows: [[calls]]} = #{module}.Repo.query!("SELECT count(*) FROM ai_model_call WHERE sam_org_id = $1", [Ecto.UUID.dump!(org_id)])
      IO.puts("AGENT_RUN: \#{state} model_calls=\#{calls}")

    other ->
      IO.puts("AGENT_RUN: refused " <> inspect(other, limit: 5))
  end
  """

  run_agent = fn -> mix.(app_dir, ["run", "-e", agent_script]) end

  {run_out, run_code} = run_agent.()

  unless run_code == 0 and run_out =~ "AGENT_RUN: succeeded model_calls=1" do
    IO.puts(run_out)
    halt.(1, "FAIL: the generated agent did not run to completion in the generated app.")
  end

  rename = fn from, to ->
    {out, code} = mix.(app_dir, ["run", "-e", "{:ok, _} = #{module}.Repo.start_link(); #{module}.Repo.query!(\"ALTER TABLE #{from} RENAME TO #{to}\")"])

    if code != 0 do
      IO.puts(out)
      halt.(1, "FAIL: could not rename #{from} to #{to} for the agent_install red path.")
    end
  end

  rename.("ai_agent_kill", "ai_agent_kill_away")
  {gone_out, gone_code} = mix.(app_dir, ["samen.verify.agent_install"])
  {refused_out, _} = run_agent.()
  rename.("ai_agent_kill_away", "ai_agent_kill")
  {back_out, back_code} = mix.(app_dir, ["samen.verify.agent_install"])

  if gone_code == 0 or not (gone_out =~ "table ai_agent_kill ") do
    IO.puts(gone_out)
    halt.(1, "FAIL: samen.verify.agent_install did not name a missing agent table.")
  end

  unless refused_out =~ "AGENT_RUN: refused {:error, :not_installed}" do
    IO.puts(refused_out)
    halt.(1, "FAIL: a run without its kill table did not answer :not_installed.")
  end

  if back_code != 0 do
    IO.puts(back_out)
    halt.(1, "FAIL: samen.verify.agent_install stayed red after the table came back.")
  end

  IO.puts("gen.agent: the generated agent ran to completion in the app; with one table away the verifier named it and")
  IO.puts("           a start answered :not_installed; both recovered.")

  # --- 4b. §5.8 flagship cycle: archive → hidden → restore → visible again, on the REAL --
  #         generated + migrated Crm.Widget (ci.sh above already ran `mix ecto.migrate`).
  archive_cycle_script = """
  # `config/test.exs` sets `start_repo?: false` (mix test's own DataCase owns the
  # sandboxed pool) — a plain `mix run -e` under MIX_ENV=test therefore does NOT start
  # the Repo via full app supervision. Start it directly (real pool, not sandboxed —
  # this script IS the only writer, no ExUnit concurrency to guard against here).
  {:ok, _} = #{module}.Repo.start_link()

  # The archive step below writes an `aud_event` row (archival audit) with no roll-forward running
  # under this bare `mix run`: the partition for it is the one the app's migration made for the
  # month it ran in.

  alias #{module}.Crm.Widget
  org_id = Ash.UUID.generate()

  {:ok, w} =
    Widget
    |> Ash.Changeset.for_create(:create, %{
      org_id: org_id,
      name: "archtest",
      label: "L",
      status: :active,
      secret: "s3cr3t-flagship-cycle"
    })
    |> Ash.create(authorize?: false)

  unless Enum.any?(Ash.read!(Widget, authorize?: false), &(&1.id == w.id)) do
    raise "FAIL: freshly-created Widget not visible in the default read"
  end

  {:ok, archived} = Samen.Archival.archive(w, authorize?: false)

  if archived.archived_at == nil do
    raise "FAIL: Samen.Archival.archive/2 did not set archived_at"
  end

  if Enum.any?(Ash.read!(Widget, authorize?: false), &(&1.id == w.id)) do
    raise "FAIL: archived Widget is STILL visible in the default read (hidden expected)"
  end

  {:ok, restored} = Samen.Archival.restore(archived, authorize?: false)

  if restored.archived_at != nil do
    raise "FAIL: Samen.Archival.restore/2 did not clear archived_at"
  end

  unless Enum.any?(Ash.read!(Widget, authorize?: false), &(&1.id == w.id)) do
    raise "FAIL: restored Widget is not visible again in the default read"
  end

  IO.puts("ARCHIVE_CYCLE: OK — archive -> hidden -> restore -> visible again, full round trip")
  """

  {cycle_out, cycle_code} = mix.(app_dir, ["run", "-e", archive_cycle_script])

  unless cycle_code == 0 and String.contains?(cycle_out, "ARCHIVE_CYCLE: OK") do
    IO.puts(cycle_out)
    halt.(1, "FAIL: the §5.8 archive/hidden/restore/visible cycle did not confirm on the generated --archivable Crm.Widget.")
  end

  IO.puts("D7a/§5.8: FLAGSHIP CYCLE CONFIRMED on the generated app — archive -> hidden from")
  IO.puts("          default read -> restore -> visible again, real Postgres round trip.")

  # --- 5. the per-resource anti-tautology probe confirms non-vacuity -------------------
  {probe_out, probe_code} =
    mix.(app_dir, ["run", "priv/crm_widget_anti_tautology_probe.exs"])

  if probe_code != 0 or not String.contains?(probe_out, "anti-tautology probe: CONFIRMED") do
    IO.puts(probe_out)
    halt.(1, "FAIL: the emitted per-resource anti-tautology probe did not confirm non-vacuity.")
  end

  IO.puts("D7a: the emitted anti-tautology probe CONFIRMED catalog-parity is non-vacuous.")

  # --- 6. SABOTAGE a red-path MECHANISM → the emitted red MUST flip ---------------------
  # Remove the `RoleAtLeast` admin gate from the generated resource: a member can now
  # create → the RBAC `admin_gate_red_path` (member create Forbidden) MUST fail.
  resource_pristine = File.read!(resource_file)

  gate_anchor = "      forbid_unless({Samen.Policy.RoleAtLeast, role: :admin})\n"

  unless String.contains?(resource_pristine, gate_anchor) do
    halt.(1, "FAIL: could not find the RoleAtLeast admin gate to sabotage in #{resource_file}.")
  end

  sabotaged_resource = String.replace(resource_pristine, gate_anchor, "")
  File.write!(resource_file, sabotaged_resource)

  {sab_out, sab_code} = mix.(app_dir, ["test", "test/crm_widget_rbac_red_path_test.exs"])
  IO.puts("\nsabotage — removed the RoleAtLeast admin gate:")
  IO.puts("  rbac red-path exit: #{sab_code}  (MUST be non-zero — a member can now create)")

  if sab_code == 0 do
    IO.puts(sab_out)
    halt.(1, "FAIL: the RBAC admin-gate red path STILL PASSED with the gate removed — TAUTOLOGY.")
  end

  # Revert byte-exact → the red path passes again.
  File.write!(resource_file, resource_pristine)

  if File.read!(resource_file) != resource_pristine do
    halt.(1, "FAIL: the sabotage revert was not byte-exact.")
  end

  {rev_out, rev_code} = mix.(app_dir, ["test", "test/crm_widget_rbac_red_path_test.exs"])
  IO.puts("  revert rbac red-path exit: #{rev_code}  (MUST be 0 — green again)")

  if rev_code != 0 do
    IO.puts(rev_out)
    halt.(1, "FAIL: the sabotage revert did not restore the RBAC red path to green.")
  end

  IO.puts("D7a: sabotage CONFIRMED — removing the admin gate flipped the RBAC red path, recovered.")

  elapsed = System.monotonic_time(:millisecond) - t0

  IO.puts("\nRESULT: POST-APP GENERATOR PROBE CONFIRMED (AC-G4-7 / AC-G26-1/3) —")
  IO.puts("`mix samen.gen.scope` + `mix samen.gen.resource` scaffolded a second scope+resource")
  IO.puts("(Crm.Widget --live) correct-by-construction: it compiled, catalogued, reserved its")
  IO.puts("abbrev, emitted index/show/form LiveViews on Samen.UI wired into the router, passed")
  IO.puts("the full ci.sh with the four G26 red-path files green + the --live mount-smoke +")
  IO.puts("the per-resource anti-tautology probe, and a red-path-mechanism sabotage flipped a")
  IO.puts("red path and reverted byte-exact. Total probe runtime: #{Float.round(elapsed / 1000, 1)}s. Zero residue.")

  cleanup.()
rescue
  e ->
    cleanup.()
    IO.puts("FAIL: post-app generator probe crashed before completion: #{Exception.message(e)}")
    IO.puts(Exception.format(:error, e, __STACKTRACE__))
    System.halt(1)
end
