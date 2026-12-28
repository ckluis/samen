# WS-D D6 — the FLAGSHIP generative proof (AC-X-1).
#
# The north-star claim of the whole workstream (design.md §"North star"): `mix samen.gen.app`
# emits a RUNNING product — web + API + seeds + observability — that is correct-by-construction
# from zero, the way pawchart is, WITHOUT a single hand-edit. A green that only asserts "ci.sh
# exits 0" cannot prove that: the running surfaces could be dead weight, the gate could be
# toothless, the seeds could bypass the vault, the observability could leak SQL text. This probe
# binds the claim to real behaviour, end to end, in ONE automated run:
#
#   1. GENERATE a fresh app with the FULL running product (web + api + seeds + observability,
#      all default-ON) PLUS `--modules files,search,csv,settings,billing` (WS-E: the five ≈0-LOC
#      framework end-user surfaces + the Samen.UI menu landing) and `--billing stripe`, into a project-local scratch
#      dir, using FRESH registry-safe abbrevs.
#   2. deps.get + `mix compile --warnings-as-errors` (via Gen.compile_and_dump!/1, which also
#      dumps the schema.dict + api_contract.v1.json baselines) — ZERO hand-edits.
#   3. Run the generated app's FULL ci.sh — the entire verifier gate (19 steps incl.
#      api_contract + ai_prompt_masking), the generated test suite (incl. the gen'd red-paths: record_vault,
#      the bounded/clamp/allowlist API red paths, the seeds vault-routing red path), and the
#      per-resource anti-tautology probe. It must PASS (exit 0).
#   4. SEED it via the emitted `mix <app>.seed` task, and confirm the seeds ran (the task
#      prints the seeded org id; the seeded 🔒 secrets are proven vault-routed by the gen'd
#      seeds_vault_test that step 3 already ran, and re-verified here by a raw-row scan).
#   5. BOOT it — start the supervision tree in :test-with-repo mode (real pool, endpoint
#      server:true on a scratch port) and assert over real HTTP:
#        * /healthz              → 200 "ok"          (liveness)
#        * /                     → 200                (the emitted landing page)
#        * /home?org=…           → 200                (the framework's landing page of an organisation)
#        * /plan?org=…           → 200                (`--billing stripe`: the plans, and "payments are not set up")
#        * /billing?org=…        → 200                (the Billing suite, `--modules billing`)
#        * /notifications?org=…  → 200                (the WS-A inbox)
#        * /operator/accounts    → 200                (the ADR-010 operator plane)
#        * /assets/samen_ui.css  → 200                (the UI kit via samen_web priv)
#        * /files · /search · /settings · /csv/import/record → 200  (WS-E --modules surfaces)
#        * /menu                 → the Samen.UI HomeLive MENU listing the mounted surfaces
#        * /api/v1/records       → key-less FAIL-CLOSED (no leak); tenant key → 200 with data;
#          the un-allowlisted vault secret + org boundary NEVER appear (deny-by-default).
#   5b. The SIGNED-IN JOURNEY (priv/gen_app_journey.exs): a SECOND boot of the generated app with the tenant-auth
#      gate ARMED, driven over real HTTP by people (anonymous, owner, teammate, operator) through the app's own pages;
#      every step must pass (docs/ci.md, "The journey check").
#      The probe fails if the journey exits non-zero or prints no verdict; one source flip (the generated router's
#      sign-in routes removed) must turn the journey red at its first step, and is restored byte-exact.
#   6. TWO SABOTAGES binding the new surfaces to real correctness (non-vacuity):
#        (a) delete a `show_fields` entry from the authored resource → the generated app's
#            `samen.verify.api_contract` step MUST flip to FAIL; revert → green again.
#        (b) drop `db_statement: :disabled` from the wired observability config → the
#            generated app's `no_plaintext_pii` tier MUST flip to FAIL; revert → green again.
#      Both reverts are byte-exact; both flips are proven (a probe whose sabotage cannot flip
#      is a tautology and halts non-zero).
#
# Zero scratch residue: the scratch app is removed on every exit path (success, failure, crash). Its abbrevs are in the app's
# own registry (ADR-062), so nothing outside the scratch directory is written; `scripts/gen_probe_guard.sh` compares the
# framework's `samen_core/priv/abbrev_registry.json` before and after, and removes the scratch directory after an interrupt,
# also after a SIGINT, which cannot be trapped inside the BEAM. The `:sigterm` trap below is for a run outside the guard.
#
# PARTS. The whole probe is too long for one CI job, so its phases are divided into PARTS (`parts` below), and
# `GEN_FLAGSHIP_PART=<part>` runs one of them; unset runs every phase in one go. Each part that needs the generated app
# generates and compiles its own (own name, database, ports and scratch directory: `scripts/gen_probe_guard.sh`), so the parts
# are independent and may run at the same time. Every phase body below is one `if phase?.(:name) do … end` block (its body is
# not re-indented, so its heredocs and history stay readable). A part fails unless exactly the phases it declares ran, and
# `scripts/ci_test.sh FLAGPARTS` proves that the parts divide the phases (each in one part) and that ci/steps.conf runs every part.
#
# Run:  cd samen_core && mix run priv/gen_app_flagship_probe.exs
# (Phase 2c builds a second, --deploy app as a packaged release and makes its first operator and account with its binary.)
# Exit: 0 only if the FULL running product generated with zero hand-edits, its ci.sh passed,
#       it seeded + booted + served every route, and BOTH sabotages flipped the gate and
#       reverted byte-exact with zero residue.

t0 = System.monotonic_time(:millisecond)

# The parts, in order, and the phases of each. One line per part: `scripts/ci_test.sh FLAGPARTS` reads this list.
parts = [
  {"app", [:gate, :boot, :journey, :dev]},
  {"prod", [:prod]},
  {"release", [:release]},
  {"sabotage", [:sabotage_a, :sabotage_b]}
]

part = System.get_env("GEN_FLAGSHIP_PART") || "all"

{part_index, part_tag, wanted_phases} =
  case Enum.find_index(parts, fn {name, _} -> name == part end) do
    nil when part == "all" ->
      {nil, "", Enum.flat_map(parts, &elem(&1, 1))}

    nil ->
      IO.puts("FAIL: GEN_FLAGSHIP_PART=#{inspect(part)} is not a part (#{Enum.map_join(parts, ", ", &elem(&1, 0))}; unset = all).")
      System.halt(1)

    # the tag makes the app name (and so its databases) of concurrent parts distinct
    i ->
      {i, <<?a + i>>, parts |> Enum.at(i) |> elem(1)}
  end

# `phase?.(:name)`: does this run execute the phase? When it does, its start is recorded (the check at the end reads the record).
Process.put(:flagship_phases, [])

phase? = fn name ->
  runs? = name in wanted_phases
  if runs?, do: Process.put(:flagship_phases, [{name, System.monotonic_time(:millisecond)} | Process.get(:flagship_phases)])
  runs?
end

Mix.Task.run("compile")

alias Samen.Gen.App, as: Gen

# --- unique, COLLISION-CHECKED app identity (fresh each run, collision-proof by construction)
# Delegated to `Samen.Gen.ProbeAbbrev.app_identity/4`: it searches the prefix + abbrev space
# (the seed is NOT fresh per run; per-checkout distinctness comes from `probe_base/2`) for an identity whose ENTIRE derived
# reserved set — aggregate + the authored resource —
# is clear of the framework's names AND internally distinct, advancing deterministically to the next
# candidate on ANY collision. This can never clash no matter how the committed registry grows;
# the old fixed-`j*` derivation + hand-remapped collisions (`jfl`) could, and DID, flake ci.sh.
# See Samen.Gen.ProbeAbbrev.
identity =
  Samen.Gen.ProbeAbbrev.app_identity(
    Samen.Gen.ProbeAbbrev.probe_base("Genflag" <> part_tag),
    [web: true, api: true, target: "."],
    %{},
    System.unique_integer([:positive])
  )

module = identity.module
prefix = identity.prefix
resource_abbrev = identity.abbrev

http_port_start = 4990 + rem(System.unique_integer([:positive]), 90)
# `unique_integer` is nearly the same in every fresh VM, so another checkout may pick the same port: take the first free one.
# Two parts at once may not draw from the same ports either, so each part has its own share of the range.
{port_base, port_span} = if part_index, do: {4990 + 18 * part_index, 18}, else: {4990, 90}
http_port = Samen.Gen.ProbeAbbrev.free_port(port_base + rem(http_port_start, port_span), port_base, port_span, [0, 1000, 1001, 2000])

samen_core_root = Gen.default_target() |> Path.join("samen_core")
scratch_root = Path.expand(Path.join(samen_core_root, ".."))

# T107: real `mktemp -d` — atomic, collision-immune, unique per run (was a fixed
# `_gen_flagship_scratch` name; two concurrent/orphaned runs of this probe could clash).
{scratch_parent_out, 0} =
  System.cmd("mktemp", ["-d", Path.join(scratch_root, if(part_index, do: "_gen_flagship_#{part}_scratch.XXXXXX", else: "_gen_flagship_scratch.XXXXXX"))])

scratch_parent = String.trim(scratch_parent_out)

cleanup = fn ->
  # the release phase's own throwaway Postgres cluster (started by this probe), stopped first
  case :persistent_term.get({:flagship_probe, :stop_release_pg}, nil) do
    nil -> :ok
    stop -> stop.()
  end

  # The production phase's own database (created by this probe, named from the generated app) is dropped first.
  case :persistent_term.get({:flagship_probe, :drop_prod_db}, nil) do
    nil ->
      :ok

    drop ->
      case drop.() do
        {_out, 0} -> :ok
        :ok -> :ok
        {out, code} -> IO.puts("FLAGSHIP: the production phase's own database was NOT dropped (exit #{code}):\n#{out}")
      end
  end

  # the development scratch database `mix setup` created (a no-op when the phase did not start or already dropped it)
  case :persistent_term.get({:flagship_probe, :drop_dev_db}, nil) do
    nil -> :ok
    drop -> drop.()
  end

  File.rm_rf!(scratch_parent)
end

halt = fn code, msg ->
  IO.puts(msg)
  cleanup.()
  System.halt(code)
end

# T107: SIGTERM defense-in-depth for standalone invocation (outside ci.sh). `:sigint` has
# no trap clause inside the BEAM.
# SAMEN_T107_DISABLE_INNER_TRAP=1 skips installing this trap — used ONLY by
# scripts/interrupt_probe_test.sh's negative control, to isolate proof of the OUTER
# ci.sh-level trap (scripts/gen_probe_guard.sh) without this inner layer masking it.
if System.get_env("SAMEN_T107_DISABLE_INNER_TRAP") != "1" do
  System.trap_signal(:sigterm, :t107_flagship_probe_sigterm, fn ->
    IO.puts("\nFATAL: SIGTERM received — removing the scratch app before exit.")
    cleanup.()
    System.halt(143)
  end)
end

IO.puts("== WS-D D6 FLAGSHIP probe (AC-X-1): --web --api --seeds --observability ==")
IO.puts("part=#{part} phases=#{Enum.join(wanted_phases, ",")}")
IO.puts("app module=#{module} prefix=#{prefix} abbrev=#{resource_abbrev} port=#{http_port}")

# WS-E `--modules`: mount the four ≈0-LOC framework end-user surfaces (files/search/csv over
# the framework's Primitives and the app's Vertical, settings over its Identity) AND surface them as a
# menu (the Samen.UI HomeLive landing). This binds the `--modules` selection to real behaviour:
# the mounted routes must serve, and the menu must render — with the full ci.sh still green. (`chat` is deliberately omitted: it is documented-with-
# prerequisite, not auto-mounted — proven by the unit suite, not this boot probe.)
selected_modules = "files,search,csv,settings,billing"

spec =
  Gen.build_spec(
    module: module,
    prefix: prefix,
    abbrev: resource_abbrev,
    target: scratch_parent,
    web: true,
    api: true,
    modules: selected_modules,
    billing: "stripe",
    port: http_port
  )

try do
  Gen.validate!(spec)
rescue
  e -> halt.(1, "FAIL: generated spec did not validate: #{Exception.message(e)}")
end

try do
  # (The release phase generates its own `--deploy` app, so a run of that phase alone does not build this one.)
  if wanted_phases != [:release] do
  Gen.reserve_abbrevs!(spec)
  Gen.write_app!(spec)
  # deps.get + compile --warnings-as-errors + dump schema.dict + dump api_contract.v1.json.
  Gen.compile_and_dump!(spec)
  end

  IO.puts("FLAGSHIP PHASE: generate took #{Float.round((System.monotonic_time(:millisecond) - t0) / 1000, 1)}s")

  app_dir = spec.app_dir
  otp_app = spec.otp_app

  run_gate = fn ->
    System.cmd("bash", ["ci.sh"], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  end

  # Every failure-path print of a command's output goes through here, so a generated or piped password never reaches a
  # kept log: `password: ...` lines are redacted, and so is each secret the caller names.
  show = fn out, secrets ->
    out
    |> String.replace(~r/password: \S+/, "password: <printed>")
    |> then(fn o -> Enum.reduce(secrets, o, fn secret, acc -> String.replace(acc, secret, "<printed>") end) end)
    |> IO.puts()
  end

  # Wrong-flip guard (D4-6 gate OBS-1): step banners are echoed on EVERY run, so a bare
  # substring match is satisfied regardless of where the gate died. ci.sh is
  # `set -euo pipefail`, so the LAST echoed "--- step N/M:" line IS the failing step.
  last_step = fn out ->
    case Regex.scan(~r/--- step \d+\/\d+:[^\n]*/, out) |> List.last() do
      nil -> ""
      [line] -> line
    end
  end

  # The key directory of the generated app's test database: the boot+seed script and the journey share it.
  app_keys = Path.join(scratch_parent, "app_keys")

  # The SECRET_KEY_BASE of the production build and of the release.
  prod_secret = String.duplicate("p", 40) <> "-prod-secret-from-the-environment-" <> String.duplicate("q", 24)

  if phase?.(:gate) do
  # --- 1. FULL ci.sh: the whole verifier gate + generated test suite + red-paths -------
  {gate_out, gate_code} = run_gate.()
  IO.puts("\nflagship gate exit: #{gate_code}  (MUST be 0 — correct-by-construction, ZERO hand-edits)")

  if gate_code != 0 do
    IO.puts(gate_out)
    halt.(1, "FAIL: the generated --web --api --seeds --observability app did NOT pass its full ci.sh.")
  end

  # ADR-043 §8a (A3): the gate RAN the catalog-meaning verifier (step 1c), strict: the new app has no baseline, so every
  # table and field it generates or mounts is described.
  unless gate_out =~ "mix samen.verify.catalog_meaning" and gate_out =~ ~r/samen\.verify\.catalog_meaning: \d+ table\(s\)/ do
    halt.(1, "FAIL (A3): the generated app's ci.sh did not run samen.verify.catalog_meaning.")
  end

  baseline_path = Path.join(app_dir, Samen.CatalogMeaning.Baseline.file_name())

  if File.exists?(baseline_path) do
    halt.(1, "FAIL (A3): a new app starts strict, but #{baseline_path} exists.")
  end

  IO.puts("FLAGSHIP (A3): the new app has no catalog_meaning.baseline; every table and field is described.")

  # The gate suite must have RUN the gen'd seeds vault-routing red path (D4) — assert it
  # was present + green, not silently absent (a suite that skips it proves nothing).
  unless File.exists?(Path.join(app_dir, "test/seeds_vault_test.exs")) do
    halt.(1, "FAIL: the generated app is missing the seeds vault-routing red path (D4).")
  end

  # AX-3: the generated app carries agent instructions (the gate, the hands-off rules). Present AND
  # specific to this app — a generic or absent file gives an agent nothing to ground on.
  agents_md = Path.join(app_dir, "AGENTS.md")

  unless File.exists?(agents_md) do
    halt.(1, "FAIL (AX-3): the generated app has no AGENTS.md.")
  end

  agents_text = File.read!(agents_md)

  for needle <- ["MIX_ENV=test bash ci.sh", "#{otp_app} CI gate: ALL PASSED", "NEVER add or edit rows",
                 "mix samen.abbrev.reserve --abbrev <abc> --owner <Module>", "schema.dict.json", "docs/upgrade/"] do
    unless String.contains?(agents_text, needle) do
      halt.(1, "FAIL (AX-3): the generated AGENTS.md lacks #{inspect(needle)}.")
    end
  end

  # ADR-064: a second language. The command writes the files for the app's texts and for the framework's; a translation in each is what
  # a reader of that language gets, and a text without one is in English. The files are removed again.
  {lang_out, lang_code} = System.cmd("mix", ["samen.text.language", "nl"], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  own_po = Path.join(app_dir, "priv/gettext/nl/LC_MESSAGES/default.po")
  samen_po = Path.join(app_dir, "priv/samen_gettext/nl/LC_MESSAGES/default.po")

  unless lang_code == 0 and File.exists?(own_po) and File.exists?(samen_po) and lang_out =~ ~s(add "nl" to `offered:`) do
    IO.puts(lang_out)
    halt.(1, "FAIL (languages): `mix samen.text.language nl` did not write the files of the app and of the framework.")
  end

  for {po, msgid, msgstr} <- [{own_po, "Product", "Producten"}, {samen_po, "Language", "Taal"}] do
    before = File.read!(po)
    translated = String.replace(before, ~s(msgid "#{msgid}"\nmsgstr ""), ~s(msgid "#{msgid}"\nmsgstr "#{msgstr}"))
    if translated == before, do: halt.(1, "FAIL (languages): #{po} has no empty entry #{inspect(msgid)}.")
    File.write!(po, translated)
  end

  say = """
  Application.put_env(:samen_core, Samen.Languages, Keyword.put(Application.fetch_env!(:samen_core, Samen.Languages), :offered, ["en", "nl"]))
  texts = Samen.Languages.with_language("nl", fn ->
    [Gettext.gettext(#{spec.module}.Gettext, "Product"), Gettext.gettext(Samen.Web.Gettext, "Language"), Gettext.gettext(#{spec.module}.Gettext, "Home")]
  end)
  IO.puts("IN DUTCH: " <> Enum.join(texts, ", "))
  """

  {say_out, _} = System.cmd("mix", ["run", "--no-start", "-e", say], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)

  unless say_out =~ "IN DUTCH: Producten, Taal, Home" do
    IO.puts(say_out)
    halt.(1, "FAIL (languages): the translations are not what a reader of the language gets.")
  end

  for dir <- ["priv/gettext", "priv/samen_gettext"], do: File.rm_rf!(Path.join(app_dir, dir))
  IO.puts("FLAGSHIP: a second language — its files are written, a translation of the app and one of the framework are used, the rest is English.")

  IO.puts("FLAGSHIP: full ci.sh green — verifier gate (19 steps incl. api_contract + ai_prompt_masking) + gen'd")
  IO.puts("          test suite (record_vault, API bounded/clamp/allowlist, seeds vault) + probe.")

  end

  if phase?.(:boot) do
  # --- 2. SEED via the emitted `mix <app>.seed`, then BOOT + HTTP-probe ----------------
  # A single boot script: run the seed task's Seeds.run/0 inside the booted app (the mix
  # task wraps exactly this), assert the seeded rows are vault-routed at rest, then probe
  # every mounted route + the JSON:API bounds over real HTTP.
  org = "00000000-0000-4000-8000-0000000000d6"

  boot_script = """
  # D6 flagship boot+seed driver (scratch — written by the probe, NOT an emitted file).
  # Runs under `mix run --no-start` in MIX_ENV=test: forces repo + web ON, real pool,
  # serves the endpoint, SEEDS via the app's Seeds module (what `mix <app>.seed` wraps),
  # proves the seed is vault-routed, then asserts every route over HTTP.

  # ONE key directory per database, as a deployment has: this script and the signed-in journey that follows
  # (`JOURNEY_KMS_DIR`) use the directory the probe names, created fresh here.
  kms = #{inspect(app_keys)}
  File.rm_rf!(kms)
  File.mkdir_p!(kms)
  Application.put_env(:samen_core, :kms_key_dir, kms)

  Application.put_env(:#{otp_app}, :start_repo?, true)

  repo_cfg =
    Application.get_env(:#{otp_app}, #{module}.Repo)
    |> Keyword.put(:pool, DBConnection.ConnectionPool)

  Application.put_env(:#{otp_app}, #{module}.Repo, repo_cfg)

  endpoint_cfg =
    Application.get_env(:#{otp_app}, #{module}Web.Endpoint)
    |> Keyword.merge(server: true, http: [ip: {127, 0, 0, 1}, port: #{http_port}])

  Application.put_env(:#{otp_app}, #{module}Web.Endpoint, endpoint_cfg)

  # The database of the generated app's own suite was bound to the key directory of that suite (the binding of a database
  # to its key store); this script starts a fresh directory for it, so it forgets that binding BEFORE the application starts
  # and reads the binding for the first time (this scratch test database only: a deployment never does).
  {:ok, _} = Application.ensure_all_started(:ecto_sql)
  {:ok, _} = Application.ensure_all_started(:postgrex)
  {:ok, forget_repo} = #{module}.Repo.start_link(pool_size: 1)
  #{module}.Repo.query!("DELETE FROM kms_store_binding")
  Supervisor.stop(forget_repo)

  {:ok, _} = Application.ensure_all_started(:#{otp_app})

  # A freshly migrated app takes audit writes before any roll-forward has run (MIX_ENV=test has
  # no Oban plugins, so nothing else made them): the `aud_event` migration creates the month it
  # ran in and the next two. With a fixed launch month instead, the archive cycle's audit write
  # below failed with "no partition of relation aud_event" in any later month.
  migrated_partitions =
    #{module}.Repo |> Samen.AuditEvent.PartitionManager.list_partitions() |> Enum.map(&elem(&1, 0))

  for month <- [Date.utc_today(), Date.shift(Date.utc_today(), month: 2)] do
    name = Samen.AuditEvent.PartitionManager.partition_name(month)

    unless name in migrated_partitions do
      IO.puts("FLAGSHIP FAIL: the migrated app has no \#{name} partition; it has \#{inspect(migrated_partitions)}")
      System.halt(1)
    end
  end

  # `mix run` prunes unused-OTP-app code paths; restore inets for the HTTP client.
  Mix.ensure_application!(:inets)
  {:ok, _} = Application.ensure_all_started(:inets)

  # --- ADR-044 §9.3(d)/§9.2 (T82 fix round, WS-J J5) — the ZERO-CONFIG fleet
  # honesty proof, IN-PROCESS (the "gen_app zero-config probe" ADR §9.3 binds
  # to T82 by name). A freshly generated app, with NO fleet config anywhere in
  # this boot, must default to `:embedded` mode and read back exactly one
  # honest self-row, zero DB/network dependency. This is the SUBSTRATE half of
  # J5's zero-config claim; the "cockpit renders it" half needs
  # /operator/fleet, which is T84's (not built yet) — tracked, not silently
  # skipped. ----------------------------------------------------------------
  unless Samen.Fleet.mode(:#{otp_app}) == :embedded do
    IO.puts("FLAGSHIP FAIL: Samen.Fleet.mode(:#{otp_app}) != :embedded with zero fleet config — \#{inspect(Samen.Fleet.mode(:#{otp_app}))}")
    System.halt(1)
  end

  case Samen.Fleet.read(:#{otp_app}) do
    {:ok, %{rows: [_row], reporting: 1, total: 1}} ->
      IO.puts("FLAGSHIP: Samen.Fleet.mode(:#{otp_app}) == :embedded, read/2 -> exactly one honest self-row, zero config")

    other ->
      IO.puts("FLAGSHIP FAIL: Samen.Fleet.read(:#{otp_app}) did not return exactly one honest self-row — \#{inspect(other)}")
      System.halt(1)
  end

  # --- SEED via the app's Seeds module (the exact call `mix #{otp_app}.seed` makes) ----
  seed_org = #{module}.Seeds.run()

  unless seed_org == #{module}.Seeds.org_id() do
    IO.puts("FLAGSHIP FAIL: seed did not return the expected org id")
    System.halt(1)
  end

  # Prove the seed is vault-routed AT REST (D4/AC-G4-4): the raw domain column holds a
  # vt_* token, and NONE of the seeded plaintext secrets appear at rest.
  seeded_plaintexts =
    #{module}.Seeds.records() |> Enum.map(fn {_n, _s, secret} -> secret end)

  org_dumped = Ecto.UUID.dump!(seed_org)

  %{rows: raw_rows} =
    Ecto.Adapters.SQL.query!(
      #{module}.Repo,
      "SELECT pii_#{spec.abbrev}_secret FROM #{spec.resource_table} WHERE #{spec.abbrev}_org_id = $1",
      [org_dumped]
    )

  raw_secrets = Enum.map(raw_rows, fn [r] -> r end)

  if raw_secrets == [] do
    IO.puts("FLAGSHIP FAIL: seed wrote no rows for the seed org")
    System.halt(1)
  end

  leaked =
    Enum.any?(raw_secrets, fn raw ->
      not (is_binary(raw) and String.starts_with?(raw, "vt_")) or raw in seeded_plaintexts
    end)

  if leaked do
    IO.puts("FLAGSHIP FAIL: a seeded 🔒 secret is at rest as plaintext (vault bypassed)")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: `mix #{otp_app}.seed` seeded \#{length(raw_secrets)} rows — all vault-routed (vt_*), no plaintext at rest")

  get = fn path ->
    url = ~c"http://127.0.0.1:#{http_port}\#{path}"

    case :httpc.request(:get, {url, []}, [], body_format: :binary) do
      {:ok, {{_, code, _}, _hdrs, body}} -> {code, body}
      other -> raise "HTTP GET \#{path} failed: \#{inspect(other)}"
    end
  end

  # B-SEC / S3 — a GET that must be REFUSED (no autoredirect, so the 302 itself is asserted
  # rather than the login page httpc would silently follow to).
  refuses = fn path, why ->
    url = ~c"http://127.0.0.1:#{http_port}\#{path}"

    case :httpc.request(:get, {url, []}, [autoredirect: false], body_format: :binary) do
      {:ok, {{_, 302, _}, hdrs, _body}} ->
        loc = for({~c"location", v} <- hdrs, do: to_string(v)) |> List.first()

        unless loc && String.starts_with?(loc, "/login") do
          IO.puts("FLAGSHIP FAIL: GET \#{path} redirected to \#{inspect(loc)}, expected /login (\#{why})")
          System.halt(1)
        end

        IO.puts("FLAGSHIP: GET \#{path} → 302 /login (REFUSED — \#{why})")

      {:ok, {{_, code, _}, _hdrs, _body}} ->
        IO.puts("FLAGSHIP FAIL: GET \#{path} → \#{code}, expected a 302 to /login (\#{why})")
        System.halt(1)

      other ->
        raise "HTTP GET \#{path} failed: \#{inspect(other)}"
    end
  end

  check = fn path, expect ->
    {code, body} = get.(path)

    unless code == 200 do
      IO.puts("FLAGSHIP FAIL: GET \#{path} → \#{code}")
      IO.puts(String.slice(body, 0, 2000))
      System.halt(1)
    end

    if expect && !String.contains?(body, expect) do
      IO.puts("FLAGSHIP FAIL: GET \#{path} → 200 but body lacks \#{inspect(expect)}")
      System.halt(1)
    end

    IO.puts("FLAGSHIP: GET \#{path} → 200 OK")
  end

  check.("/healthz", "ok")
  check.("/", "#{module}")
  check.("/home?org=#{org}", nil)
  check.("/billing?org=#{org}", nil)

  # B10/T26 — the billing SETTINGS page, EMITTED by gen.app with zero hand-edits (the
  # route flows automatically through the `samen_module_routes(:billing, ...)` line of `--modules billing`,
  # via samen_web's own `__routes__(:billing, path)` route table). No Stripe variable is set here, so
  # `:billing_provider` is not configured and the page MUST render the honest "bring your billing" empty
  # state (ADR-038 §3.5 B10) — the exact copy, asserted here, not just a 200.
  check.("/billing/settings?org=#{org}", "No billing provider is configured for this workspace")

  # A new app starts with the suite off (this one asked for it with `--modules billing`): its pages are not there, the plan of the organisation is.
  # Payments and the operator's console go on without it.
  suites = Application.get_env(:samen_core, Samen.Suites)
  Application.put_env(:samen_core, Samen.Suites, off: [:billing])

  case get.("/billing?org=#{org}") do
    {404, _body} -> IO.puts("FLAGSHIP: GET /billing with Billing off → 404 OK")
    {code, _body} -> IO.puts("FLAGSHIP FAIL: GET /billing with Billing off → \#{code}, want 404") && System.halt(1)
  end

  check.("/plan?org=#{org}", nil)
  check.("/operator/accounts", nil)
  Application.put_env(:samen_core, Samen.Suites, suites)

  # What an organisation buys from the app: the plans the app's own list writes, and no way to pay while no provider is set up.
  0 = Samen.Billing.Platform.sync_command(#{module}.Plans.platform(), #{module}.Plans.all())
  check.("/plan?org=#{org}", "Payments are not set up for this app yet")
  check.("/plan?org=#{org}", hd(#{module}.Plans.all()).label)

  check.("/notifications?org=#{org}", nil)
  check.("/operator/accounts", nil)

  # ADR-055: the operator revenue and analytics panes ride the generated router by default and read `mrr_revenue_rollup` and
  # `paf_product_event_rollup`, which the kernel delegate creates (a rollup starts empty: the host's ledgers fill it). Without
  # the tables each pane renders its FAILED-read state; here each renders a DATA state (rows or the honest empty state).
  for table <- ["mrr_revenue_rollup", "paf_product_event_rollup"] do
    %{rows: [[reg]]} = Ecto.Adapters.SQL.query!(#{module}.Repo, "SELECT to_regclass(current_schema() || '.' || $1)::text", [table])

    if reg == nil do
      IO.puts("FLAGSHIP FAIL: the generated app has no \#{table} table, which its default operator pane reads")
      System.halt(1)
    end
  end

  for {path, failed_states, data_states} <- [
        {"/operator/revenue", ["revenue-error", "cohorts-error", "plan-mrr-error"], ["revenue-empty", "<table"]},
        {"/operator/analytics", ["funnel-error", "retention-error"], ["funnel-empty", "<table"]}
      ] do
    {code, body} = get.(path)

    cond do
      code != 200 ->
        IO.puts("FLAGSHIP FAIL: GET \#{path} → \#{code}")
        System.halt(1)

      failed = Enum.find(failed_states, &String.contains?(body, &1)) ->
        IO.puts("FLAGSHIP FAIL: GET \#{path} rendered its failed-read state (\#{failed}): the rollup it reads is missing or unreadable")
        System.halt(1)

      not Enum.any?(data_states, &String.contains?(body, &1)) ->
        IO.puts("FLAGSHIP FAIL: GET \#{path} rendered neither rows nor its empty data state")
        System.halt(1)

      true ->
        IO.puts("FLAGSHIP: GET \#{path} → 200, data state (no failed-read state)")
    end
  end
  check.("/assets/samen_ui.css", nil)

  # --- WS-E `--modules`: the four mounted surface routes serve (dead-render 200) -----------
  check.("/files?org=#{org}", nil)
  check.("/search?org=#{org}", nil)
  check.("/settings?org=#{org}", nil)
  check.("/csv/import/record?org=#{org}", nil)

  # --- WS-E `--modules`: the MENU renders — the Samen.UI HomeLive menu at `/menu` lists the
  #     mounted surfaces as real navigation (the "undocumented as a menu" fix). GET with a
  #     real ?org= so every rendered href carries a resolvable org selector. -----------------
  {menu_code, menu_body} = get.("/menu?org=#{org}")
  menu_labels = ["Files", "Search", "Settings", "CSV import", "Product"]

  unless menu_code == 200 and Enum.all?(menu_labels, &String.contains?(menu_body, &1)) do
    IO.puts("FLAGSHIP FAIL: GET /menu did not render the --modules menu (code " <> Integer.to_string(menu_code) <> ")")
    IO.puts(String.slice(menu_body, 0, 2000))
    System.halt(1)
  end

  # The org id reaches every nav href as ONE query value: an `org` that itself carries `&` and `=` stays one value.
  {enc_code, enc_body} = get.("/menu?org=a%26user%3Dx")

  unless enc_code == 200 and String.contains?(enc_body, "?org=a%26user%3Dx") and
           not String.contains?(enc_body, "org=a&amp;user=x") and not String.contains?(enc_body, "org=a&user=x") do
    IO.puts("FLAGSHIP FAIL: GET /menu?org=a%26user%3Dx did not carry the org id URL-encoded in the nav hrefs (code " <> Integer.to_string(enc_code) <> ")")
    IO.puts(String.slice(enc_body, 0, 2000))
    System.halt(1)
  end

  # A non-text `org` (`?org[a]=b` is a map) is treated as absent: the menu still answers 200.
  {map_code, _map_body} = get.("/menu?org%5Ba%5D=b")

  unless map_code == 200 do
    IO.puts("FLAGSHIP FAIL: GET /menu?org[a]=b answered " <> Integer.to_string(map_code) <> ", expected 200 (a non-text org is absent)")
    System.halt(1)
  end

  # --- X1 (luminary pre-merge HIGH — ADR-045 §4.1): the DURABLE dead-link guard. -----------
  # The ≈0-LOC adoption promise is load-bearing: the FIRST thing an adopter does is open `/`
  # and click a nav link. The prior nav rendered CRM/Support/Marketing/Automation groups the
  # generated router NEVER mounts → the first click raised `Phoenix.Router.NoRouteError` (404).
  # This guard proves that CANNOT happen for THIS --modules subset: extract EVERY internal href
  # the landing nav emits and GET each — a link to an unmounted surface 404s and fails here.
  # This is the regression guard that makes an X1-class nav regression RED in the gate (a probe
  # that only asserted the 5 selected labels appear — as this one used to — never saw it).
  nav_hrefs =
    Regex.scan(~r/href="([^"]+)"/, menu_body)
    |> Enum.map(fn [_, h] -> String.replace(h, "&amp;", "&") end)
    |> Enum.filter(&String.starts_with?(&1, "/"))
    |> Enum.reject(&(String.starts_with?(&1, "/assets") or String.starts_with?(&1, "/api")))
    |> Enum.uniq()

  if nav_hrefs == [] do
    IO.puts("FLAGSHIP FAIL: the landing nav rendered NO internal links — the X1 dead-link guard would be vacuous")
    IO.puts(String.slice(menu_body, 0, 2000))
    System.halt(1)
  end

  dead_links =
    Enum.filter(nav_hrefs, fn href ->
      {code, _body} = get.(href)
      code != 200
    end)

  if dead_links != [] do
    IO.puts("FLAGSHIP FAIL: X1 — the landing nav has DEAD links (unmounted routes → NoRouteError):")

    Enum.each(dead_links, fn href ->
      {code, _body} = get.(href)
      IO.puts("  \#{href} → \#{code}")
    end)

    System.halt(1)
  end

  # The specific X1 class, named: the generated router mounts NEITHER of these groups, so no
  # link to them may appear (belt-and-braces over the resolution sweep above).
  x1_unmounted = ["/crm/", "/support", "/marketing/", "/automation"]

  if Enum.any?(nav_hrefs, fn href -> Enum.any?(x1_unmounted, &String.starts_with?(href, &1)) end) do
    IO.puts("FLAGSHIP FAIL: X1 — the landing nav links to an unmounted CRM/Support/Marketing/Automation surface")
    IO.puts("  hrefs: \#{inspect(nav_hrefs)}")
    System.halt(1)
  end

  IO.puts(
    "FLAGSHIP: GET /menu → 200 Samen.UI menu (HomeLive) lists the mounted --modules surfaces AND " <>
      "all \#{length(nav_hrefs)} rendered nav links resolve to a mounted route (X1: zero dead links, NoRouteError-free)"
  )

  # --- The public JSON:API: key-less fail-closed, tenant key serves, deny-by-default ---
  api_org = Ecto.UUID.generate()
  api_secret = "SECRET-FLAGSHIP-\#{System.unique_integer([:positive])}"

  {:ok, flagship_record} =
    #{module}.Vertical.Record
    |> Ash.Changeset.for_create(:create, %{
      org_id: api_org,
      name: "FlagshipRecord",
      segment: "alpha",
      secret: api_secret
    })
    |> Ash.create(authorize?: false)

  # --- T37h (ADR-040 §5.8): the default-archivable Vertical.Record — archive → hidden
  #     from the default read → restore → visible again, on THIS generated app's real DB.
  {:ok, flagship_archived} = Samen.Archival.archive(flagship_record, authorize?: false)

  if flagship_archived.archived_at == nil do
    IO.puts("FLAGSHIP FAIL: Samen.Archival.archive/2 did not set archived_at on Vertical.Record")
    System.halt(1)
  end

  if Enum.any?(Ash.read!(#{module}.Vertical.Record, authorize?: false), &(&1.id == flagship_record.id)) do
    IO.puts("FLAGSHIP FAIL: archived Vertical.Record is STILL visible in the default read")
    System.halt(1)
  end

  {:ok, flagship_restored} = Samen.Archival.restore(flagship_archived, authorize?: false)

  if flagship_restored.archived_at != nil do
    IO.puts("FLAGSHIP FAIL: Samen.Archival.restore/2 did not clear archived_at")
    System.halt(1)
  end

  unless Enum.any?(Ash.read!(#{module}.Vertical.Record, authorize?: false), &(&1.id == flagship_record.id)) do
    IO.puts("FLAGSHIP FAIL: restored Vertical.Record is not visible again in the default read")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: §5.8 archive -> hidden -> restore -> visible again on the default-archivable Vertical.Record")

  # --- T37h (gen-approval-golden fold-in): reveal-approve routes THROUGH Samen.Approvals,
  #     NOT the pre-T35 inline fallback — `mix samen.gen.app` now wires
  #     `config :samen_core, Samen.Approvals` to the framework's approvals, closing the T35 verifier's non-fatal note. Proof: Grants.request/1's
  #     dual-write opens a REAL pii_reveal Approval row (an unwired host would silently
  #     no-op there — `open_engine_approval/1` rescues to `:ok`), and Grants.approve/2
  #     transitions that SAME row to :approved (the inline fallback never touches it —
  #     a host stuck on the fallback would leave it :pending forever).
  reveal_subject = "flagship-subject-\#{System.unique_integer([:positive])}"
  reveal_requestor = "flagship-requestor-\#{System.unique_integer([:positive])}"
  reveal_granter = "flagship-granter-\#{System.unique_integer([:positive])}"

  baseline_approvals = length(Ash.read!(Samen.Scopes.Approvals.Approval, authorize?: false))

  {:ok, reveal_req} =
    Samen.Reveal.Grants.request(%{
      subject_id: reveal_subject,
      requestor_id: reveal_requestor,
      reason: "flagship-probe-audit-review"
    })

  after_request_approvals = length(Ash.read!(Samen.Scopes.Approvals.Approval, authorize?: false))

  if after_request_approvals != baseline_approvals + 1 do
    IO.puts("FLAGSHIP FAIL: Grants.request/1 did not open a pii_reveal Approval through " <>
              "Samen.Approvals (baseline \#{baseline_approvals}, after \#{after_request_approvals}) " <>
              "— reveal-approve is on the pre-T35 inline fallback, not the engine.")
    System.halt(1)
  end

  {:ok, _reveal_grant} = Samen.Reveal.Grants.approve(reveal_req, %{granted_by: reveal_granter})

  approval_row =
    Samen.Scopes.Approvals.Approval
    |> Ash.read!(authorize?: false)
    |> Enum.find(&(&1.requested_by == reveal_requestor))

  if approval_row == nil or approval_row.state != :approved do
    IO.puts("FLAGSHIP FAIL: the pii_reveal Approval row did not transition to :approved via " <>
              "Grants.approve/2 (found \#{inspect(approval_row && approval_row.state)}) — " <>
              "reveal-approve did NOT route through Samen.Approvals.")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: T37h reveal-approve routes THROUGH Samen.Approvals (Approval opened by " <>
            "Grants.request/1, approved -> :approved by Grants.approve/2) — not the pre-T35 " <>
            "inline fallback.")

  # --- ADR-055: a REAL reveal in the generated app's OWN database, built only from its own migrations. Until the
  #     kernel delegate existed this app had no `osp_operator_suspension` (the suspension check fails CLOSED, so EVERY
  #     reveal was denied) and no `aud_chain` (events were unchained; `verify_chain` raised). The T37h block above stops at
  #     request + approve and never revealed, which is how that stayed green. Here: a denied reveal before any grant
  #     (control), then — after the grant — `Samen.Reveal.reveal/5` returns the seeded plaintext of the vault field
  #     (no `:repo` passed: the configured `:vault_repo` is used), the org's audit chain verifies and lists the
  #     grant lifecycle, and after revoke the same reveal is denied again (control).
  real_subject = to_string(flagship_record.id)
  real_operator = "flagship-reveal-operator-\#{System.unique_integer([:positive])}"

  %{rows: [[real_token]]} =
    Ecto.Adapters.SQL.query!(
      #{module}.Repo,
      "SELECT pii_#{spec.abbrev}_secret FROM #{spec.resource_table} WHERE #{spec.abbrev}_id = $1",
      [Ecto.UUID.dump!(flagship_record.id)]
    )

  real_masked = Samen.Masked.new(real_token, :pii_sensitive)

  real_reveal = fn ->
    Samen.Reveal.reveal(real_operator, real_masked, :reveal_#{spec.abbrev}, #{module}.Vertical.Record, subject_id: real_subject)
  end

  unless String.starts_with?(real_token, "vt_") and real_token != api_secret do
    IO.puts("FLAGSHIP FAIL: the seeded vault field is not a vault token at rest")
    System.halt(1)
  end

  # The denial before any grant must be FOR THE GRANT. `{:error, :denied}` is also what a missing or unreadable suspension
  # table answers (the check fails closed), so first prove that cause is not in play: the table EXISTS and answers "not
  # suspended" for this operator (`Suspension.status/1` is `{:error, :unavailable}` when it cannot read the table).
  %{rows: [[suspension_reg]]} =
    Ecto.Adapters.SQL.query!(#{module}.Repo, "SELECT to_regclass(current_schema() || '.osp_operator_suspension')::text")

  if suspension_reg == nil do
    IO.puts("FLAGSHIP FAIL: the generated app has no osp_operator_suspension table (every reveal would be denied for that reason)")
    System.halt(1)
  end

  case Samen.OperatorPlane.Suspension.status(real_operator) do
    {:ok, false} ->
      :ok

    other ->
      IO.puts("FLAGSHIP FAIL: the suspension check does not answer {:ok, false} for a never-suspended operator: \#{inspect(other)}")
      System.halt(1)
  end

  # What counts as a "listed event" below: the GRANT LIFECYCLE (`Samen.Reveal.Grants` writes one chain event for the approved
  # grant and one for the revoke, both into the grant's own org; a successful reveal itself writes none). The chain is
  # counted as a DELTA around this probe's own actions, so entries other writers made earlier in the same org cannot satisfy it.
  chain_entries = fn ->
    case Samen.AuditChain.verify_chain(api_org) do
      {:ok, %{entries: n}} ->
        n

      other ->
        IO.puts("FLAGSHIP FAIL: the generated app's audit chain does not verify: \#{inspect(other)}")
        System.halt(1)
    end
  end

  chain_before = chain_entries.()

  case real_reveal.() do
    {:error, :denied} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: a reveal BEFORE any grant was not denied: \#{inspect(other)}")
      System.halt(1)
  end

  {:ok, real_req} =
    Samen.Reveal.Grants.request(%{
      subject_id: real_subject,
      requestor_id: real_operator,
      reason: "flagship-real-reveal",
      org_id: api_org
    })

  {:ok, real_grant} = Samen.Reveal.Grants.approve(real_req, %{granted_by: "flagship-real-granter", org_id: api_org})

  case real_reveal.() do
    {:ok, plaintext} when plaintext == api_secret ->
      :ok

    other ->
      IO.puts("FLAGSHIP FAIL: Samen.Reveal.reveal/5 after approval did not return the seeded plaintext " <>
                "(suspension table / vault / grant): \#{inspect(other, limit: 5)}")
      System.halt(1)
  end

  chain_after_grant = chain_entries.()

  if chain_after_grant <= chain_before do
    IO.puts("FLAGSHIP FAIL: the grant added no entry to the audit chain (before \#{chain_before}, after \#{chain_after_grant})")
    System.halt(1)
  end

  real_events = Samen.AuditChain.reveal_events_for_org(api_org)

  unless Enum.any?(real_events, &(&1.subject_id == real_subject and &1.detail =~ "granted")) do
    IO.puts("FLAGSHIP FAIL: reveal_events_for_org does not list the grant of the real reveal: \#{inspect(real_events)}")
    System.halt(1)
  end

  {:ok, _} = Samen.Reveal.Grants.revoke(real_grant.id, %{org_id: api_org})

  if chain_entries.() <= chain_after_grant do
    IO.puts("FLAGSHIP FAIL: the revoke added no entry to the audit chain (it stayed at \#{chain_after_grant})")
    System.halt(1)
  end

  real_events_after = Samen.AuditChain.reveal_events_for_org(api_org)

  unless Enum.any?(real_events_after, &(&1.subject_id == real_subject and &1.detail =~ "revoked")) do
    IO.puts("FLAGSHIP FAIL: reveal_events_for_org does not list the revoke of the real reveal: \#{inspect(real_events_after)}")
    System.halt(1)
  end

  case real_reveal.() do
    {:error, :denied} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: a reveal AFTER revoke was not denied: \#{inspect(other)}")
      System.halt(1)
  end

  IO.puts("FLAGSHIP: ADR-055 a REAL reveal in the generated app returns the seeded plaintext after approve " <>
            "(denied before the grant and after revoke), the audit chain verifies and lists the grant")

  # A subject export of the record this app generated, with nothing configured by hand: the organisation is established
  # from the record, the scaffolded sensitive field is personal data and comes back in clear, and another organisation
  # is refused.
  case Samen.Dsar.export_subject(real_subject, plane: :tenant, org_id: api_org) do
    {:ok, %{organization: %{checked: true}, records: [%{archived_at: nil}], withheld: [], personal_data: [%{field: "secret", value: ^api_secret, current: true}]}} ->
      :ok

    other ->
      IO.puts("FLAGSHIP FAIL: the subject export of the generated record is not complete: \#{inspect(other, limit: 20)}")
      System.halt(1)
  end

  case Samen.Dsar.export_subject(real_subject, plane: :tenant, org_id: Ecto.UUID.generate()) do
    {:error, :subject_not_in_org} ->
      :ok

    other ->
      IO.puts("FLAGSHIP FAIL: a subject export for another organisation was not refused: \#{inspect(other, limit: 5)}")
      System.halt(1)
  end

  IO.puts("FLAGSHIP: a subject export of the generated record returns its sensitive field in clear to its own organisation and refuses another one")

  {:ok, api_user} =
    Samen.Scopes.Identity.User
    |> Ash.Changeset.for_create(:create, %{
      handle: "flagship-keymaster",
      org_id: api_org,
      full_name: %{first: "Flag", last: "Ship"},
      emails: ["flagship-keymaster@example.com"]
    })
    |> Ash.create(authorize?: false)

  {:ok, api_mbr} =
    Samen.Scopes.Identity.Membership
    |> Ash.Changeset.for_create(:create, %{role: :admin, org_id: api_org, user_id: api_user.id})
    |> Ash.create(authorize?: false)

  raw_api_key = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  {:ok, _key} =
    Samen.Scopes.Identity.ApiKey
    |> Ash.Changeset.for_create(:create, %{
      plane: :tenant,
      scopes: %{"vertical" => ["read"]},
      minter_role: :admin,
      org_id: api_org,
      membership_id: api_mbr.id
    })
    |> Ash.Changeset.force_change_attribute(
      :token_digest,
      #{module}Web.Api.KeyAuthPlug.digest(raw_api_key)
    )
    |> Ash.create(authorize?: false)

  auth_get = fn path ->
    url = ~c"http://127.0.0.1:#{http_port}\#{path}"
    headers = [{~c"authorization", String.to_charlist("Bearer " <> raw_api_key)}]

    case :httpc.request(:get, {url, headers}, [], body_format: :binary) do
      {:ok, {{_, code, _}, _hdrs, body}} -> {code, body}
      other -> raise "HTTP GET \#{path} failed: \#{inspect(other)}"
    end
  end

  {keyless_code, keyless_body} = get.("/api/v1/records")

  keyless_jsonapi? =
    String.contains?(keyless_body, "\\"data\\"") or String.contains?(keyless_body, "\\"errors\\"")

  if keyless_code in [200, 401, 403] and keyless_jsonapi? and
       not String.contains?(keyless_body, "FlagshipRecord") do
    IO.puts("FLAGSHIP: GET /api/v1/records (key-less) → \#{keyless_code} (fail-closed, no leak)")
  else
    IO.puts("FLAGSHIP FAIL: GET /api/v1/records (key-less) → \#{keyless_code}")
    IO.puts(String.slice(keyless_body, 0, 2000))
    System.halt(1)
  end

  {api_code, api_body} = auth_get.("/api/v1/records")

  if api_code == 200 and String.contains?(api_body, "\\"data\\"") and
       String.contains?(api_body, "FlagshipRecord") do
    IO.puts("FLAGSHIP: GET /api/v1/records (tenant key) → 200 WITH the row (API bounds serve)")
  else
    IO.puts("FLAGSHIP FAIL: GET /api/v1/records (tenant key) → \#{api_code}")
    IO.puts(String.slice(api_body, 0, 2000))
    System.halt(1)
  end

  # 2b. A key minted with NO scopes authorizes nothing (scopes are enforced): refused, no row leaked. The SAME
  # org, role and route as the tenant key above, which was served: only the scopes differ.
  raw_empty_key = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  # the resource's own create refuses a key with no scopes, so the row is seeded (as a key stored before scopes
  # were required is): it bypasses the action
  _empty_key =
    Ash.Seed.seed!(Samen.Scopes.Identity.ApiKey, %{
      plane: :tenant,
      scopes: %{},
      minter_role: :admin,
      org_id: api_org,
      membership_id: api_mbr.id,
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      token_digest: #{module}Web.Api.KeyAuthPlug.digest(raw_empty_key)
    })

  empty_headers = [{~c"authorization", String.to_charlist("Bearer " <> raw_empty_key)}]

  {empty_code, empty_body} =
    case :httpc.request(:get, {~c"http://127.0.0.1:#{http_port}/api/v1/records", empty_headers}, [], body_format: :binary) do
      {:ok, {{_, code, _}, _hdrs, body}} -> {code, body}
      other -> raise "HTTP GET /api/v1/records (empty-scope key) failed: \#{inspect(other)}"
    end

  if empty_code == 403 and not String.contains?(empty_body, "FlagshipRecord") do
    IO.puts("FLAGSHIP: GET /api/v1/records (key with no scopes) → 403, no row (an empty scope set authorizes nothing)")
  else
    IO.puts("FLAGSHIP FAIL: GET /api/v1/records (key with no scopes) → \#{empty_code}")
    IO.puts(String.slice(empty_body, 0, 2000))
    System.halt(1)
  end

  if String.contains?(api_body, api_secret) or String.contains?(api_body, api_org) do
    IO.puts("FLAGSHIP FAIL: an un-allowlisted field value leaked into the /api/v1 payload")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: /api/v1/records payload omits the un-allowlisted secret/org_id (deny-by-default)")

  # 2c. The same key over MCP: the read routes are its tools, and the row comes back without the un-allowlisted values.
  Code.require_file(#{inspect(Path.join(samen_core_root, "priv/probe_support/mcp_http.exs"))})

  Samen.Probe.McpHttp.run!("http://127.0.0.1:#{http_port}", raw_api_key,
    tag: "FLAGSHIP",
    row: "FlagshipRecord",
    hidden: [api_secret, api_org]
  )

  # 2c. `/api/help` (Samen.Api.Help) over real HTTP, mounted by the generator with ZERO hand-edits: no key is 401, the
  # tenant key is described its one resource, an unknown type is a 404, a key with no scopes is described nothing, and
  # an API error carries the hint and the link. Only names and classes: no row value, no un-allowlisted field.
  {help_keyless_code, help_keyless_body} = get.("/api/help")
  {help_code, help_body} = auth_get.("/api/help")
  {help_type_code, help_type_body} = auth_get.("/api/help/record")
  {help_none_code, _help_none_body} = auth_get.("/api/help/no_such_type")

  {help_empty_code, help_empty_body} =
    case :httpc.request(:get, {~c"http://127.0.0.1:#{http_port}/api/help", empty_headers}, [], body_format: :binary) do
      {:ok, {{_, code, _}, _hdrs, body}} -> {code, body}
      other -> raise "HTTP GET /api/help (empty-scope key) failed: \#{inspect(other)}"
    end

  help_leaks? =
    Enum.any?([help_body, help_type_body, help_empty_body], fn body ->
      String.contains?(body, "FlagshipRecord") or String.contains?(body, api_secret) or
        String.contains?(body, "\\"secret\\"") or String.contains?(body, api_org)
    end)

  help_error_hinted? =
    String.contains?(empty_body, "\\"_hint\\"") and String.contains?(empty_body, "\\"about\\":\\"/api/help\\"")

  if help_keyless_code == 401 and not String.contains?(help_keyless_body, "record") and
       help_code == 200 and String.contains?(help_body, "\\"type\\":\\"record\\"") and
       help_type_code == 200 and String.contains?(help_type_body, "\\"name\\":\\"segment\\"") and
       help_none_code == 404 and
       help_empty_code == 200 and String.contains?(help_empty_body, "\\"resources\\":[]") and
       help_error_hinted? and not help_leaks? do
    IO.puts("FLAGSHIP: GET /api/help → 401 without a key, the tenant key is described `record`, no-scope key nothing, errors carry a hint, no value leaks")
  else
    IO.puts("FLAGSHIP FAIL: /api/help keyless=\#{help_keyless_code} key=\#{help_code} type=\#{help_type_code} unknown=\#{help_none_code} empty=\#{help_empty_code} hinted=\#{help_error_hinted?} leaks=\#{help_leaks?}")
    IO.puts(String.slice(help_body, 0, 1500))
    System.halt(1)
  end

  # =========================================================================
  # A9 — the FULL AUTH SPINE, emitted by `mix samen.gen.app` with ZERO hand-edits
  # (spec A9 + T10 addenda 1-4). The generated app is the FIRST host to serve the
  # entire framework auth path. This drives the DOMAIN flow (signup -> verify ->
  # invite) end to end over the framework's Identity AND
  # asserts every auth surface is reachable over real HTTP.
  # =========================================================================

  # The invite step dispatches through the fail-honest `Samen.Delivery.AuthMailer`
  # chokepoint. samen_core is compiled as a path dep here, so its compiled-in
  # delivery env is not necessarily `:test` — set it EXPLICITLY (the house
  # convention every auth test follows) so the mailer CAPTURES via
  # `Samen.Delivery.LocalSink` (returning `{:ok, receipt}`) instead of the
  # unconfigured-adapter fail-honest `{:error, :adapter_unconfigured}`.
  Application.put_env(:samen_core, :delivery_env, :test)

  reg_mods = %{
    org: Samen.Scopes.Identity.Org,
    credential: Samen.Scopes.Identity.Credential,
    user: Samen.Scopes.Identity.User,
    membership: Samen.Scopes.Identity.Membership,
    auth_token: Samen.Scopes.Identity.AuthToken,
    repo: #{module}.Repo
  }

  reg_attrs = fn ->
    n = System.unique_integer([:positive])

    %{
      org_name: "Flagship Org \#{n}",
      first_name: "Ada",
      last_name: "Lovelace",
      email: "flagship-\#{n}@example.test",
      password: "correct horse battery staple"
    }
  end

  # --- SIGNUP (A1): creates Org + Credential + User + owner Membership atomically ---
  inviter_attrs = reg_attrs.()

  {:ok, inviter} = Samen.Identity.Register.register(inviter_attrs, reg_mods)

  unless inviter.status == :registered and inviter.membership.role == :owner and
           is_binary(inviter.org.id) and is_binary(inviter.user.id) do
    IO.puts("FLAGSHIP FAIL: signup did not create org/user/owner-membership")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: signup (A1) created org+user+owner-membership atomically")

  # --- Addendum 4: the auth notification actually LANDS (engine wired, not a no-op) ---
  require Ash.Query

  signup_notifications =
    Samen.Scopes.Primitives.Notification
    |> Ash.Query.filter(org_id == ^inviter.org.id)
    |> Ash.Query.filter(recipient_id == ^inviter.user.id)
    |> Ash.Query.filter(event_type == "auth.signup")
    |> Ash.Query.ensure_selected([:id, :event_type, :org_id, :recipient_id])
    |> Ash.read!(authorize?: false)

  if signup_notifications == [] do
    IO.puts("FLAGSHIP FAIL: no auth.signup notification landed — Notifications.Engine is not " <>
              "wired (config :samen_core, Samen.Notifications.Engine) and the A10 fan-out no-op'd")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: Addendum 4 — auth.signup notification LANDED (engine wired, fan-out dispatched)")

  # --- VERIFY (A2): the email-verify token round-trips (single-use) ---
  confirm_mods = %{
    credential: Samen.Scopes.Identity.Credential,
    auth_token: Samen.Scopes.Identity.AuthToken,
    user: Samen.Scopes.Identity.User,
    user_identity: Samen.Scopes.Identity.UserIdentity,
    session: Samen.Scopes.Identity.Session,
    repo: #{module}.Repo
  }

  case Samen.Identity.Confirm.consume(inviter.raw_verify_token, confirm_mods) do
    {:ok, _} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: email-verify token did not round-trip: \#{inspect(other)}")
      System.halt(1)
  end

  # Single-use: a SECOND consume of the SAME token must now fail (proves it was consumed).
  case Samen.Identity.Confirm.consume(inviter.raw_verify_token, confirm_mods) do
    {:error, _} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: verify token was NOT single-use (second consume: \#{inspect(other)})")
      System.halt(1)
  end

  IO.puts("FLAGSHIP: verify (A2) token round-tripped + is single-use")

  # --- INVITE (A5): an invite lands a Membership in the INVITING org ---
  invitee_attrs = reg_attrs.()
  {:ok, invitee} = Samen.Identity.Register.register(invitee_attrs, reg_mods)

  invite_mods = %{
    invitation: Samen.Scopes.Identity.Invitation,
    credential: Samen.Scopes.Identity.Credential,
    user: Samen.Scopes.Identity.User,
    membership: Samen.Scopes.Identity.Membership,
    auth_token: Samen.Scopes.Identity.AuthToken,
    user_identity: Samen.Scopes.Identity.UserIdentity,
    session: Samen.Scopes.Identity.Session,
    repo: #{module}.Repo
  }

  inviter_scope = %Samen.Scope{
    actor: %{
      id: inviter.user.id,
      org_id: inviter.org.id,
      role: :owner,
      verified?: true,
      kind: :tenant,
      plane: :tenant
    }
  }

  {:ok, _invitation, raw_invite_token} =
    Samen.Identity.Invite.create(invite_mods, inviter_scope, %{email: invitee_attrs.email, role: :member})

  memberships_before =
    Samen.Scopes.Identity.Membership
    |> Ash.Query.filter(org_id == ^inviter.org.id)
    |> Ash.count!(authorize?: false)

  # The invited address has an account whose address nobody confirmed: the accept asks for a NEW password (it proves the
  # address through the reset path) and lands the membership with it. (The teammate of the journey is the real form,
  # mail and page; this is the existing-account case over the generated mount.)
  case Samen.Identity.Invite.accept(invite_mods, raw_invite_token) do
    {:error, :password_required} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: an invite accept for an unconfirmed account did not ask for a new password: \#{inspect(other)}")
      System.halt(1)
  end

  case Samen.Identity.Invite.accept(invite_mods, raw_invite_token, password: "a new passphrase for the invitee") do
    {:ok, _joined} -> :ok
    other ->
      IO.puts("FLAGSHIP FAIL: invite accept did not land a membership: \#{inspect(other)}")
      System.halt(1)
  end

  unless Ash.get!(Samen.Scopes.Identity.Credential, invitee.credential.id, authorize?: false).verified_at do
    IO.puts("FLAGSHIP FAIL: invite accept did not prove the invitee's address")
    System.halt(1)
  end

  memberships_after =
    Samen.Scopes.Identity.Membership
    |> Ash.Query.filter(org_id == ^inviter.org.id)
    |> Ash.count!(authorize?: false)

  unless memberships_after == memberships_before + 1 do
    IO.puts("FLAGSHIP FAIL: invite accept did not add a membership to the inviting org " <>
              "(before \#{memberships_before}, after \#{memberships_after})")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: invite (A5) accept for an unconfirmed account asked for a new password, proved the address and landed a membership in the inviting org")

  # --- the rights of a person whose request is over (a workflow's owner, an approver) are read from the stored membership ---
  active = &Samen.Identity.ActiveMember.resolve(&1, &2)

  with {:ok, %{actor: %{role: :owner}}} <- active.(inviter.user.id, inviter.org.id),
       {:error, _} <- active.(inviter.user.id, Ash.UUID.generate()) do
    IO.puts("FLAGSHIP: the app says where its memberships are: the owner's rights are read without a request, and only in their organisation")
  else
    other ->
      IO.puts("FLAGSHIP FAIL: Samen.Identity.ActiveMember does not read the app's memberships: \#{inspect(other)}")
      System.halt(1)
  end

  # --- A8 first-run wizard: OFFERED for the fresh org; plan hook is the HONEST empty state ---
  onboard_mount = Samen.Web.Mount.new(:settings, Samen.Scopes.Identity, #{module}.Repo, labels: %{})

  unless Samen.Web.Onboarding.needed?(onboard_mount, inviter_scope, inviter.org.id) do
    IO.puts("FLAGSHIP FAIL: the A8 onboarding wizard is not offered for a fresh org")
    System.halt(1)
  end

  # INV-4: with NO :plan_labels hook wired (an app generated without `--billing` has no
  # plan source), plan selection is the fail-honest :not_configured empty state — never
  # a fabricated plan list.
  unless Samen.Web.Onboarding.plan_choices(onboard_mount, inviter.org.id) == :not_configured do
    IO.puts("FLAGSHIP FAIL: onboarding plan hook did not render the honest empty state " <>
              "(a plan list was fabricated with no :plan_labels wired)")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: A8 wizard offered + plan hook is the honest :not_configured empty state (INV-4)")

  # --- Addendum 3: the :authn prod gate closes the spoofable ?org= URL-param path ---
  # Built EXACTLY as the generated router's billing mount is (labels: @current_org_labels).
  authn_mount =
    Samen.Web.Mount.new(:billing, Samen.Scopes.Billing, #{module}.Repo,
      labels: %{authn: {:app_env, :#{otp_app}, :auth_required?}}
    )

  arbitrary_org = Ecto.UUID.generate()

  # Positive control (dev/test default: auth_required? false) — the query param resolves.
  Application.put_env(:#{otp_app}, :auth_required?, false)

  unless Samen.Web.CurrentOrg.resolve(authn_mount, %{"org" => arbitrary_org}, %{}) == arbitrary_org do
    IO.puts("FLAGSHIP FAIL: with auth off, the ?org= param did not resolve (control broken)")
    System.halt(1)
  end

  # The FIX (prod: auth_required? true) — an UNAUTHENTICATED request can NOT resolve an
  # arbitrary org via ?org=; the spoofable path is closed (nil, not the arbitrary org).
  Application.put_env(:#{otp_app}, :auth_required?, true)
  spoofed = Samen.Web.CurrentOrg.resolve(authn_mount, %{"org" => arbitrary_org}, %{})
  Application.put_env(:#{otp_app}, :auth_required?, false)

  if spoofed == arbitrary_org do
    IO.puts("FLAGSHIP FAIL: Addendum 3 — with auth_required? TRUE an unauthenticated ?org= " <>
              "STILL resolved an arbitrary org (\#{inspect(spoofed)}) — the prod gate is a TAUTOLOGY")
    System.halt(1)
  end

  IO.puts("FLAGSHIP: Addendum 3 — :authn prod gate closes the spoofable ?org= URL-param path")

  # --- Every auth surface is reachable over real HTTP (zero hand-edits) ---
  check.("/signup", "Create your account")
  check.("/login", nil)
  check.("/onboarding?org=#{org}", nil)
  check.("/onboarding?org=\#{inviter.org.id}&user=\#{inviter.user.id}", nil)
  # Settings/Security (mounted via --modules settings, spine_totp on) + the 2FA-enroll
  # route that had NO HTTP mount before Addendum 2 (2FA was unreachable in prod).
  check.("/settings/security?org=\#{inviter.org.id}&user=\#{inviter.user.id}", nil)

  # The members page, and the change-password page (`spine_sessions`), which requires a signed-in person.
  check.("/settings/members?org=\#{inviter.org.id}&user=\#{inviter.user.id}", nil)
  check.("/settings/privacy?org=\#{inviter.org.id}&user=\#{inviter.user.id}", nil)
  refuses.("/settings/security/password", "the change-password page must only serve a signed-in person")

  # B-SEC / S3 (luminary pre-merge BLOCKER) — the 2FA-ENROLL route is MOUNTED (Addendum 2: it
  # had no HTTP mount at all before), but it is now AUTHENTICATED: it rides its own
  # `live_session` carrying `{Samen.Web.Auth, :ensure_authenticated}`. An UNAUTHENTICATED
  # `?credential_id=<victim>` used to render the enrollment page and let the caller disable 2FA
  # / re-enroll an attacker-controlled secret / regenerate recovery codes on ANY credential.
  # A 404 here would mean the route vanished; a 200 would mean the hole is back. The honest
  # answer is 302 → /login, asserted directly.
  refuses.(
    "/settings/security/2fa?credential_id=\#{inviter.credential.id}",
    "the 2FA-enroll surface must never act on a client-named credential"
  )

  IO.puts("FLAGSHIP: auth spine reachable over HTTP — /signup /login /onboarding " <>
            "/settings/security (Addendum 2: 2FA-enroll route live, B-SEC: and authenticated)")

  IO.puts("FLAGSHIP: ALL ROUTES 200")
  """

  boot_path = Path.join(app_dir, "_flagship_boot_probe.exs")
  File.write!(boot_path, boot_script)

  {boot_out, boot_code} =
    System.cmd("mix", ["run", "--no-start", "_flagship_boot_probe.exs"],
      cd: app_dir,
      env: [{"MIX_ENV", "test"}],
      stderr_to_stdout: true
    )

  IO.puts("\nboot+seed exit: #{boot_code}  (MUST be 0 — seeded + /healthz + framework routes 200)")
  IO.puts(boot_out |> String.split("\n") |> Enum.filter(&(&1 =~ "FLAGSHIP")) |> Enum.join("\n"))

  if boot_code != 0 or not String.contains?(boot_out, "FLAGSHIP: ALL ROUTES 200") do
    IO.puts(boot_out)
    halt.(1, "FAIL: the generated app did not seed + boot + serve every mounted route.")
  end

  File.rm(boot_path)

  end

  if phase?.(:journey) do
  # --- 1b. THE SIGNED-IN JOURNEY: a second boot, the tenant-auth gate ARMED, real HTTP, one cookie jar per person.
  # The script and its frontier file are copied into the generated app and run there (`mix run --no-start`). The
  # journey's own overrides (endpoint server/port, repo pool, key directory, the gate) are printed by the script itself;
  # it refuses to run with a mail-delivery override. Fail-CLOSED: a journey that cannot start, exits non-zero or ends
  # without its verdict line fails this probe (`JOURNEY_LIB_ONLY` and `JOURNEY_FRONTIER` are scrubbed so neither can
  # turn the run into a no-op or point it at another frontier; `JOURNEY_STRICT=1` passes through on purpose).
  journey_script = Path.join(app_dir, "gen_app_journey.exs")
  File.cp!(Path.join(samen_core_root, "priv/gen_app_journey.exs"), journey_script)

  frontier_src = Path.join(samen_core_root, "priv/gen_journey_frontier.exs")
  if File.exists?(frontier_src), do: File.cp!(frontier_src, Path.join(app_dir, "gen_journey_frontier.exs"))

  run_journey = fn ->
    System.cmd("mix", ["run", "--no-start", "gen_app_journey.exs"],
      cd: app_dir,
      env: [
        {"MIX_ENV", "test"},
        {"JOURNEY_APP", to_string(otp_app)},
        {"JOURNEY_MODULE", module},
        {"JOURNEY_PORT", Integer.to_string(http_port + 2000)},
        {"JOURNEY_KMS_DIR", app_keys},
        {"JOURNEY_RECORD_TABLE", spec.resource_table},
        {"JOURNEY_RECORD_ABBREV", to_string(spec.abbrev)},
        {"JOURNEY_LIB_ONLY", nil},
        {"JOURNEY_FRONTIER", nil}
      ],
      stderr_to_stdout: true
    )
  end

  show_journey = fn out ->
    out |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/^(JOURNEY|    )/)) |> Enum.join("\n") |> IO.puts()
  end

  {journey_out, journey_code} = run_journey.()
  IO.puts("\njourney exit: #{journey_code}  (MUST be 0 — every step passes; with a frontier file, each frontier fails as declared)")
  show_journey.(journey_out)

  journey_ok? = journey_out =~ ~r/^JOURNEY: (OK \(the frontier is honoured\)|ALL STEPS PASS)$/m

  if journey_code != 0 or not journey_ok? do
    IO.puts(journey_out)
    halt.(1, "FAIL: the signed-in journey did not pass (exit #{journey_code}, verdict line present: #{journey_ok?}).")
  end

  # The one in-probe flip: with the generated router's `samen_auth_routes(...)` line removed the sign-in pages are
  # gone, so the journey must turn red at its FIRST step (t0 follows the redirect to /login and needs the page).
  # A journey that stayed green here would be a tautology. (A flip of the tenant gate itself is not possible from the
  # app's source: the framework mounts carry it, which is the point.) Restored byte-exact.
  router_path = Path.join(app_dir, "lib/#{otp_app}_web/router.ex")
  router_pristine = File.read!(router_path)
  auth_anchor =
    "    samen_auth_routes(\n      namespace: Samen.Scopes.Identity,\n      repo: #{module}.Repo,\n" <>
      "      labels: %{tenant_landing: \"/home\"}\n    )\n"

  unless String.contains?(router_pristine, auth_anchor) do
    halt.(1, "FAIL (journey flip): could not find the samen_auth_routes line to remove in #{router_path}.")
  end

  File.write!(router_path, String.replace(router_pristine, auth_anchor, "", global: false))
  {flip_out, flip_code} = run_journey.()
  File.write!(router_path, router_pristine)

  if File.read!(router_path) != router_pristine do
    halt.(1, "FAIL (journey flip): the router revert was not byte-exact.")
  end

  IO.puts("journey flip — removed samen_auth_routes from the router:")
  IO.puts("  journey exit: #{flip_code}  (MUST be non-zero, failing at t0)")

  if flip_code == 0 do
    IO.puts(flip_out)
    halt.(1, "FAIL: the journey STILL PASSED with the sign-in routes removed — it is a TAUTOLOGY.")
  end

  unless flip_out =~ "JOURNEY VIOLATION: step t0 failed" do
    IO.puts(flip_out)
    halt.(1, "FAIL: the journey failed with the sign-in routes removed but NOT at step t0 (wrong flip).")
  end

  IO.puts("FLAGSHIP: journey flip CONFIRMED — sign-in routes removed, the journey failed at t0; router restored byte-exact.")

  # --- 1c. ONE KEY DIRECTORY PER DATABASE: the same database with an EMPTY key directory refuses a sign-up ----------
  # The database now holds credentials (the seed, the journey). A key directory that lacks the blind-index key is the
  # state after a lost or unrestored directory: a sign-up is refused with `key_missing` and nothing is created, and
  # no key is written. The control: the real directory (the one the data was written with) computes a blind index.
  empty_keys = Path.join(scratch_parent, "empty_keys")
  File.rm_rf!(empty_keys)
  File.mkdir_p!(empty_keys)

  empty_script = """
  Application.put_env(:samen_core, :kms_key_dir, #{inspect(empty_keys)})
  Application.put_env(:samen_core, :delivery_env, :test)
  Application.put_env(:#{otp_app}, :start_repo?, true)

  repo_cfg = Application.get_env(:#{otp_app}, #{module}.Repo) |> Keyword.put(:pool, DBConnection.ConnectionPool)
  Application.put_env(:#{otp_app}, #{module}.Repo, repo_cfg)

  {:ok, _} = Application.ensure_all_started(:#{otp_app})

  mods = %{
    org: Samen.Scopes.Identity.Org,
    credential: Samen.Scopes.Identity.Credential,
    user: Samen.Scopes.Identity.User,
    membership: Samen.Scopes.Identity.Membership,
    auth_token: Samen.Scopes.Identity.AuthToken,
    repo: #{module}.Repo
  }

  counts = fn ->
    for r <- [mods.org, mods.credential, mods.user, mods.membership, mods.auth_token], do: Ash.count!(r, authorize?: false)
  end

  before = counts.()

  unless Enum.at(before, 1) > 0 do
    IO.puts("EMPTYKEYS-FAIL the database holds no credential: the proof would be vacuous")
    System.halt(1)
  end

  attrs = %{
    org_name: "Empty Keys Org",
    first_name: "Ada",
    last_name: "Lovelace",
    email: "empty-keys@example.test",
    password: "correct horse battery staple"
  }

  result = Samen.Identity.Register.register(attrs, mods)

  case result do
    {:error, :key_missing} -> :ok
    other -> IO.puts("EMPTYKEYS-FAIL the sign-up answered " <> inspect(other, limit: 3)); System.halt(1)
  end

  if counts.() != before do
    IO.puts("EMPTYKEYS-FAIL the refused sign-up changed the row counts")
    System.halt(1)
  end

  if File.exists?(Path.join([#{inspect(empty_keys)}, "subjects", "sys:bidx.dek"])) do
    IO.puts("EMPTYKEYS-FAIL a blind-index key was written into the empty directory")
    System.halt(1)
  end

  Application.put_env(:samen_core, :kms_key_dir, #{inspect(app_keys)})

  case Samen.Auth.BlindIndex.compute("empty-keys@example.test") do
    {:ok, _} -> IO.puts("EMPTYKEYS-OK sign-up refused with key_missing, nothing created, no key written; the real directory still computes")
    other -> IO.puts("EMPTYKEYS-FAIL control: " <> inspect(other, limit: 3)); System.halt(1)
  end
  """

  empty_path = Path.join(app_dir, "_flagship_empty_keys_probe.exs")
  File.write!(empty_path, empty_script)

  {out_k, code_k} =
    System.cmd("mix", ["run", "--no-start", "_flagship_empty_keys_probe.exs"], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)

  File.rm(empty_path)

  if code_k != 0 or not (out_k =~ "EMPTYKEYS-OK") do
    IO.puts(out_k)
    halt.(1, "FAIL (empty key directory): a sign-up over the generated app's database with an empty key directory was not refused cleanly.")
  end

  IO.puts("FLAGSHIP: empty key directory — a sign-up is refused with key_missing, nothing is created, no key is written")

  end

  if phase?.(:dev) do
  # --- 1d. AN ACCOUNT WITHOUT MAIL, in development: the literal `mix setup` -------------------------------------------
  # The generated `mix setup` creates and migrates the development database and creates the demo account. Here the
  # literal command runs (`System.cmd`) in the development environment against the app's OWN scratch development
  # database (a name made unique for this run that `Samen.TestDb` accepts; the scratch copy of `config/dev.exs` points
  # at it; created by `mix setup` itself, dropped by this probe on every exit path). The email and password are read
  # from its output and used to sign in over real HTTP (the dev server, POST /login, a signed-in page, no code step). A
  # second `mix setup` says the account exists and prints no password. Then the generated tasks themselves run:
  # `account.create` (generated password; a password on standard input; a taken address refused with exit code 1) and
  # `account.password` (generated; unknown address refused). The journey ran before this block, so its sign-up and row
  # counts never see these accounts.
  dev_db = "#{otp_app}_test_scratch_flagdev_#{System.unique_integer([:positive])}"
  dev_exs = Path.join(app_dir, "config/dev.exs")
  dev_exs_pristine = File.read!(dev_exs)
  dev_exs_scratch = String.replace(dev_exs_pristine, ~s|database: "#{otp_app}_dev"|, ~s|database: "#{dev_db}"|)

  if dev_exs_scratch == dev_exs_pristine do
    halt.(1, "FAIL (mix setup): config/dev.exs of the generated app names no database `#{otp_app}_dev` to point at the scratch one.")
  end

  File.write!(dev_exs, dev_exs_scratch)

  dev_db_path = Path.join(app_dir, "_flagship_dev_db.exs")

  File.write!(dev_db_path, """
  db = #{inspect(dev_db)}
  cfg = Keyword.put(#{module}.Repo.config(), :database, db)

  case System.get_env("FLAGSHIP_DEV_DB_ACTION", "drop") do
    "drop" ->
      :ok = Samen.TestDb.drop!(cfg)
      IO.puts("FLAGDEV-DB dropped: " <> db)

    # Databases a probe run that was killed left behind. ONLY names this probe generates for this generated app
    # (`<app>_test_scratch_flagdev_<digits>`, anchored); one another run is using is refused by `Samen.TestDb.drop!/1`
    # without ending any session, and the line says it was left.
    "sweep" ->
      {:ok, _} = Application.ensure_all_started(:postgrex)

      maintenance =
        cfg
        |> Keyword.take([:hostname, :port, :username, :password, :socket_dir, :socket, :ssl])
        |> Keyword.put(:database, Keyword.get(cfg, :maintenance_database, "postgres"))

      {:ok, conn} = Postgrex.start_link(maintenance)
      pattern = "^#{otp_app}_test_scratch_flagdev_[0-9]+$"
      %{rows: rows} = Postgrex.query!(conn, "SELECT datname FROM pg_database WHERE datname ~ $1 AND datname <> $2", [pattern, db])

      for [name] <- rows do
        try do
          :ok = Samen.TestDb.drop!(Keyword.put(cfg, :database, name))
          IO.puts("FLAGDEV-DB swept: " <> name)
        rescue
          e in RuntimeError -> IO.puts("FLAGDEV-DB left, not dropped: " <> name <> " (" <> (e.message |> String.split("\\n") |> hd()) <> ")")
        end
      end
  end
  """)

  {sweep_out, sweep_code} =
    System.cmd("mix", ["run", "--no-start", "_flagship_dev_db.exs"],
      cd: app_dir,
      env: [{"MIX_ENV", "test"}, {"FLAGSHIP_DEV_DB_ACTION", "sweep"}],
      stderr_to_stdout: true
    )

  if sweep_code != 0 do
    IO.puts(sweep_out)
    halt.(1, "FAIL (mix setup): the sweep of this probe's own leftover development databases failed.")
  end

  sweep_out |> String.split("\n") |> Enum.filter(&(&1 =~ "FLAGDEV-DB")) |> Enum.each(&IO.puts("FLAGSHIP: " <> &1))

  :persistent_term.put({:flagship_probe, :drop_dev_db}, fn ->
    System.cmd("mix", ["run", "--no-start", "_flagship_dev_db.exs"], cd: app_dir, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)
  end)

  dev_env = [{"MIX_ENV", "dev"}]
  {setup_out, setup_code} = System.cmd("mix", ["setup"], cd: app_dir, env: dev_env, stderr_to_stdout: true)

  line_value = fn out, prefix ->
    for l <- String.split(out, "\n"), String.starts_with?(l, prefix), do: String.replace_prefix(l, prefix, "") |> String.trim()
  end

  demo_email = line_value.(setup_out, "email: ")
  demo_password = line_value.(setup_out, "password: ")

  if setup_code != 0 or demo_email != ["demo@example.com"] or length(demo_password) != 1 or String.length(hd(demo_password)) < 20 do
    show.(setup_out, [])
    halt.(1, "FAIL (mix setup): `mix setup` did not print the demo account's email and one generated password.")
  end

  [demo_password] = demo_password
  IO.puts("FLAGSHIP: `mix setup` (dev) printed: email: demo@example.com / password: <printed> (#{String.length(demo_password)} characters)")

  signin_script = """
  Mix.ensure_application!(:inets)
  {:ok, _} = Application.ensure_all_started(:inets)
  Application.put_env(:#{otp_app}, :auth_required?, true)
  {:ok, _} = Application.ensure_all_started(:#{otp_app})

  base = "http://127.0.0.1:#{http_port}"
  fail = fn why -> IO.puts("DEVSIGNIN-FAIL " <> why); System.halt(1) end

  cookies = fn headers ->
    for {k, v} <- headers, to_string(k) == "set-cookie", do: v |> to_string() |> String.split(";") |> hd()
  end

  {:ok, {{_, 200, _}, h1, page}} = :httpc.request(:get, {String.to_charlist(base <> "/login"), []}, [], body_format: :binary)
  [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, page) || fail.("no csrf token on /login")
  cookie1 = cookies.(h1) |> Enum.join("; ")

  body =
    URI.encode_query(%{
      "_csrf_token" => csrf,
      "login[email]" => System.fetch_env!("DEMO_EMAIL"),
      "login[password]" => System.fetch_env!("DEMO_PASSWORD")
    })

  {:ok, {{_, status, _}, h2, _}} =
    :httpc.request(
      :post,
      {String.to_charlist(base <> "/login"), [{~c"cookie", String.to_charlist(cookie1)}], ~c"application/x-www-form-urlencoded", body},
      [autoredirect: false],
      body_format: :binary
    )

  location = for {k, v} <- h2, to_string(k) == "location", do: to_string(v)
  if status != 302 or location != ["/home"], do: fail.("POST /login answered " <> inspect({status, location}) <> " (no code step is expected)")
  cookie2 = (cookies.(h2) ++ [cookie1]) |> Enum.join("; ")

  {:ok, {{_, home_status, _}, _, home}} =
    :httpc.request(:get, {String.to_charlist(base <> "/home"), [{~c"cookie", String.to_charlist(cookie2)}]}, [autoredirect: false], body_format: :binary)

  if home_status != 200 or not String.contains?(home, "Demo Company"), do: fail.("GET /home answered " <> inspect(home_status))
  IO.puts("DEVSIGNIN-OK POST /login -> 302 /home, GET /home -> 200 naming the organisation, no code step")
  """

  signin_path = Path.join(app_dir, "_flagship_dev_signin.exs")
  File.write!(signin_path, signin_script)

  {signin_out, signin_code} =
    System.cmd("mix", ["run", "--no-start", "_flagship_dev_signin.exs"],
      cd: app_dir,
      env: dev_env ++ [{"DEMO_EMAIL", "demo@example.com"}, {"DEMO_PASSWORD", demo_password}],
      stderr_to_stdout: true
    )

  File.rm(signin_path)

  if signin_code != 0 or not (signin_out =~ "DEVSIGNIN-OK") do
    show.(signin_out, [demo_password])
    halt.(1, "FAIL (mix setup): the demo account printed by `mix setup` did not sign in over HTTP.")
  end

  IO.puts("FLAGSHIP: " <> (signin_out |> String.split("\n") |> Enum.find(&(&1 =~ "DEVSIGNIN-OK"))))

  {setup2_out, setup2_code} = System.cmd("mix", ["setup"], cd: app_dir, env: dev_env, stderr_to_stdout: true)

  if setup2_code != 0 or not (setup2_out =~ "demo@example.com exists") or line_value.(setup2_out, "password: ") != [] do
    show.(setup2_out, [demo_password])
    halt.(1, "FAIL (mix setup): a second `mix setup` did not say the demo account exists without printing a password.")
  end

  IO.puts("FLAGSHIP: a second `mix setup` says the demo account exists and prints no password")

  # the generated tasks themselves (the task files, `Mix.Task.run("app.config")`, the exit codes), in development
  task = fn args, stdin ->
    cmd = ["mix", "#{otp_app}." <> args] |> Enum.join(" ")
    full = if stdin, do: "printf '%s\\n' '#{stdin}' | #{cmd}", else: cmd
    System.cmd("sh", ["-c", full], cd: app_dir, env: dev_env, stderr_to_stdout: true)
  end

  {c1_out, c1_code} = task.("account.create made@example.test --org 'Task Co'", nil)
  [made_password] = line_value.(c1_out, "password: ")

  if c1_code != 0 or length(line_value.(c1_out, "email: ")) != 1 do
    show.(c1_out, [made_password])
    halt.(1, "FAIL (account.create): the generated task did not create an account with a generated password.")
  end

  {c2_out, c2_code} = task.("account.create stdin-made@example.test --password-stdin", "a password from standard input")

  if c2_code != 0 or c2_out =~ "a password from standard input" do
    show.(c2_out, ["a password from standard input"])
    halt.(1, "FAIL (account.create): the stdin form failed or printed the password.")
  end

  {c3_out, c3_code} = task.("account.create made@example.test", nil)

  if c3_code != 1 or not (c3_out =~ "already has an account") do
    show.(c3_out, [made_password])
    halt.(1, "FAIL (account.create): a taken address was not refused with exit code 1.")
  end

  {p1_out, p1_code} = task.("account.password made@example.test", nil)
  [new_password] = line_value.(p1_out, "password: ")

  if p1_code != 0 or new_password == made_password or not (p1_out =~ "every session of the account was signed out") do
    show.(p1_out, [new_password, made_password])
    halt.(1, "FAIL (account.password): the generated task did not set a new password.")
  end

  {p2_out, p2_code} = task.("account.password nobody@example.test", nil)

  if p2_code != 1 or not (p2_out =~ "no account has that address") do
    show.(p2_out, [])
    halt.(1, "FAIL (account.password): an unknown address was not refused with exit code 1.")
  end

  IO.puts("FLAGSHIP: account.create (generated, stdin, taken address -> exit 1) and account.password (generated, unknown address -> exit 1) ran as the generated tasks")

  # the operator bootstrap: the literal command, a second run, and an address that already has an account (its output is
  # printed here with the password replaced)
  echo = fn label, out, secrets ->
    shown = Enum.reduce(secrets, out, fn secret, acc -> String.replace(acc, secret, "<password>") end)
    IO.puts("FLAGSHIP: $ mix #{otp_app}.#{label}\n" <> (shown |> String.trim() |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))))
  end

  {op1_out, op1_code} = task.("operator.create operator-made@example.test", nil)
  [op_password] = line_value.(op1_out, "password: ")

  if op1_code != 0 or not (op1_out =~ "operator account created") or op1_out =~ "/invite/" do
    show.(op1_out, [op_password])
    halt.(1, "FAIL (operator.create): the generated task did not make an operator account with a generated password.")
  end

  echo.("operator.create operator-made@example.test", op1_out, [op_password])

  {op2_out, op2_code} = task.("operator.create operator-made@example.test", nil)

  if op2_code != 0 or not (op2_out =~ "already an operator") or line_value.(op2_out, "password: ") != [] do
    show.(op2_out, [op_password])
    halt.(1, "FAIL (operator.create): a second run did not say the address is already an operator without printing a password.")
  end

  echo.("operator.create operator-made@example.test (second run)", op2_out, [op_password])

  {op3_out, op3_code} = task.("operator.create made@example.test", nil)

  if op3_code != 0 or not (op3_out =~ "added to the operator organisation") or line_value.(op3_out, "password: ") != [] do
    show.(op3_out, [new_password])
    halt.(1, "FAIL (operator.create): an address that already has an account was not added without a password.")
  end

  echo.("operator.create made@example.test (an address that already has an account)", op3_out, [new_password])
  # the key store commands (generated; read-only report, and the exact-count consent), in development
  {kr_out, kr_code} = task.("kms.report", nil)

  # the first account made the first key and bound the database to its key store
  {kbd_out, kbd_code} = task.("kms.bind --count 1", nil)

  if kr_code != 0 or not (kr_out =~ ~r/key store binding: bound to this key store \([0-9a-f]{8}\)/) or kbd_code != 0 or not (kbd_out =~ "already bound to this key store") do
    show.(kr_out <> kbd_out, [])
    halt.(1, "FAIL (kms.bind): after the first account the report did not say the database is bound, or `kms.bind` did not say it is already bound.")
  end

  if kr_code != 0 or not (kr_out =~ "key store: healthy") or not (kr_out =~ "subject keys recorded lost: 0") do
    show.(kr_out, [])
    halt.(1, "FAIL (kms.report): the generated task did not report a healthy key store with nothing recorded lost.")
  end

  {ka_out, ka_code} = task.("kms.accept_lost_keys", nil)

  [empty_digest] =
    case Regex.run(~r/--count 0 --set ([0-9a-f]{12})/, ka_out, capture: :all_but_first) do
      nil -> show.(ka_out, []); halt.(1, "FAIL (kms.accept_lost_keys): without --count and --set the task did not refuse with exit code 1, the computed number, the digest and the exact command.")
      found -> found
    end

  if ka_code != 1 or not (ka_out =~ "nothing was changed") do
    show.(ka_out, [])
    halt.(1, "FAIL (kms.accept_lost_keys): without --count and --set the task did not refuse with exit code 1 and nothing changed.")
  end

  {ka1_out, ka1_code} = task.("kms.accept_lost_keys --count 0 --set 000000000000", nil)

  if ka1_code != 1 or not (ka1_out =~ "nothing was changed") do
    show.(ka1_out, [])
    halt.(1, "FAIL (kms.accept_lost_keys): a count with another set was not refused with exit code 1.")
  end

  {ka0_out, ka0_code} = task.("kms.accept_lost_keys --count 0 --set #{empty_digest}", nil)

  if ka0_code != 0 or not (ka0_out =~ "nothing to do") do
    show.(ka0_out, [])
    halt.(1, "FAIL (kms.accept_lost_keys): `--count 0 --set <digest>` with nothing lost did not say there was nothing to do.")
  end

  {kr1_out, kr1_code} = task.("kms.reshred --count 5 --set #{empty_digest}", nil)

  if kr1_code != 1 or not (kr1_out =~ "nothing was changed") do
    show.(kr1_out, [])
    halt.(1, "FAIL (kms.reshred): a count that is not the computed number was not refused with exit code 1.")
  end

  {kar_out, kar_code} = task.("kms.after_restore --no-other-source --reason 'nothing was lost'", nil)
  {kar0_out, kar0_code} = task.("kms.after_restore --count 0 --set #{empty_digest} --no-other-source --reason 'nothing was lost'", nil)

  if kar_code != 1 or not (kar_out =~ "--count 0 --set #{empty_digest} --no-other-source --reason 'nothing was lost'") or kar0_code != 0 or
       not (kar0_out =~ "nothing to do") do
    show.(kar_out <> kar0_out, [])
    halt.(1, "FAIL (kms.after_restore): the generated task did not print the exact line, or that line did not say there was nothing to do.")
  end

  IO.puts("FLAGSHIP: kms.report (healthy, none recorded lost), kms.accept_lost_keys (no count and set -> exit 1 with the exact command; another set -> exit 1; --count 0 --set <digest> -> nothing to do) and kms.reshred (wrong count -> exit 1) ran as the generated tasks")

  # A deployment that sends no mail adds a person with `member.add`: the literal command, into the operator organisation
  # (the id the generated config names), for a new address, an address that already has an account, an active member and
  # the refusals.
  [_, config_org_id] =
    Regex.run(~r/:operator_org_id, "([^"]+)"/, File.read!(Path.join(app_dir, "config/config.exs"))) ||
      halt.(1, "FAIL (member.add): no operator_org_id in the generated config/config.exs.")

  {m1_out, m1_code} = task.("member.add member-new@example.test --org #{config_org_id} --role member", nil)
  [m1_password] = line_value.(m1_out, "password: ")

  if m1_code != 0 or not (m1_out =~ "account created") or m1_out =~ "/invite/" do
    show.(m1_out, [m1_password])
    halt.(1, "FAIL (member.add): the generated task did not make an account with a generated password.")
  end

  echo.("member.add member-new@example.test --org <org> --role member", m1_out, [m1_password])

  {m2_out, m2_code} = task.("member.add stdin-made@example.test --org #{config_org_id} --role viewer", nil)

  if m2_code != 0 or not (m2_out =~ "was added to organisation") or line_value.(m2_out, "password: ") != [] do
    show.(m2_out, [])
    halt.(1, "FAIL (member.add): an address that already has an account was not added without a password.")
  end

  echo.("member.add stdin-made@example.test --org <org> --role viewer (an address that already has an account)", m2_out, [])

  {m3_out, m3_code} = task.("member.add stdin-made@example.test --org #{config_org_id} --role admin", nil)

  if m3_code != 0 or not (m3_out =~ "already a member") do
    show.(m3_out, [])
    halt.(1, "FAIL (member.add): an active member was not told so with exit code 0.")
  end

  {m4_out, m4_code} = task.("member.add member-new@example.test --org #{config_org_id}", nil)

  if m4_code != 1 or not (m4_out =~ "--role") do
    show.(m4_out, [m1_password])
    halt.(1, "FAIL (member.add): a missing role was not refused with exit code 1.")
  end

  IO.puts("FLAGSHIP: member.add (new address, an address that already has an account, an active member, a missing role -> exit 1) ran as the generated task")

  {dd_out, dd_code} = :persistent_term.get({:flagship_probe, :drop_dev_db}).()

  if dd_code != 0 or not (dd_out =~ "FLAGDEV-DB dropped") do
    show.(dd_out, [])
    halt.(1, "FAIL (mix setup): could not drop the development scratch database.")
  end

  :persistent_term.erase({:flagship_probe, :drop_dev_db})
  File.rm(dev_db_path)
  File.write!(dev_exs, dev_exs_pristine)

  end

  if phase?.(:prod) do
  # --- 2b. PRODUCTION build (MIX_ENV=prod) of the same generated web app, no --deploy ---------------
  # A production build takes its endpoint secret from the environment (`SECRET_KEY_BASE`) and refuses
  # to start without one. Exercised on the real generated app, compiled and run in :prod:
  #   (a) no SECRET_KEY_BASE      -> `config/runtime.exs` stops the run, naming the variable;
  #   (b) a short value, and the app's local dev value -> the boot guard stops the application start;
  #   (c) a real 64+ byte value and a prepared key directory -> the app starts (the repo reached through
  #       PG* variables), serves /healthz, issues a session cookie that decrypts under the environment
  #       value and does NOT decrypt under the local dev value.
  # A production build also keeps its master key in a directory you configure (`SAMEN_KMS_KEY_DIR`):
  #   (d) no directory configured        -> the application does not start, naming the variable;
  #   (e) a temporary path               -> not started, naming temporary storage, nothing created there;
  #   (f) a prepared project-local 0700 directory + `MIX_ENV=prod mix samen.kms.create_master_key --dir`
  #       -> the app starts (case c) and computing a blind index writes `subjects/sys:bidx.dek` in THAT directory;
  #   (h) a second create is refused and the key is byte-identical;
  #   (g) `master.key` deleted -> the next start is refused naming the restore, `master.key` stays absent, a
  #       create is refused (the directory still holds wrapped keys); the key is then restored byte-exact.
  # Every case here runs under `mix run` with MIX_ENV=prod (a Mix-run production build, so the registered blind-index
  # columns are found through the app's own `:ash_domains`), against a database this probe creates, migrates and drops
  # for the phase: a deployment has one key directory per database, and a fresh directory needs a database with no
  # blind-index value. A release resolves its domains from `config :samen_core, :host_domains`; that path is covered by
  # a test in samen_web, not by this run.
  # NOT exercised by this app: a hosting platform, a mounted volume or an ephemeral container mount (the mount-table
  # rule is proven by unit fixtures, not by this run), real KMS. The `--deploy` layer and a release build are phase 2c
  # below (a separate generated --deploy app built with `MIX_ENV=prod mix release`).
  dev_exs = File.read!(Path.join(app_dir, "config/dev.exs"))
  [_, local_secret] = Regex.run(~r/secret_key_base: "([^"]+)"/, dev_exs) || halt.(1, "FAIL (prod): no local secret_key_base in the generated config/dev.exs.")

  halt_unless_local_only = fn ->
    for f <- ["config/config.exs", "config/prod.exs"] do
      if File.read!(Path.join(app_dir, f)) =~ local_secret,
        do: halt.(1, "FAIL (prod): the generated #{f} carries the local endpoint secret.")
    end
  end

  halt_unless_local_only.()

  # The production phase runs against its OWN database, created and migrated here and dropped afterwards (named from
  # the generated app; an existing database is never used): a deployment has one key directory per database, and the
  # phase starts a fresh directory, so it needs a database that holds no blind-index value. The generated app's
  # test database (with the seed and the journey) is not touched by it.
  prod_db = "#{otp_app}_test_scratch_flagprod_#{System.unique_integer([:positive])}"
  prod_db_path = Path.join(app_dir, "_flagship_prod_db.exs")

  File.write!(prod_db_path, """
  alias #{module}.Repo

  db = System.fetch_env!("FLAGSHIP_PROD_DB")
  cfg = Keyword.put(Repo.config(), :database, db)

  case System.fetch_env!("FLAGSHIP_PROD_DB_ACTION") do
    "create" ->
      # A name made unique for this run (a scratch name `Samen.TestDb` accepts): nothing else is ever called by it.
      :ok = Samen.TestDb.reset!(cfg)
      Application.put_env(:#{otp_app}, Repo, Keyword.put(Application.get_env(:#{otp_app}, Repo), :database, db))
      Application.put_env(:samen_core, :kms_key_dir, System.fetch_env!("FLAGSHIP_PROD_MIGRATE_KEYS"))
      {:ok, _} = Repo.start_link()
      Ecto.Migrator.run(Repo, :up, all: true)
      IO.puts("FLAGPROD-DB created and migrated: " <> db)

    "drop" ->
      :ok = Samen.TestDb.drop!(cfg)
      IO.puts("FLAGPROD-DB dropped: " <> db)

    # Databases a probe run that was killed left behind. ONLY names this probe generates for this generated app
    # (`<app>_test_scratch_flagprod_<digits>`, the pattern below is anchored); one that another run is using is in
    # use, `Samen.TestDb.drop!/1` refuses it without ending any session, and the line says it was left.
    "sweep" ->
      {:ok, _} = Application.ensure_all_started(:postgrex)
      maintenance =
        cfg
        |> Keyword.take([:hostname, :port, :username, :password, :socket_dir, :socket, :ssl])
        |> Keyword.put(:database, Keyword.get(cfg, :maintenance_database, "postgres"))

      {:ok, conn} = Postgrex.start_link(maintenance)
      pattern = "^#{otp_app}_test_scratch_flagprod_[0-9]+$"
      %{rows: rows} = Postgrex.query!(conn, "SELECT datname FROM pg_database WHERE datname ~ $1 AND datname <> $2", [pattern, db])

      for [name] <- rows do
        try do
          :ok = Samen.TestDb.drop!(Keyword.put(cfg, :database, name))
          IO.puts("FLAGPROD-DB swept: " <> name)
        rescue
          e in RuntimeError -> IO.puts("FLAGPROD-DB left, not dropped: " <> name <> " (" <> (e.message |> String.split("\n") |> hd()) <> ")")
        end
      end
  end
  """)

  prod_db_run = fn action ->
    System.cmd("mix", ["run", "--no-start", "_flagship_prod_db.exs"],
      cd: app_dir,
      env: [
        {"MIX_ENV", "test"},
        {"FLAGSHIP_PROD_DB", prod_db},
        {"FLAGSHIP_PROD_DB_ACTION", action},
        {"FLAGSHIP_PROD_MIGRATE_KEYS", Path.join(scratch_parent, "migrate_keys")}
      ],
      stderr_to_stdout: true
    )
  end

  :persistent_term.put({:flagship_probe, :drop_prod_db}, fn ->
    if File.exists?(prod_db_path), do: prod_db_run.("drop"), else: :ok
  end)

  {out_sw, code_sw} = prod_db_run.("sweep")

  if code_sw != 0 do
    IO.puts(out_sw)
    halt.(1, "FAIL (prod): the sweep of this probe's own leftover production-phase databases failed.")
  end

  out_sw |> String.split("\n") |> Enum.filter(&(&1 =~ "FLAGPROD-DB")) |> Enum.each(&IO.puts("FLAGSHIP: " <> &1))

  {out_db, code_db} = prod_db_run.("create")

  if code_db != 0 or not (out_db =~ "FLAGPROD-DB created and migrated") do
    IO.puts(out_db)
    halt.(1, "FAIL (prod): could not create and migrate the production phase's own database.")
  end

  prod_env = fn extra ->
    base = [
      {"MIX_ENV", "prod"},
      {"PGDATABASE", prod_db},
      {"SECRET_KEY_BASE", nil},
      {"SAMEN_KMS_KEY_DIR", nil},
      # the public host and the two mail settings every production start needs
      {"PHX_HOST", "probe.example.test"},
      {"POSTMARK_SERVER_TOKEN", "probe-postmark-token"},
      {"MAIL_FROM", "no-reply@probe.example.test"},
      {"MAIL_PROVIDER", nil}
    ]

    Enum.reduce(extra, base, fn {k, v}, acc -> List.keystore(acc, k, 0, {k, v}) end)
  end

  prod_run = fn args, extra ->
    System.cmd("mix", ["run", "--no-start"] ++ args, cd: app_dir, env: prod_env.(extra), stderr_to_stdout: true)
  end

  # (a) no SECRET_KEY_BASE -> refuses, names the variable
  {out_a, code_a} = prod_run.(["-e", ~s|IO.puts("PROD-BOOTED")|], [])

  if code_a == 0 or out_a =~ "PROD-BOOTED" or not (out_a =~ "SECRET_KEY_BASE") do
    IO.puts(out_a)
    halt.(1, "FAIL (prod a): without SECRET_KEY_BASE the production run did not stop naming the variable.")
  end

  IO.puts("FLAGSHIP: prod (a) — without SECRET_KEY_BASE the run stops, naming it")

  # (b) the boot guard: a short value and the local dev value stop the application start
  start_script = ~s|case Application.ensure_all_started(:#{otp_app}) do {:ok, _} -> IO.puts("PROD-STARTED"); other -> IO.puts("PROD-NOT-STARTED " <> inspect(other, limit: :infinity, printable_limit: :infinity)) end|

  for {label, value} <- [{"a short value", "too-short"}, {"the local dev value", local_secret}] do
    {out_b, _} = prod_run.(["-e", start_script], [{"SECRET_KEY_BASE", value}])

    if out_b =~ "PROD-STARTED" or not (out_b =~ "PROD-NOT-STARTED") or not (out_b =~ "SECRET_KEY_BASE") do
      IO.puts(out_b)
      halt.(1, "FAIL (prod b): the boot guard did not stop a production start with #{label}.")
    end
  end

  IO.puts("FLAGSHIP: prod (b) — the boot guard stops a short value and the local dev value")

  # The prepared key directory lives in the probe's scratch directory (inside the checkout). A checkout under a
  # temporary root, on an ephemeral mount or below a world-writable directory cannot host a production key directory:
  # say so plainly instead of failing obscurely further down.
  key_dir = Path.join(scratch_parent, "prod_keys")
  File.mkdir_p!(key_dir)
  File.chmod!(key_dir, 0o700)

  case Samen.Kms.KeyDir.check(key_dir) do
    {:error, rule, message} when rule in [:temporary, :world_writable_parent, :ephemeral_mount] ->
      halt.(1, "FAIL (prod): this checkout's location cannot host a production key directory (#{rule}): #{message}")

    _ ->
      :ok
  end

  # (d) a valid secret and no key directory: the application does not start, naming the variable
  {out_d, _} = prod_run.(["-e", start_script], [{"SECRET_KEY_BASE", prod_secret}])

  if out_d =~ "PROD-STARTED" or not (out_d =~ "PROD-NOT-STARTED") or not (out_d =~ "SAMEN_KMS_KEY_DIR") do
    IO.puts(out_d)
    halt.(1, "FAIL (prod d): without SAMEN_KMS_KEY_DIR the production start did not stop naming the variable.")
  end

  IO.puts("FLAGSHIP: prod (d) — without SAMEN_KMS_KEY_DIR the application does not start, naming it")

  # (e) a temporary path: refused, and nothing is created there
  temp_keys = Path.join(System.tmp_dir!(), "#{otp_app}_flagship_keys_#{System.unique_integer([:positive])}")
  {out_e, _} = prod_run.(["-e", start_script], [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", temp_keys}])

  if out_e =~ "PROD-STARTED" or not (out_e =~ "PROD-NOT-STARTED") or not (out_e =~ "temporary storage") or File.exists?(temp_keys) do
    IO.puts(out_e)
    halt.(1, "FAIL (prod e): a key directory in temporary storage was not refused (or something was created there).")
  end

  IO.puts("FLAGSHIP: prod (e) — a temporary key directory is refused; nothing is created there")

  # (f) the prepared project-local directory (mode 0700) and the create command
  {out_f, code_f} =
    System.cmd("mix", ["samen.kms.create_master_key", "--dir", key_dir], cd: app_dir, env: prod_env.([]), stderr_to_stdout: true)

  master_file = Path.join(key_dir, "master.key")

  if code_f != 0 or not (out_f =~ "Created") or File.stat!(master_file).size != 32 or Bitwise.band(File.stat!(master_file).mode, 0o777) != 0o600 do
    IO.puts(out_f)
    halt.(1, "FAIL (prod f): `mix samen.kms.create_master_key --dir` did not create a 32-byte, mode 0600 master.key.")
  end

  IO.puts("FLAGSHIP: prod (f) — `MIX_ENV=prod mix samen.kms.create_master_key --dir` created a 32-byte, mode 0600 master.key")

  # (c) a real value: starts, serves, and the session cookie is keyed on it
  prod_port = http_port + 1000

  prod_script = """
  secret = System.fetch_env!("SECRET_KEY_BASE")
  local = #{inspect(local_secret)}

  key_dir = System.fetch_env!("SAMEN_KMS_KEY_DIR")

  cfg = Application.fetch_env!(:#{otp_app}, #{module}Web.Endpoint)
  Application.put_env(:#{otp_app}, #{module}Web.Endpoint, Keyword.merge(cfg, server: true, http: [ip: {127, 0, 0, 1}, port: #{prod_port}]))

  unless Application.fetch_env!(:#{otp_app}, #{module}Web.Endpoint)[:secret_key_base] == secret do
    IO.puts("PROD-FAIL the endpoint secret is not the environment value")
    System.halt(1)
  end

  {:ok, _} = Application.ensure_all_started(:#{otp_app})

  {:ok, _index} = Samen.Auth.BlindIndex.compute("probe@example.com")

  unless File.regular?(Path.join([key_dir, "subjects", "sys:bidx.dek"])) do
    IO.puts("PROD-FAIL the blind-index key was not written in the configured key directory")
    System.halt(1)
  end

  Mix.ensure_application!(:inets)
  {:ok, _} = Application.ensure_all_started(:inets)

  get = fn path ->
    :httpc.request(:get, {~c"http://127.0.0.1:#{prod_port}\#{path}", []}, [], [])
  end

  {:ok, {{_, 200, _}, _, health}} = get.("/healthz")
  "ok" = List.to_string(health)

  {:ok, {{_, _, _}, headers, _}} = get.("/login")

  cookie =
    for {~c"set-cookie", v} <- headers, String.starts_with?(List.to_string(v), "_#{otp_app}_key="), reduce: nil do
      _ -> v |> List.to_string() |> String.split(";") |> hd() |> String.replace_prefix("_#{otp_app}_key=", "")
    end

  unless cookie do
    IO.puts("PROD-FAIL no session cookie was issued by /login")
    System.halt(1)
  end

  derive = fn base, salt ->
    Plug.Crypto.KeyGenerator.generate(base, salt, iterations: 1000, length: 32, digest: :sha256)
  end

  decrypt = fn base ->
    Plug.Crypto.MessageEncryptor.decrypt(cookie, derive.(base, "#{otp_app}_sess_enc"), derive.(base, "#{otp_app}_sess_salt"))
  end

  case {decrypt.(secret), decrypt.(local)} do
    {{:ok, _}, :error} -> IO.puts("PROD-OK cookie verifies under the environment value and not under the local value")
    other -> IO.puts("PROD-FAIL cookie check " <> inspect(other)); System.halt(1)
  end
  """

  prod_path = Path.join(app_dir, "_flagship_prod_probe.exs")
  File.write!(prod_path, prod_script)

  {out_c, code_c} = System.cmd("mix", ["run", "--no-start", "_flagship_prod_probe.exs"], cd: app_dir, env: prod_env.([{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}]), stderr_to_stdout: true)

  if code_c != 0 or not (out_c =~ "PROD-OK") do
    IO.puts(out_c)
    halt.(1, "FAIL (prod c): the production build did not start, serve and key its session cookie on SECRET_KEY_BASE.")
  end

  File.rm(prod_path)
  IO.puts("FLAGSHIP: prod (c) — started on SECRET_KEY_BASE, /healthz 200, session cookie keyed on it, not on the local value")

  unless File.regular?(Path.join([key_dir, "subjects", "sys:bidx.dek"])) do
    halt.(1, "FAIL (prod f): the blind-index key is not in the configured key directory after the run.")
  end

  IO.puts("FLAGSHIP: prod (f) — started on the prepared key directory; the blind-index key is subjects/sys:bidx.dek in it")

  # (i) local mail: a production start with the local sink as the delivery adapter, or with the development mailbox
  # flag set, is refused naming the rule. It runs under Mix in production mode (`MIX_ENV=prod mix run`) and the
  # script sets the values at runtime (a release compiled with the flag is not built here). Everything else is the valid production setup (c) just started on, so each
  # refusal is the mail guard's and nothing else's.
  mail_env = [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}]

  for {label, put_env, needle} <- [
        {"the local sink as the delivery adapter",
         "Application.put_env(:samen_core, Samen.Delivery.Lifecycle.EmailWorker, adapter: Samen.Delivery.LocalSink)",
         "a production setting routes mail to Samen.Delivery.LocalSink"},
        {"the development mailbox flag", "Application.put_env(:samen_web, :dev_mailbox, true)",
         "the development mailbox is enabled in production"}
      ] do
    {out_i, _} = prod_run.(["-e", put_env <> "\n" <> start_script], mail_env)

    if out_i =~ "PROD-STARTED" or not (out_i =~ "PROD-NOT-STARTED") or not (out_i =~ needle) do
      IO.puts(out_i)
      halt.(1, "FAIL (prod i): a production start with #{label} was not refused naming the rule.")
    end
  end

  IO.puts("FLAGSHIP: prod (i) — a production start with the local sink, or with the mailbox flag, is refused naming the rule")

  # (j) the sink itself refuses in a production build, whichever way a send reaches it: with nothing configured and
  # the `:test` delivery env (the fallback that routes an unconfigured send to the sink), the send is an error.
  send_script =
    ~s|msg = %Samen.Delivery.Message{send_id: "flagship-j", org_id: nil, to_subscriber_id: "x", template_id: nil}\n| <>
      ~s|IO.puts("PROD-SEND " <> inspect(Samen.Delivery.Chokepoint.send(msg, env: :test, fallback_config: %{subject: "s", text_body: "t"})))|

  # (the none state: no provider is configured, so the send reaches the :test fallback)
  {out_j, _} = prod_run.(["-e", send_script], mail_env ++ [{"POSTMARK_SERVER_TOKEN", nil}, {"MAIL_FROM", nil}, {"MAIL_PROVIDER", "none"}])

  if not (out_j =~ "PROD-SEND {:error, :sink_in_production}") do
    IO.puts(out_j)
    halt.(1, "FAIL (prod j): the sink did not refuse a send in a production build.")
  end

  IO.puts("FLAGSHIP: prod (j) — in a production build the sink refuses a send reached through the :test fallback")

  # (k) mail in production: exactly one of two states is accepted. (1) POSTMARK_SERVER_TOKEN and MAIL_FROM both set:
  # the application starts and a sign-up through the real HTTP surface reaches the adapter's transport (injected
  # through the provider config, so nothing is sent over the network) addressed to the address that signed up, with
  # the verify subject, the six-digit code and a link on the public host. (2) MAIL_PROVIDER=none with neither
  # Postmark variable: the application starts with no provider, declared none. Refused, naming the variables: nothing
  # set; only one of the two variables; `none` together with a Postmark variable; any other MAIL_PROVIDER value.
  base_mail = [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}]
  no_mail = [{"POSTMARK_SERVER_TOKEN", nil}, {"MAIL_FROM", nil}]

  for {label, mail, needle} <- [
        {"nothing set", no_mail, "has no mail setting"},
        {"only POSTMARK_SERVER_TOKEN", [{"MAIL_FROM", nil}], "POSTMARK_SERVER_TOKEN is set but MAIL_FROM is missing"},
        {"only MAIL_FROM", [{"POSTMARK_SERVER_TOKEN", nil}], "MAIL_FROM is set but POSTMARK_SERVER_TOKEN is missing"},
        {"MAIL_PROVIDER=none with both Postmark variables", [{"MAIL_PROVIDER", "none"}], "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN and MAIL_FROM."},
        {"MAIL_PROVIDER=none with the token", [{"MAIL_PROVIDER", "none"}, {"MAIL_FROM", nil}], "MAIL_PROVIDER=none together with POSTMARK_SERVER_TOKEN."},
        {"another MAIL_PROVIDER value", no_mail ++ [{"MAIL_PROVIDER", "smtp-probe-value"}], "MAIL_PROVIDER value this app does not accept"},
        {"whitespace-only values", [{"MAIL_PROVIDER", " "}, {"POSTMARK_SERVER_TOKEN", "  "}, {"MAIL_FROM", "\t"}], "has no mail setting"}
      ] do
    {out_k, _} = prod_run.(["-e", start_script], base_mail ++ mail)

    if out_k =~ "PROD-STARTED" or not (out_k =~ needle) or out_k =~ "smtp-probe-value" do
      IO.puts(out_k)
      halt.(1, "FAIL (prod k): a production start with #{label} was not refused with its own sentence (#{needle}).")
    end
  end

  IO.puts("FLAGSHIP: prod (k) — a production start is refused, naming the variables, with nothing set, with one Postmark variable, with none plus a Postmark variable, and with another MAIL_PROVIDER")

  none_script = """
  {:ok, _} = Application.ensure_all_started(:#{otp_app})

  cond do
    Application.get_env(:samen_core, :delivery_provider) != nil -> IO.puts("NONE-FAIL a provider is configured")
    Application.get_env(:samen_core, :mail_declared_none) != true -> IO.puts("NONE-FAIL mail is not declared none")
    true ->
      # the app's real path: the mailer the sign-up, reset and invitation flows use
      IO.puts("NONE-SEND " <> inspect(Samen.Delivery.AuthMailer.dispatch(:email_verify, credential_id: Ecto.UUID.generate(), raw_token: "none-probe-token", code: "000000")))
  end
  """

  none_path = Path.join(app_dir, "_flagship_none_probe.exs")
  File.write!(none_path, none_script)

  {out_n, code_n} =
    System.cmd("mix", ["run", "--no-start", "_flagship_none_probe.exs"],
      cd: app_dir,
      env: prod_env.(base_mail ++ no_mail ++ [{"MAIL_PROVIDER", "none"}]),
      stderr_to_stdout: true
    )

  File.rm(none_path)

  if code_n != 0 or not (out_n =~ "NONE-SEND {:error, :adapter_unconfigured}") do
    IO.puts(out_n)
    halt.(1, "FAIL (prod k): MAIL_PROVIDER=none did not start with no provider, declared none, and answer a send as blocked.")
  end

  IO.puts("FLAGSHIP: prod (k) — MAIL_PROVIDER=none starts with no provider, declared none; a send answers {:error, :adapter_unconfigured}")

  mail_port = http_port + 1001

  mail_script = """
  cfg = Application.fetch_env!(:#{otp_app}, #{module}Web.Endpoint)
  Application.put_env(:#{otp_app}, #{module}Web.Endpoint, Keyword.merge(cfg, server: true, http: [ip: {127, 0, 0, 1}, port: #{mail_port}]))

  {:ok, _} = Application.ensure_all_started(:#{otp_app})
  Mix.ensure_application!(:inets)
  {:ok, _} = Application.ensure_all_started(:inets)

  # The provider comes from the two settings; the probe adds only the transport (no network).
  {SamenPostmark.Provider, provider} = Application.fetch_env!(:samen_core, :delivery_provider)

  unless provider.server_token == "probe-postmark-token" and provider.from == "no-reply@probe.example.test" do
    IO.puts("MAIL-FAIL the provider is not built from the two settings: " <> inspect(Map.delete(provider, :server_token)))
    System.halt(1)
  end

  unless Application.fetch_env!(:samen_core, Samen.Delivery.AuthMailer)[:base_url] == "https://probe.example.test" do
    IO.puts("MAIL-FAIL the base url of mail links is not the public host")
    System.halt(1)
  end

  parent = self()

  transport = fn request ->
    send(parent, {:postmark_request, request})
    {:ok, %{status: 200, body: %{"ErrorCode" => 0, "MessageID" => "probe-message-1"}}}
  end

  Application.put_env(:samen_core, :delivery_provider, {SamenPostmark.Provider, Map.put(provider, :transport, transport)})

  base = "http://127.0.0.1:#{mail_port}"
  {:ok, {{_, 200, _}, page_headers, page}} = :httpc.request(:get, {String.to_charlist(base <> "/signup"), []}, [], [])

  [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, List.to_string(page))

  cookie =
    for {~c"set-cookie", v} <- page_headers, reduce: nil do
      _ -> v |> List.to_string() |> String.split(";") |> hd()
    end

  address = "signup-probe-\#{System.unique_integer([:positive])}@example.com"

  form =
    URI.encode_query(%{
      "_csrf_token" => csrf,
      "registration[org_name]" => "Probe Org",
      "registration[first_name]" => "Probe",
      "registration[last_name]" => "Person",
      "registration[email]" => address,
      "registration[password]" => "correct horse battery staple"
    })

  {:ok, {{_, status, _}, _, _}} =
    :httpc.request(
      :post,
      {String.to_charlist(base <> "/signup"), [{~c"cookie", String.to_charlist(cookie)}], ~c"application/x-www-form-urlencoded", form},
      [autoredirect: false],
      []
    )

  unless status in [302, 303] do
    IO.puts("MAIL-FAIL the sign-up answered " <> Integer.to_string(status))
    System.halt(1)
  end

  receive do
    {:postmark_request, %{server_token: token, body: body}} ->
      checks = [
        {"server token", token == "probe-postmark-token"},
        {"recipient", body["To"] == address},
        {"from", body["From"] == "no-reply@probe.example.test"},
        {"subject", is_binary(body["Subject"]) and body["Subject"] =~ "Verify"},
        {"code", is_binary(body["TextBody"]) and Regex.match?(~r/\\b\\d{6}\\b/, body["TextBody"])},
        {"link in text", is_binary(body["TextBody"]) and body["TextBody"] =~ "https://probe.example.test/verify/"},
        {"html body", is_binary(body["HtmlBody"]) and body["HtmlBody"] =~ "https://probe.example.test/verify/"}
      ]

      case Enum.reject(checks, &elem(&1, 1)) do
        [] -> IO.puts("MAIL-OK sign-up mail reached the adapter transport with the registered address, the verify subject, the code and the link")
        bad -> IO.puts("MAIL-FAIL " <> inspect(Enum.map(bad, &elem(&1, 0)))); System.halt(1)
      end
  after
    15_000 -> IO.puts("MAIL-FAIL no request reached the adapter transport"); System.halt(1)
  end
  """

  mail_path = Path.join(app_dir, "_flagship_mail_probe.exs")
  File.write!(mail_path, mail_script)

  {out_m, code_m} =
    System.cmd("mix", ["run", "--no-start", "_flagship_mail_probe.exs"],
      cd: app_dir,
      env: prod_env.([{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}]),
      stderr_to_stdout: true
    )

  File.rm(mail_path)

  if code_m != 0 or not (out_m =~ "MAIL-OK") do
    IO.puts(out_m)
    halt.(1, "FAIL (prod k): a production sign-up did not reach the Postmark adapter transport as expected.")
  end

  IO.puts("FLAGSHIP: prod (k) — a production sign-up reaches the Postmark adapter transport: registered address, verify subject, code, link on the public host")

  # (h) a second create is refused and the key bytes are unchanged
  master_bytes = File.read!(master_file)
  {out_h, code_h} = System.cmd("mix", ["samen.kms.create_master_key", "--dir", key_dir], cd: app_dir, env: prod_env.([]), stderr_to_stdout: true)

  if code_h == 0 or not (out_h =~ "already exists") or File.read!(master_file) != master_bytes do
    IO.puts(out_h)
    halt.(1, "FAIL (prod h): a second create was not refused, or the existing master.key changed.")
  end

  IO.puts("FLAGSHIP: prod (h) — a second create is refused; master.key is byte-identical")

  # (g) master.key deleted: the next start is refused and the key stays absent; a create is refused too
  File.rm!(master_file)
  start_env = [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}]
  {out_g, _} = prod_run.(["-e", start_script], start_env)

  if out_g =~ "PROD-STARTED" or not (out_g =~ "PROD-NOT-STARTED") or not (out_g =~ "restore master.key") or File.exists?(master_file) do
    IO.puts(out_g)
    halt.(1, "FAIL (prod g): with master.key deleted the production start was not refused (or a key was created).")
  end

  {out_g2, code_g2} = System.cmd("mix", ["samen.kms.create_master_key", "--dir", key_dir], cd: app_dir, env: prod_env.([]), stderr_to_stdout: true)

  if code_g2 == 0 or not (out_g2 =~ "existing deployment") or not (out_g2 =~ "master.key") or File.exists?(master_file) do
    IO.puts(out_g2)
    halt.(1, "FAIL (prod g): a create over a directory that holds wrapped keys was not refused.")
  end

  File.write!(master_file, master_bytes)
  File.chmod!(master_file, 0o600)
  IO.puts("FLAGSHIP: prod (g) — with master.key deleted the start is refused (restore from backup) and no key is created")

  # An account without mail, in a production build: the generated tasks run with MIX_ENV=prod against this phase's own
  # database and key directory (the environment a deployment sets: SECRET_KEY_BASE, the key directory, PG*). The
  # create task prints one generated password, refuses a taken address with exit code 1 and takes a password on
  # standard input; the demo command prints the production line; the password task sets a new one; each password
  # signs in (in-process, in the same production environment).
  prod_task = fn args, stdin ->
    cmd = Enum.join(["mix", "#{otp_app}." <> args], " ")
    full = if stdin, do: "printf '%s\\n' '#{stdin}' | #{cmd}", else: cmd
    env = prod_env.([{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}])
    System.cmd("sh", ["-c", full], cd: app_dir, env: env, stderr_to_stdout: true)
  end

  pw_lines = fn out -> for l <- String.split(out, "\n"), String.starts_with?(l, "password: "), do: String.replace_prefix(l, "password: ", "") end

  {pc_out, pc_code} = prod_task.("account.create prod-made@example.test --org 'Prod Co'", nil)

  case pw_lines.(pc_out) do
    [pw] when pc_code == 0 and byte_size(pw) >= 20 -> :persistent_term.put({:flagship_probe, :prod_pw}, pw)
    _ -> show.(pc_out, pw_lines.(pc_out)); halt.(1, "FAIL (prod account): `MIX_ENV=prod mix #{otp_app}.account.create` did not print one generated password.")
  end

  {pt_out, pt_code} = prod_task.("account.create prod-taken@example.test --password-stdin", "a production stdin password")
  {pd_out, pd_code} = prod_task.("account.create prod-made@example.test", nil)
  {pdemo_out, pdemo_code} = prod_task.("demo.account", nil)
  {ppw_out, ppw_code} = prod_task.("account.password prod-made@example.test", nil)

  if pt_code != 0 or pt_out =~ "a production stdin password" or pd_code != 1 or not (pd_out =~ "already has an account") or
       pdemo_code != 0 or not (pdemo_out =~ "before real use") or ppw_code != 0 or length(pw_lines.(ppw_out)) != 1 do
    show.(pt_out <> pd_out <> pdemo_out <> ppw_out, ["a production stdin password" | Enum.flat_map([pt_out, pd_out, pdemo_out, ppw_out], pw_lines)])
    halt.(1, "FAIL (prod account): the generated tasks did not behave as declared in a production build.")
  end

  [new_prod_pw] = pw_lines.(ppw_out)

  # The operator bootstrap, run as documented (`MIX_ENV=prod`, from the app's checkout): a new address, the same address
  # again, an address that already has an account (confirmed by the account task above).
  {po1_out, po1_code} = prod_task.("operator.create prod-operator@example.test", nil)
  {po2_out, po2_code} = prod_task.("operator.create prod-operator@example.test", nil)
  {po3_out, po3_code} = prod_task.("operator.create prod-made@example.test", nil)

  case pw_lines.(po1_out) do
    [op_pw] when po1_code == 0 and byte_size(op_pw) >= 20 -> :persistent_term.put({:flagship_probe, :prod_op_pw}, op_pw)
    _ -> show.(po1_out, pw_lines.(po1_out)); halt.(1, "FAIL (prod operator): `MIX_ENV=prod mix #{otp_app}.operator.create` did not print one generated password.")
  end

  [_, prod_org_id] =
    Regex.run(~r/:operator_org_id, "([^"]+)"/, File.read!(Path.join(app_dir, "config/config.exs"))) ||
      halt.(1, "FAIL (prod member.add): no operator_org_id in the generated config/config.exs.")

  {pm1_out, pm1_code} = prod_task.("member.add prod-member@example.test --org #{prod_org_id} --role member", nil)
  {pm2_out, pm2_code} = prod_task.("member.add prod-taken@example.test --org #{prod_org_id} --role viewer", nil)
  {pm3_out, pm3_code} = prod_task.("member.add prod-taken@example.test --org #{prod_org_id} --role viewer", nil)

  if pm1_code != 0 or length(pw_lines.(pm1_out)) != 1 or pm2_code != 0 or not (pm2_out =~ "was added to organisation") or
       pw_lines.(pm2_out) != [] or pm3_code != 0 or not (pm3_out =~ "already a member") do
    show.(pm1_out <> pm2_out <> pm3_out, Enum.flat_map([pm1_out, pm2_out, pm3_out], pw_lines))
    halt.(1, "FAIL (prod member.add): `MIX_ENV=prod mix #{otp_app}.member.add` did not behave as declared in a production build.")
  end

  IO.puts("FLAGSHIP: prod member.add — MIX_ENV=prod mix #{otp_app}.member.add printed one generated password for a new address, added an address that already has an account without one, and told an active member so")

  if po2_code != 0 or not (po2_out =~ "is already an operator") or pw_lines.(po2_out) != [] or po3_code != 0 or
       not (po3_out =~ "was added to the operator organisation") or pw_lines.(po3_out) != [] do
    show.(po1_out <> po2_out <> po3_out, Enum.flat_map([po1_out, po2_out, po3_out], pw_lines) ++ [:persistent_term.get({:flagship_probe, :prod_op_pw})])
    halt.(1, "FAIL (prod operator): the operator task did not behave as declared in a production build.")
  end

  prod_signin_script = """
  Samen.Identity.AccountBoot.start!(:#{otp_app}, #{module}.Repo)

  if List.keymember?(Application.started_applications(), :#{otp_app}, 0) do
    IO.puts("PRODACCOUNT-FAIL the account boot started the application")
    System.halt(1)
  end

  mods = %{credential: Samen.Scopes.Identity.Credential}

  for {e, p, want} <- [
        {"prod-made@example.test", System.fetch_env!("PW_OLD"), false},
        {"prod-made@example.test", System.fetch_env!("PW_NEW"), true},
        {"prod-taken@example.test", "a production stdin password", true},
        {"prod-operator@example.test", System.fetch_env!("PW_OP"), true}
      ] do
    case {Samen.Identity.SignIn.authenticate(e, p, mods), want} do
      {{:ok, _}, true} -> :ok
      {{:error, _}, false} -> :ok
      other -> IO.puts("PRODACCOUNT-FAIL " <> inspect(other, limit: 3)); System.halt(1)
    end
  end

  IO.puts("PRODACCOUNT-OK the host application was not started")
  """

  signin_secrets = [new_prod_pw, "a production stdin password", :persistent_term.get({:flagship_probe, :prod_pw}), :persistent_term.get({:flagship_probe, :prod_op_pw})]

  {ps_out, ps_code} =
    prod_run.(["-e", prod_signin_script], [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}, {"PW_OLD", :persistent_term.get({:flagship_probe, :prod_pw})}, {"PW_NEW", new_prod_pw}, {"PW_OP", :persistent_term.get({:flagship_probe, :prod_op_pw})}])

  :persistent_term.erase({:flagship_probe, :prod_pw})
  :persistent_term.erase({:flagship_probe, :prod_op_pw})

  if ps_code != 0 or not (ps_out =~ "PRODACCOUNT-OK") do
    show.(ps_out, signin_secrets)
    halt.(1, "FAIL (prod account): the passwords the production tasks printed did not behave (old refused, new accepted, stdin accepted).")
  end

  IO.puts("FLAGSHIP: prod operator — MIX_ENV=prod mix #{otp_app}.operator.create printed one generated password for a new address, said \"already an operator\" on a second run, added an address that already has an account without a password; the operator's printed password signs in")
  IO.puts("FLAGSHIP: prod account — MIX_ENV=prod mix #{otp_app}.account.create printed one generated password; a taken address exit 1; stdin form; demo.account printed the production line; account.password set a new one; sign-in checked")

  # The key store commands in a production build: a subject whose key file is gone while its data is live is listed by
  # the report, a wrong count changes nothing, the exact count records the loss, and a second run computes 0.
  lost_subject = "flagship-lost-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  lost_script = """
  Samen.Identity.AccountBoot.start!(:#{otp_app}, #{module}.Repo)
  {:ok, _} = Samen.Vault.store_field("#{lost_subject}", :pii_email, :emails, "lost@example.test", #{module}.Repo)
  IO.puts("LOSTSUBJECT-OK")
  """

  {ls_out, ls_code} = prod_run.(["-e", lost_script], [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}])

  if ls_code != 0 or not (ls_out =~ "LOSTSUBJECT-OK") do
    show.(ls_out, [])
    halt.(1, "FAIL (prod kms): could not store a vaulted field for the lost-key subject.")
  end

  lost_dek = Path.join([key_dir, "subjects", lost_subject <> ".dek"])
  File.rm!(lost_dek)

  {pr_out, pr_code} = prod_task.("kms.report", nil)

  {computed, digest} =
    case Regex.run(~r/mix #{otp_app}\.kms\.accept_lost_keys --count (\d+) --set ([0-9a-f]{12})/, pr_out, capture: :all_but_first) do
      [n, d] -> {n, d}
      nil -> show.(pr_out, []); halt.(1, "FAIL (prod kms): the report did not print the exact accept_lost_keys command with its count and set.")
    end

  {pw_out, pw_code} = prod_task.("kms.accept_lost_keys --count 0 --set #{digest}", nil)
  {ps_out, ps_code} = prod_task.("kms.accept_lost_keys --count #{computed} --set 000000000000", nil)
  {pn_out, pn_code} = prod_task.("kms.accept_lost_keys", nil)

  if pr_code != 0 or not (pr_out =~ lost_subject) or pw_code != 1 or not (pw_out =~ "nothing was changed") or not (pw_out =~ lost_subject) or
       ps_code != 1 or not (ps_out =~ "nothing was changed") or pn_code != 1 or not (pn_out =~ lost_subject) or pr_out =~ "lost@example.test" do
    show.(pr_out <> pw_out <> ps_out <> pn_out, ["lost@example.test"])
    halt.(1, "FAIL (prod kms): the report did not list the subject whose key is gone, or a wrong count, another set or a missing argument was not refused.")
  end

  {pa_out, pa_code} = prod_task.("kms.accept_lost_keys --count #{computed} --set #{digest}", nil)
  {pa2_out, pa2_code} = prod_task.("kms.accept_lost_keys --count 0 --set #{digest}", nil)
  {pr2_out, pr2_code} = prod_task.("kms.report", nil)

  if pa_code != 0 or not (pa_out =~ "recorded #{computed} subject key") or pa2_code != 1 or not (pa2_out =~ "nothing was changed") or pr2_code != 0 or
       not (pr2_out =~ "subject keys recorded lost: #{computed}") or File.exists?(lost_dek) do
    show.(pa_out <> pa2_out <> pr2_out, [])
    halt.(1, "FAIL (prod kms): the exact count and set did not record the loss, or the old set was still accepted, or a key was created.")
  end

  IO.puts("FLAGSHIP: prod kms — MIX_ENV=prod mix #{otp_app}.kms.report listed the subject whose key is gone (ids only) and printed the exact command; a wrong count, another set or a missing argument exit 1 and nothing changed; `kms.accept_lost_keys --count #{computed} --set #{digest}` recorded it; the same set is refused afterwards; no key was created")

  # The database and its key store belong together. The first account of this phase made the first key and bound the
  # database; another VALID key directory (made by `mix samen.kms.create_master_key`) is refused by name at every refusal
  # point, `kms.bind` binds a prepared unbound database on the exact count, and a re-bind is not offered.
  {kb_out, kb_code} = prod_task.("kms.report", nil)

  bound_short =
    case Regex.run(~r/key store binding: bound to this key store \(([0-9a-f]{8})\)/, kb_out, capture: :all_but_first) do
      [short] when kb_code == 0 -> short
      _ -> show.(kb_out, []); halt.(1, "FAIL (prod binding): after the first account the report did not say the database is bound to its key store.")
    end

  other_keys = Path.join(scratch_parent, "prod_keys_other")
  File.mkdir_p!(other_keys)
  File.chmod!(other_keys, 0o700)
  {out_ok, code_ok} = System.cmd("mix", ["samen.kms.create_master_key", "--dir", other_keys], cd: app_dir, env: prod_env.([]), stderr_to_stdout: true)

  if code_ok != 0 or not File.regular?(Path.join(other_keys, "master.key")) do
    IO.puts(out_ok)
    halt.(1, "FAIL (prod binding): could not create the second key directory.")
  end

  other_task = fn args ->
    env = prod_env.([{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", other_keys}])
    System.cmd("sh", ["-c", "mix #{otp_app}." <> args], cd: app_dir, env: env, stderr_to_stdout: true)
  end

  {m1_out, m1_code} = other_task.("account.create mismatch@example.test")
  {m2_out, m2_code} = other_task.("kms.report")
  {m3_out, m3_code} = other_task.("kms.accept_lost_keys --count 0 --set 000000000000")
  {m4_out, m4_code} = other_task.("kms.bind --count 1")
  {m5_out, _} = prod_run.(["-e", start_script], [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", other_keys}])
  other_short = case Regex.run(~r/the key directory in use is the key store ([0-9a-f]{8})/, m1_out, capture: :all_but_first), do: ([s] -> s; _ -> nil)

  if m1_code == 0 or not (m1_out =~ "belongs to another database") or not (m1_out =~ bound_short) or other_short in [nil, bound_short] or
       not (m1_out =~ "SAMEN_KMS_KEY_DIR") or pw_lines.(m1_out) != [] do
    show.(m1_out, pw_lines.(m1_out))
    halt.(1, "FAIL (prod binding): `account.create` against another valid key directory was not refused by name (both identifiers, the variable).")
  end

  if m2_code != 0 or not (m2_out =~ "key store: NOT USABLE") or not (m2_out =~ "key store binding: MISMATCH") or not (m2_out =~ bound_short) or not (m2_out =~ other_short) do
    show.(m2_out, [])
    halt.(1, "FAIL (prod binding): `kms.report` against another valid key directory did not say NOT USABLE and name both identifiers.")
  end

  if m3_code != 1 or not (m3_out =~ "not usable") or m4_code != 1 or not (m4_out =~ "no command binds a database to another key store") do
    show.(m3_out <> m4_out, [])
    halt.(1, "FAIL (prod binding): the kms writers or `kms.bind` did not refuse against another valid key directory.")
  end

  if m5_out =~ "PROD-STARTED" or not (m5_out =~ "PROD-NOT-STARTED") or not (m5_out =~ "belongs to another database") or not (m5_out =~ bound_short) or not (m5_out =~ other_short) do
    IO.puts(m5_out)
    halt.(1, "FAIL (prod binding): the production start with another valid key directory was not refused by name.")
  end

  IO.puts("FLAGSHIP: prod binding — after the first account the report says `bound to this key store (#{bound_short})`; with another valid key directory (#{other_short}) `account.create` and the production start are refused naming both identifiers and SAMEN_KMS_KEY_DIR, `kms.report` says NOT USABLE and MISMATCH, `kms.accept_lost_keys` and `kms.bind` exit 1 (no re-bind)")

  # a database that was running before the binding existed: no row, rows in the vault, one subject whose key file is gone
  unbound_subject = "flagship-unbound-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  unbind_script = """
  Samen.Identity.AccountBoot.start!(:#{otp_app}, #{module}.Repo)
  {:ok, _} = Samen.Vault.store_field("#{unbound_subject}", :pii_email, :emails, "unbound@example.test", #{module}.Repo)
  #{module}.Repo.query!("DELETE FROM kms_store_binding")
  IO.puts("UNBOUND-OK")
  """

  {ub_out, ub_code} = prod_run.(["-e", unbind_script], [{"SECRET_KEY_BASE", prod_secret}, {"SAMEN_KMS_KEY_DIR", key_dir}])

  if ub_code != 0 or not (ub_out =~ "UNBOUND-OK"), do: (show.(ub_out, []); halt.(1, "FAIL (prod binding): could not prepare the unbound database."))

  File.rm!(Path.join([key_dir, "subjects", unbound_subject <> ".dek"]))

  # the order: report, accept the lost key, bind
  {u1_out, u1_code} = prod_task.("kms.report", nil)
  {u3_out, u3_code} = prod_task.("kms.bind", nil)

  accept_line =
    case Regex.run(~r/mix #{otp_app}\.kms\.accept_lost_keys --count (\d+) --set ([0-9a-f]{12})/, u1_out, capture: :all_but_first) do
      [n, set] -> "kms.accept_lost_keys --count #{n} --set #{set}"
      _ -> nil
    end

  if u1_code != 0 or not (u1_out =~ "key store not bound") or not (u1_out =~ unbound_subject) or u1_out =~ "holds no key of this database" or accept_line == nil or
       u3_code != 1 or not (u3_out =~ "kms.accept_lost_keys") or not (u3_out =~ "kms.report") do
    show.(u1_out <> u3_out, [])
    halt.(1, "FAIL (prod binding): on an unbound database with one removed key file the report did not list the subject (and say not bound), or `kms.bind` did not refuse and name the order.")
  end

  {u2_out, u2_code} = prod_task.(accept_line, nil)
  {u4_out, u4_code} = prod_task.("kms.bind", nil)

  live =
    case Regex.run(~r/mix #{otp_app}\.kms\.bind --count (\d+)\b/, u4_out, capture: :all_but_first) do
      [n] -> String.to_integer(n)
      _ -> nil
    end

  if u2_code != 0 or not (u2_out =~ "recorded 1 subject key(s) as lost") or u4_code != 1 or live == nil or live < 1 do
    show.(u2_out <> u4_out, [])
    halt.(1, "FAIL (prod binding): the lost key was not recorded on the unbound database, or `kms.bind` did not print the exact count and bound line afterwards.")
  end

  {u5_out, u5_code} = prod_task.("kms.bind --count #{live + 1}", nil)
  {u6_out, u6_code} = prod_task.("kms.bind --count #{live}", nil)
  {u7_out, u7_code} = prod_task.("kms.bind --count #{live}", nil)
  {u8_out, u8_code} = prod_task.("kms.report", nil)

  if u5_code != 1 or not (u5_out =~ "the count must match") or u6_code != 0 or not (u6_out =~ "bound this database to the key store #{bound_short}") or
       u7_code != 0 or not (u7_out =~ "already bound") or not (u8_out =~ "bound to this key store (#{bound_short})") do
    show.(u5_out <> u6_out <> u7_out <> u8_out, [])
    halt.(1, "FAIL (prod binding): `kms.bind` did not refuse a wrong count, bind on the exact count and bound, say it is already bound, or leave the report bound.")
  end

  IO.puts("FLAGSHIP: prod binding — on a prepared unbound database with one removed key file the report says `key store not bound` and lists the subject, `kms.bind` refuses and names the order, `#{accept_line}` records the loss, `kms.bind` prints `--count #{live}`; `--count #{live + 1}` exits 1, the printed line binds to #{bound_short}, a second run says already bound")

  {out_dd, code_dd} = prod_db_run.("drop")

  if code_dd != 0 or not (out_dd =~ "FLAGPROD-DB dropped") do
    IO.puts(out_dd)
    halt.(1, "FAIL (prod): could not drop the production phase's own database.")
  end

  File.rm(prod_db_path)
  :persistent_term.erase({:flagship_probe, :drop_prod_db})

  end

  if phase?.(:release) do
  # --- 2c. A PACKAGED RELEASE of a `--deploy` app: the first operator and the first account, without Mix -----------------
  # A second app is generated with `--deploy` (the flagship app above is not a deploy app) and built as a real
  # `MIX_ENV=prod mix release` (no container). Its binary then runs, against its own throwaway Postgres cluster
  # (a production repo connects over verified TLS, which the shared development server does not offer) and a key
  # directory this probe creates: the key store create, the migration, an operator create refused while
  # `SAMEN_KMS_KEY_DIR` is unset (exit code non-zero, the variable named, no row written), the operator create, the
  # same address again, the account create, the same address again, the account create with the password on standard
  # input, and the sign-in of every printed password (in-process, as the production phase above does). The cluster and
  # the scratch directory are removed on every exit path.
  rel_t0 = System.monotonic_time(:millisecond)

  rel_identity =
    Samen.Gen.ProbeAbbrev.app_identity(
      "Genrel",
      [web: true, deploy: true, target: "."],
      %{},
      System.unique_integer([:positive])
    )

  rel_spec =
    Gen.build_spec(
      module: rel_identity.module,
      prefix: rel_identity.prefix,
      abbrev: rel_identity.abbrev,
      target: scratch_parent,
      web: true,
      deploy: true,
      port: http_port + 1
    )

  try do
    Gen.validate!(rel_spec)
  rescue
    e -> halt.(1, "FAIL (release): the generated --deploy spec did not validate: #{Exception.message(e)}")
  end

  Gen.reserve_abbrevs!(rel_spec)
  Gen.write_app!(rel_spec)

  rel_dir = rel_spec.app_dir
  rel_app = rel_spec.otp_app
  rel_mod = rel_spec.module

  rel_run = fn cmd, args, opts ->
    System.cmd(cmd, args, [stderr_to_stdout: true] ++ opts)
  end

  # Operator TODO 3 of the generated runbook, done as it says: under a database URL the repo has no static `:username`,
  # so the Postgres role the app connects as is named in config before the first migration. (The only edit made to
  # the generated app; the probe's cluster role is the current user.)
  File.write!(Path.join(rel_dir, "config/prod.exs"), "\nconfig :#{rel_app}, :aud_event_app_role, #{inspect(System.get_env("USER") || "postgres")}\n", [:append])

  for step <- [["deps.get", "--only", "prod"], ["release", "--overwrite"]] do
    {out, code} = rel_run.("mix", step, cd: rel_dir, env: [{"MIX_ENV", "prod"}])

    if code != 0 do
      IO.puts(out)
      halt.(1, "FAIL (release): `MIX_ENV=prod mix #{Enum.join(step, " ")}` of the generated --deploy app failed (exit #{code}).")
    end
  end

  rel_bin = Path.join([rel_dir, "_build", "prod", "rel", to_string(rel_app), "bin", to_string(rel_app)])

  unless File.regular?(rel_bin), do: halt.(1, "FAIL (release): `mix release` left no #{rel_bin}.")

  rel_built_ms = System.monotonic_time(:millisecond) - rel_t0
  IO.puts("FLAGSHIP: release — `MIX_ENV=prod mix release` of the generated --deploy app built #{Float.round(rel_built_ms / 1000, 1)}s after generation started")

  # The Postgres server programs this phase needs: `pg_config --bindir`, then PATH, then the Debian layout
  # (/usr/lib/postgresql/<n>/bin, where the server package puts them off PATH). Not found: the probe FAILS naming them.
  rel_search =
    (case System.find_executable("pg_config") do
       nil -> []
       pgc -> (case System.cmd(pgc, ["--bindir"], stderr_to_stdout: true) do {o, 0} -> [String.trim(o)]; _ -> [] end)
     end) ++ String.split(System.get_env("PATH") || "", ":", trim: true) ++ (Path.wildcard("/usr/lib/postgresql/*/bin") |> Enum.sort(:desc))

  rel_exe = fn name ->
    Enum.find_value(rel_search, fn d -> path = Path.join(d, name); if File.regular?(path), do: path end) ||
      halt.(1, "FAIL (release): `#{name}` was not found (looked in `pg_config --bindir`, PATH and /usr/lib/postgresql/*/bin). Phase 2c needs the Postgres server programs initdb and pg_ctl, and the client programs createdb and psql (apt: postgresql-16 postgresql-16-pgvector).")
  end

  rel_initdb = rel_exe.("initdb")
  rel_pg_ctl = rel_exe.("pg_ctl")
  rel_createdb = rel_exe.("createdb")
  rel_psql = rel_exe.("psql")

  # A throwaway TLS-enabled Postgres cluster, in the scratch directory, on a free local port, no unix socket.
  rel_user = System.get_env("USER") || "postgres"
  rel_pg = Path.join(scratch_parent, "relpg")
  rel_data = Path.join(rel_pg, "data")
  rel_cert = Path.join(rel_pg, "cert.pem")
  rel_key = Path.join(rel_pg, "key.pem")
  File.mkdir_p!(rel_pg)

  {:ok, rel_sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
  {:ok, rel_port} = :inet.port(rel_sock)
  :gen_tcp.close(rel_sock)

  :persistent_term.put({:flagship_probe, :stop_release_pg}, fn ->
    if File.dir?(rel_data), do: System.cmd(rel_pg_ctl, ["stop", "-m", "immediate", "-w", "-D", rel_data], stderr_to_stdout: true), else: :ok
  end)

  # a CA and a server certificate it signs (a self-signed leaf is not accepted as a trust anchor: `selfsigned_peer`)
  rel_ca = Path.join(rel_pg, "ca.pem")
  rel_ca_key = Path.join(rel_pg, "ca.key")
  rel_csr = Path.join(rel_pg, "csr.pem")
  rel_ext = Path.join(rel_pg, "ext.cnf")
  File.write!(rel_ext, "subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\n")

  for args <- [
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", rel_ca_key, "-out", rel_ca, "-days", "2", "-subj", "/CN=probe-ca", "-addext", "basicConstraints=critical,CA:TRUE"],
        ["req", "-newkey", "rsa:2048", "-nodes", "-keyout", rel_key, "-out", rel_csr, "-subj", "/CN=localhost"],
        ["x509", "-req", "-in", rel_csr, "-CA", rel_ca, "-CAkey", rel_ca_key, "-CAcreateserial", "-out", rel_cert, "-days", "2", "-extfile", rel_ext]
      ] do
    {out_ssl, code_ssl} = rel_run.("openssl", args, [])
    if code_ssl != 0, do: (IO.puts(out_ssl); halt.(1, "FAIL (release): openssl #{hd(args)} failed."))
  end

  File.chmod!(rel_key, 0o600)

  {out_init, code_init} = rel_run.(rel_initdb, ["-D", rel_data, "-U", rel_user, "--auth=trust", "-E", "UTF8", "--no-locale"], [])
  if code_init != 0, do: (IO.puts(out_init); halt.(1, "FAIL (release): initdb of the throwaway cluster failed."))

  File.write!(Path.join(rel_data, "postgresql.conf"), """

  listen_addresses = 'localhost'
  port = #{rel_port}
  unix_socket_directories = ''
  ssl = on
  ssl_cert_file = '#{rel_cert}'
  ssl_key_file = '#{rel_key}'
  fsync = off
  max_connections = 40
  """, [:append])

  # a server started on macOS from an environment with no locale stops at once ("postmaster became multithreaded")
  {out_start, code_start} = rel_run.(rel_pg_ctl, ["start", "-w", "-D", rel_data, "-l", Path.join(rel_pg, "pg.log")], env: [{"LC_ALL", "C"}])
  if code_start != 0, do: (IO.puts([out_start, File.read(Path.join(rel_pg, "pg.log")) |> elem(1) |> to_string()]); halt.(1, "FAIL (release): the throwaway cluster did not start."))

  rel_db = "#{rel_app}_release"
  rel_pgargs = ["-h", "localhost", "-p", Integer.to_string(rel_port), "-U", rel_user]
  {out_cdb, code_cdb} = rel_run.(rel_createdb, rel_pgargs ++ [rel_db], [])
  if code_cdb != 0, do: (IO.puts(out_cdb); halt.(1, "FAIL (release): createdb failed."))

  # the total row count of every table of every schema the app owns (partitions included): a refused command must leave it unchanged
  rel_rows = fn ->
    sql = "select coalesce(sum((xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', table_schema, table_name), false, true, '')))[1]::text::int), 0) from information_schema.tables where table_schema not in ('pg_catalog', 'information_schema') and table_type = 'BASE TABLE'"
    {out, 0} = rel_run.(rel_psql, rel_pgargs ++ ["-d", rel_db, "-Atc", sql], [])
    String.trim(out)
  end

  rel_keys = Path.join(scratch_parent, "release_keys")
  File.mkdir_p!(rel_keys)
  File.chmod!(rel_keys, 0o700)

  rel_env = fn extra ->
    base = [
      {"DATABASE_URL", "ecto://#{rel_user}@localhost:#{rel_port}/#{rel_db}"},
      {"DATABASE_SSL_CACERTFILE", rel_ca},
      {"DATABASE_SSL_VERIFY", nil},
      {"DATABASE_DIRECT_URL", nil},
      {"SECRET_KEY_BASE", prod_secret},
      {"PHX_HOST", "probe.example.test"},
      {"MAIL_PROVIDER", "none"},
      {"POSTMARK_SERVER_TOKEN", nil},
      {"MAIL_FROM", nil},
      {"SAMEN_KMS_KEY_DIR", rel_keys},
      {"MIX_ENV", nil}
    ]

    Enum.reduce(extra, base, fn {k, v}, acc -> List.keystore(acc, k, 0, {k, v}) end)
  end

  rel_eval = fn expr, extra -> rel_run.(rel_bin, ["eval", expr], env: rel_env.(extra), cd: scratch_parent) end

  rel_eval_stdin = fn expr, stdin, extra ->
    rel_run.("sh", ["-c", "printf '%s\\n' \"$REL_STDIN\" | \"$REL_BIN\" eval \"$REL_EXPR\""], env: rel_env.([{"REL_STDIN", stdin}, {"REL_BIN", rel_bin}, {"REL_EXPR", expr}] ++ extra), cd: scratch_parent)
  end

  rel_pw = fn out -> for l <- String.split(out, "\n"), String.starts_with?(l, "password: "), do: String.replace_prefix(l, "password: ", "") end
  rel_cmd = fn name, list -> "#{rel_mod}.Release.#{name}(#{inspect(list)})" end

  # the key store create, as the runbook documents it (the release evaluates config/runtime.exs, so the production variables are set)
  {out_k, code_k} = rel_eval.(~s|Samen.Kms.KeyDir.create_master_key!("#{rel_keys}")|, [])

  if code_k != 0 or not File.regular?(Path.join(rel_keys, "master.key")) do
    show.(out_k, [])
    halt.(1, "FAIL (release): `bin/#{rel_app} eval 'Samen.Kms.KeyDir.create_master_key!(...)'` did not create the key.")
  end

  {out_m, code_m} = rel_eval.("#{rel_mod}.Release.migrate", [])

  if code_m != 0 do
    show.(out_m, [])
    halt.(1, "FAIL (release): `bin/#{rel_app} eval #{rel_mod}.Release.migrate` failed (exit #{code_m}).")
  end

  IO.puts("FLAGSHIP: release — the key store create and `Release.migrate` ran from the release binary")

  # with SAMEN_KMS_KEY_DIR unset: refused before anything is written, the variable named, a non-zero exit
  rows_before = rel_rows.()
  {out_n, code_n} = rel_eval.(rel_cmd.("operator_create", ["refused@example.test"]), [{"SAMEN_KMS_KEY_DIR", nil}])
  rows_after = rel_rows.()

  if code_n == 0 or not (out_n =~ "SAMEN_KMS_KEY_DIR") or rel_pw.(out_n) != [] or rows_before != rows_after do
    show.(out_n, [])
    halt.(1, "FAIL (release): with SAMEN_KMS_KEY_DIR unset the command did not exit non-zero naming it with nothing written (exit #{code_n}, rows #{rows_before} -> #{rows_after}).")
  end

  IO.puts("FLAGSHIP: release — with SAMEN_KMS_KEY_DIR unset the operator command exits #{code_n}, names the variable and writes nothing (#{rows_after} rows)")

  # a key directory that is set and unusable: each exits non-zero naming the cause and writes nothing, through the binary
  rel_release_root = Path.dirname(Path.dirname(rel_bin))
  rel_tmp_keys = Path.join(System.tmp_dir!(), "flagship_rel_tmp_keys_#{System.unique_integer([:positive])}")
  rel_open = Path.join(scratch_parent, "rel_open_keys")
  rel_nomaster = Path.join(scratch_parent, "rel_nomaster_keys")
  rel_in_release = Path.join(rel_release_root, "rel_keys_inside")

  for {dir, mode} <- [{rel_tmp_keys, 0o700}, {rel_open, 0o755}, {rel_nomaster, 0o700}, {rel_in_release, 0o700}] do
    File.mkdir_p!(dir)
    File.chmod!(dir, mode)
  end

  File.mkdir_p!(Path.join(rel_nomaster, "subjects"))
  File.chmod!(Path.join(rel_nomaster, "subjects"), 0o700)

  unusable = [
    {"a temporary directory", rel_tmp_keys, "is temporary storage"},
    {"a directory with mode 0755", rel_open, "has mode 0755"},
    {"a directory with no master.key", rel_nomaster, "has no master.key."},
    {"a directory inside the release", rel_in_release, "is inside the application's code root"}
  ]

  for {what, dir, cause} <- unusable do
    before = rel_rows.()
    {out_u, code_u} = rel_eval.(rel_cmd.("operator_create", ["unusable-#{System.unique_integer([:positive])}@example.test"]), [{"SAMEN_KMS_KEY_DIR", dir}])
    {out_c, code_c} = rel_eval.("Samen.Kms.assert_prod_adapter_ready!()", [{"SAMEN_KMS_KEY_DIR", dir}])

    if code_u == 0 or not String.contains?(out_u, cause) or rel_pw.(out_u) != [] or rel_rows.() != before or code_c == 0 or not String.contains?(out_c, cause) do
      show.(out_u <> out_c, [])
      halt.(1, "FAIL (release): with #{what} as SAMEN_KMS_KEY_DIR the command (exit #{code_u}) or the key-store check (exit #{code_c}) did not refuse naming the cause with nothing written.")
    end
  end

  # the read-only health check the incident runbook names: `:ok` for the usable directory, the cause for one without master.key
  status_expr = "IO.puts(inspect(Samen.Kms.store_status()))"
  rows_s = rel_rows.()
  {st_ok, st_ok_code} = rel_eval.(status_expr, [])
  {st_bad, st_bad_code} = rel_eval.(status_expr, [{"SAMEN_KMS_KEY_DIR", rel_nomaster}])

  if st_ok_code != 0 or not (st_ok =~ ~r/^:ok$/m) or st_bad_code != 0 or not (st_bad =~ "master_missing") or rel_rows.() != rows_s do
    show.(st_ok <> st_bad, [])
    halt.(1, "FAIL (release): `Samen.Kms.store_status()` did not answer :ok for the usable directory and master_missing without master.key, or wrote a row.")
  end

  File.rm_rf!(rel_tmp_keys)
  File.rm_rf!(rel_in_release)
  {_, code_ready} = rel_eval.("Samen.Kms.assert_prod_adapter_ready!()", [])
  {out_unset, code_unset} = rel_eval.("Samen.Kms.assert_prod_adapter_ready!()", [{"SAMEN_KMS_KEY_DIR", nil}])

  if code_ready != 0 or code_unset == 0 or not (out_unset =~ "SAMEN_KMS_KEY_DIR") do
    show.(out_unset, [])
    halt.(1, "FAIL (release): `eval 'Samen.Kms.assert_prod_adapter_ready!()'` did not return with a usable directory (exit #{code_ready}) and refuse naming the variable without one (exit #{code_unset}).")
  end

  IO.puts("FLAGSHIP: release — a temporary directory, a 0755 directory, one with no master.key and one inside the release each make the command and the key-store check exit non-zero naming the cause, writing nothing; the check returns with the usable directory")

  # the operator, the same address again, the account, the same address again, the account with a password on stdin
  {o1, c1} = rel_eval.(rel_cmd.("operator_create", ["rel-operator@example.test"]), [])
  {o2, c2} = rel_eval.(rel_cmd.("operator_create", ["rel-operator@example.test"]), [])
  {a1, d1} = rel_eval.(rel_cmd.("account_create", ["rel-made@example.test", "--org", "Acme"]), [])
  {a2, d2} = rel_eval.(rel_cmd.("account_create", ["rel-made@example.test", "--org", "Acme"]), [])
  {s1, e1} = rel_eval_stdin.(rel_cmd.("account_create", ["rel-stdin@example.test", "--password-stdin"]), "a release stdin password", [])

  rel_secrets = ["a release stdin password" | Enum.flat_map([o1, a1], rel_pw)]

  case {rel_pw.(o1), rel_pw.(a1)} do
    {[op_pw], [ac_pw]} when c1 == 0 and d1 == 0 and byte_size(op_pw) >= 20 and byte_size(ac_pw) >= 20 ->
      :persistent_term.put({:flagship_probe, :rel_pws}, {op_pw, ac_pw})

    _ ->
      show.(o1 <> a1, rel_secrets)
      halt.(1, "FAIL (release): the operator or the account create did not print one generated password (exits #{c1}, #{d1}).")
  end

  if c2 != 0 or not (o2 =~ "is already an operator") or rel_pw.(o2) != [] or d2 != 1 or not (a2 =~ "already has an account") or
       rel_pw.(a2) != [] or e1 != 0 or s1 =~ "a release stdin password" do
    show.(o2 <> a2 <> s1, rel_secrets)
    halt.(1, "FAIL (release): the second runs or the stdin form did not behave as declared (exits #{c2}, #{d2}, #{e1}).")
  end

  IO.puts("FLAGSHIP: release — operator_create and account_create each print one generated password; a second run says the address exists (exit 0 / 1) and prints none; the stdin form prints none")

  # a person joins the organisation the account command made, by its id (the command gives it no slug); again; and an
  # organisation nobody has
  rel_sql = fn sql -> rel_run.(rel_psql, rel_pgargs ++ ["-d", rel_db, "-Atc", sql], []) |> elem(0) |> String.trim() end
  [rel_org_table] = rel_sql.("select table_name from information_schema.tables where table_schema = 'public' and table_name ~ '^[a-z]+_org$'") |> String.split("\n")
  rel_org_col = String.replace_suffix(rel_org_table, "_org", "")
  acme = rel_sql.("select #{rel_org_col}_id from #{rel_org_table} where #{rel_org_col}_name = 'Acme'")
  {m1, f1} = rel_eval.(rel_cmd.("member_add", ["rel-member@example.test", "--org", acme, "--role", "member"]), [])
  {m2, f2} = rel_eval.(rel_cmd.("member_add", ["rel-member@example.test", "--org", acme, "--role", "member"]), [])
  {m3, f3} = rel_eval.(rel_cmd.("member_add", ["rel-other@example.test", "--org", "no-such-org", "--role", "member"]), [])

  if f1 != 0 or length(rel_pw.(m1)) != 1 or f2 != 0 or not (m2 =~ "is already a member") or rel_pw.(m2) != [] or f3 != 1 or
       not (m3 =~ "no organisation has that slug or id") do
    show.(m1 <> m2 <> m3, rel_secrets ++ rel_pw.(m1))
    halt.(1, "FAIL (release): member_add did not add one member, say so the second time and refuse an unknown organisation (exits #{f1}, #{f2}, #{f3}).")
  end

  IO.puts("FLAGSHIP: release — member_add adds a person to an organisation by its id, says so the second time, and refuses an organisation nobody has")

  # a user whose row lost its sign-in (what the users of an app without sign-in are) gets it back by the address in the profile
  [rel_user_table] = rel_sql.("select table_name from information_schema.tables where table_schema = 'public' and table_name ~ '^[a-z]+_user$'") |> String.split("\n")
  usr = String.replace_suffix(rel_user_table, "_user", "")
  rel_member = rel_sql.("update #{rel_user_table} set #{usr}_credential_id = null where #{usr}_id = (select #{usr}_id from #{rel_user_table} where #{usr}_org_id = '#{acme}' order by #{usr}_inserted_at desc, #{usr}_id limit 1) returning #{usr}_id") |> String.split("\n") |> hd()
  linked = fn -> rel_sql.("select count(*) from #{rel_user_table} where #{usr}_id = '#{rel_member}' and #{usr}_credential_id is not null") end
  {k0, g0} = rel_eval.(rel_cmd.("account_connect", ["nobody@example.test", "--org", acme, "--apply"]), [])
  {k1, g1} = rel_eval.(rel_cmd.("account_connect", ["rel-member@example.test", "--org", acme]), [])
  dry_linked = linked.()
  {k2, g2} = rel_eval.(rel_cmd.("account_connect", ["rel-member@example.test", "--org", acme, "--apply"]), [])

  if g0 != 1 or not (k0 =~ "no user of that organisation matches") or g1 != 0 or not (k1 =~ rel_member) or dry_linked != "0" or g2 != 0 or
       not (k2 =~ "connected: ") or linked.() != "1" or Enum.any?([k0, k1, k2], &(&1 =~ "@example.test")) do
    show.(k0 <> k1 <> k2, rel_secrets)
    halt.(1, "FAIL (release): account_connect did not refuse an address nobody has, name the user in a dry run and connect it (exits #{g0}, #{g1}, #{g2}).")
  end

  IO.puts("FLAGSHIP: release — account_connect refuses an address nobody has, names the user in a dry run without a change, and connects it with --apply")

  {op_pw, ac_pw} = :persistent_term.get({:flagship_probe, :rel_pws})
  :persistent_term.erase({:flagship_probe, :rel_pws})

  # the other two commands, from the same binary: a new password for the account made above, and the demo account
  {p1, f1} = rel_eval.(rel_cmd.("account_password", ["rel-made@example.test"]), [])
  {p2, f2} = rel_eval.(rel_cmd.("account_password", ["rel-nobody@example.test"]), [])
  {m1, g1} = rel_eval.(rel_cmd.("demo_account", []), [])
  {m2, g2} = rel_eval.(rel_cmd.("demo_account", []), [])

  new_pw =
    case rel_pw.(p1) do
      [pw] when f1 == 0 and byte_size(pw) >= 20 -> pw
      _ -> show.(p1, rel_secrets); halt.(1, "FAIL (release): `Release.account_password` did not print one generated password (exit #{f1}).")
    end

  demo_pw =
    case rel_pw.(m1) do
      [pw] when g1 == 0 and byte_size(pw) >= 20 -> pw
      _ -> show.(m1, rel_secrets); halt.(1, "FAIL (release): `Release.demo_account` did not print one generated password (exit #{g1}).")
    end

  # the password on standard input: a new operator, and a new password for an existing account (the old one is refused)
  {so1, sc1} = rel_eval_stdin.(rel_cmd.("operator_create", ["rel-op-stdin@example.test", "--password-stdin"]), "an operator stdin password", [])
  {sp1, sd1} = rel_eval_stdin.(rel_cmd.("account_password", ["rel-stdin@example.test", "--password-stdin"]), "a second stdin password", [])

  rel_all = [new_pw, demo_pw, op_pw, ac_pw, "an operator stdin password", "a second stdin password" | rel_secrets]

  if sc1 != 0 or so1 =~ "an operator stdin password" or rel_pw.(so1) != ["the one read from standard input"] or sd1 != 0 or sp1 =~ "a second stdin password" or rel_pw.(sp1) != ["the one read from standard input"] do
    show.(so1 <> sp1, rel_all)
    halt.(1, "FAIL (release): operator_create or account_password with --password-stdin did not behave as declared (exits #{sc1}, #{sd1}).")
  end

  if f2 != 1 or not (p2 =~ "no account has that address") or rel_pw.(p2) != [] or g2 != 0 or not (m1 =~ "before real use") or
       not (m2 =~ "exists") or rel_pw.(m2) != [] do
    show.(p2 <> m1 <> m2, rel_all)
    halt.(1, "FAIL (release): account_password for an unknown address or demo_account did not behave as declared (exits #{f2}, #{g2}).")
  end

  IO.puts("FLAGSHIP: release — account_password prints a new password (an unknown address exits 1); demo_account prints one and says so in production, a second run says it exists")

  rel_signin = """
  Samen.Identity.AccountBoot.start!(:#{rel_app}, #{rel_mod}.Repo)
  mods = %{credential: Samen.Scopes.Identity.Credential}

  for {e, p, want} <- [
        {"rel-operator@example.test", System.fetch_env!("PW_OP"), true},
        {"rel-made@example.test", System.fetch_env!("PW_AC"), false},
        {"rel-made@example.test", System.fetch_env!("PW_NEW"), true},
        {"demo@example.com", System.fetch_env!("PW_DEMO"), true},
        {"rel-stdin@example.test", "a release stdin password", false},
        {"rel-stdin@example.test", "a second stdin password", true},
        {"rel-op-stdin@example.test", "an operator stdin password", true},
        {"rel-made@example.test", System.fetch_env!("PW_OP"), false}
      ] do
    case {Samen.Identity.SignIn.authenticate(e, p, mods), want} do
      {{:ok, _}, true} -> :ok
      {{:error, _}, false} -> :ok
      other -> IO.puts("RELSIGNIN-FAIL " <> inspect(other, limit: 3)); System.halt(1)
    end
  end

  IO.puts("RELSIGNIN-OK")
  """

  {out_si, code_si} = rel_eval.(rel_signin, [{"PW_OP", op_pw}, {"PW_AC", ac_pw}, {"PW_NEW", new_pw}, {"PW_DEMO", demo_pw}])

  if code_si != 0 or not (out_si =~ "RELSIGNIN-OK") do
    show.(out_si, rel_all)
    halt.(1, "FAIL (release): a password the release printed did not sign in (or a wrong one did).")
  end

  IO.puts("FLAGSHIP: release — every printed password signs in; the replaced password and a password of another account do not")

  # The database and its key store belong together, from the release binary: the first account bound the database; another
  # valid key directory is refused by name (and nothing is written); on a database with no binding row `Release.kms_bind`
  # prints the count to pass, refuses another one and binds on the exact one.
  rel_psql_value = fn sql ->
    {out, 0} = rel_run.(rel_psql, rel_pgargs ++ ["-d", rel_db, "-Atc", sql], [])
    String.trim(out)
  end

  rel_bound = rel_psql_value.("select substr(store_id, 1, 8) from kms_store_binding")

  if not Regex.match?(~r/\A[0-9a-f]{8}\z/, rel_bound) do
    halt.(1, "FAIL (release binding): the first account of the release did not bind the database (kms_store_binding holds #{inspect(rel_bound)}).")
  end

  rel_other = Path.join(scratch_parent, "release_keys_other")
  File.mkdir_p!(rel_other)
  File.chmod!(rel_other, 0o700)
  {out_ro, code_ro} = rel_eval.(~s|Samen.Kms.KeyDir.create_master_key!("#{rel_other}")|, [])
  if code_ro != 0, do: (IO.puts(out_ro); halt.(1, "FAIL (release binding): could not create the second key directory."))

  rows_before_mismatch = rel_rows.()
  {out_mm, code_mm} = rel_eval.(rel_cmd.("account_create", ["rel-mismatch@example.test"]), [{"SAMEN_KMS_KEY_DIR", rel_other}])
  {out_mb, code_mb} = rel_eval.(rel_cmd.("kms_bind", ["--count", "1"]), [{"SAMEN_KMS_KEY_DIR", rel_other}])

  if code_mm == 0 or not (out_mm =~ "belongs to another database") or not (out_mm =~ rel_bound) or not (out_mm =~ "SAMEN_KMS_KEY_DIR") or
       code_mb == 0 or not (out_mb =~ rel_bound) or rel_rows.() != rows_before_mismatch do
    show.(out_mm <> out_mb, [])
    halt.(1, "FAIL (release binding): a release command against another valid key directory was not refused by name with nothing written.")
  end

  {out_b0, code_b0} = rel_eval.(rel_cmd.("kms_bind", []), [])
  {out_b1, code_b1} = rel_eval.(rel_cmd.("kms_bind", ["--count", "1"]), [])
  live_rel = rel_psql_value.("select count(distinct subject_id) from pii_vault where state = 'active'")

  if code_b0 != 0 or not (out_b0 =~ "already bound") or code_b1 != 0 or not (out_b1 =~ "already bound to this key store (#{rel_bound})") do
    show.(out_b0 <> out_b1, [])
    halt.(1, "FAIL (release binding): `Release.kms_bind` on a bound database did not say it is already bound (exit 0), with or without --count.")
  end

  _ = rel_psql_value.("delete from kms_store_binding")
  {out_u0, code_u0} = rel_eval.(rel_cmd.("kms_bind", []), [])
  {out_u1, code_u1} = rel_eval.(rel_cmd.("kms_bind", ["--count", "#{String.to_integer(live_rel) + 1}"]), [])
  {out_u2, code_u2} = rel_eval.(rel_cmd.("kms_bind", ["--count", live_rel]), [])
  after_rows = rel_psql_value.("select substr(store_id, 1, 8) from kms_store_binding")

  if code_u0 != 1 or not (out_u0 =~ "kms_bind([\"--count\", \"#{live_rel}\"])") or code_u1 != 1 or not (out_u1 =~ "the count must match") or code_u2 != 0 or
       not (out_u2 =~ "bound this database to the key store #{rel_bound}") or after_rows != rel_bound do
    show.(out_u0 <> out_u1 <> out_u2, [])
    halt.(1, "FAIL (release binding): `Release.kms_bind` on an unbound database did not print the exact line, refuse another count and bind on the exact one.")
  end

  IO.puts("FLAGSHIP: release binding — the first account bound the database (#{rel_bound}); another valid key directory is refused by name (account_create and kms_bind exit non-zero, no row written); on an unbound database `Release.kms_bind([])` prints the exact line, a wrong count exits 1, `--count #{live_rel}` binds")

  # The key store commands from the same binary. On the healthy store the report lists nothing as lost; a subject whose
  # key file is removed from this probe's own key directory while its data is live is listed, with the release-form line;
  # a wrong count, another set or a missing argument exit 1 and change nothing; the exact line records it; the same set
  # is refused afterwards.
  {kr0, kc0} = rel_eval.(rel_cmd.("kms_report", []), [])

  if kc0 != 0 or not (kr0 =~ "key store: healthy") or not (kr0 =~ "subjects whose key is missing while their data is live: 0") or kr0 =~ "bin/#{rel_app} eval" do
    show.(kr0, rel_all)
    halt.(1, "FAIL (release kms): `Release.kms_report` did not report a healthy key store with no subject lost (exit #{kc0}).")
  end

  rel_lost = "flagship-rel-lost-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  rel_lost_script = """
  Samen.Identity.AccountBoot.start!(:#{rel_app}, #{rel_mod}.Repo)
  {:ok, _} = Samen.Vault.store_field("#{rel_lost}", :pii_email, :emails, "rel-lost@example.test", #{rel_mod}.Repo)
  IO.puts("RELLOST-OK")
  """

  {rl_out, rl_code} = rel_eval.(rel_lost_script, [])

  if rl_code != 0 or not (rl_out =~ "RELLOST-OK") do
    show.(rl_out, rel_all)
    halt.(1, "FAIL (release kms): could not store a vaulted field for the lost-key subject.")
  end

  {kr1, kc1} = rel_eval.(rel_cmd.("kms_report", []), [])
  rel_lost_dek = Path.join([rel_keys, "subjects", rel_lost <> ".dek"])

  if kc1 != 0 or kr1 =~ rel_lost or not File.regular?(rel_lost_dek) do
    show.(kr1, rel_all)
    halt.(1, "FAIL (release kms): the report listed a subject whose key file is present, or the key file was not written.")
  end

  File.rm!(rel_lost_dek)
  {kr2, kc2} = rel_eval.(rel_cmd.("kms_report", []), [])

  line_re = ~r/bin\/#{rel_app} eval '#{rel_mod}\.Release\.kms_accept_lost_keys\(\["--count", "(\d+)", "--set", "([0-9a-f]{12})"\]\)'/

  {rel_count, rel_set} =
    case Regex.run(line_re, kr2, capture: :all_but_first) do
      [n, d] when kc2 == 0 -> {n, d}
      _ -> show.(kr2, rel_all); halt.(1, "FAIL (release kms): the report did not print the release-form accept_lost_keys line with its count and set.")
    end

  if not (kr2 =~ rel_lost) or kr2 =~ "rel-lost@example.test" or kr2 =~ "mix #{rel_app}" do
    show.(kr2, rel_all)
    halt.(1, "FAIL (release kms): the report did not list the subject whose key file is gone by id only, in the release form.")
  end

  rows_k = rel_rows.()
  {kw, kwc} = rel_eval.(rel_cmd.("kms_accept_lost_keys", ["--count", "0", "--set", rel_set]), [])
  {ks, ksc} = rel_eval.(rel_cmd.("kms_accept_lost_keys", ["--count", rel_count, "--set", "000000000000"]), [])
  {kn, knc} = rel_eval.(rel_cmd.("kms_accept_lost_keys", []), [])
  {kx, kxc} = rel_eval.(rel_cmd.("kms_reshred", ["--count", "5", "--set", rel_set]), [])

  if kwc != 1 or not (kw =~ "nothing was changed") or not (kw =~ rel_lost) or ksc != 1 or not (ks =~ "nothing was changed") or knc != 1 or
       not (kn =~ rel_lost) or kxc != 1 or not (kx =~ "nothing was changed") or rel_rows.() != rows_k or
       not (kw =~ ~s|kms_accept_lost_keys(["--count", "#{rel_count}", "--set", "#{rel_set}"])|) do
    show.(kw <> ks <> kn <> kx, rel_all)
    halt.(1, "FAIL (release kms): a wrong count, another set, a missing argument or a reshred with nothing to shred was not refused with the exact release-form line and nothing written.")
  end

  {ka, kac} = rel_eval.(rel_cmd.("kms_accept_lost_keys", ["--count", rel_count, "--set", rel_set]), [])
  {ka2, ka2c} = rel_eval.(rel_cmd.("kms_accept_lost_keys", ["--count", rel_count, "--set", rel_set]), [])
  {kr3, kc3} = rel_eval.(rel_cmd.("kms_report", []), [])

  if kac != 0 or not (ka =~ "recorded #{rel_count} subject key") or ka2c != 1 or not (ka2 =~ "nothing was changed") or kc3 != 0 or
       not (kr3 =~ "subject keys recorded lost: #{rel_count}") or not (kr3 =~ "subjects whose key is missing while their data is live: 0") or File.exists?(rel_lost_dek) do
    show.(ka <> ka2 <> kr3, rel_all)
    halt.(1, "FAIL (release kms): the exact line did not record the loss, or the same set was accepted again, or a key was created.")
  end

  IO.puts("FLAGSHIP: release kms — Release.kms_report listed the subject whose key file was removed (ids only) with the release-form line; a wrong count, another set, a missing argument and a reshred of nothing exit 1 and change nothing; `kms_accept_lost_keys --count #{rel_count} --set #{rel_set}` recorded it; the same line then computes 0 and is refused; no key was created")

  # After a database restore: a list names an erasure this database does not hold; the release applies it (the real erasure,
  # with the application not started), and says so.
  rel_list = Path.join(rel_dir, "erasures.tsv")
  {kl, klc} = rel_eval.(rel_cmd.("kms_erasure_list", ["--out", rel_list]), [])
  list_digest = :crypto.hash(:sha256, rel_lost) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  rel_named = Path.join(rel_dir, "named.tsv")
  File.write!(rel_named, "samen-erasures\t1\t-\n#{rel_lost}\tshredded\t2099-01-01T00:00:00.000000Z\t-\nend\t1\t#{list_digest}\n")
  {kd, kdc} = rel_eval.(rel_cmd.("kms_after_restore", ["--from-list", rel_named]), [])
  {kd2, kd2c} = rel_eval.(rel_cmd.("kms_after_restore", ["--from-list", rel_named, "--count", "1", "--set", list_digest]), [])

  if klc != 0 or not (kl =~ "erasure(s) on record") or not (File.read!(rel_list) =~ "samen-erasures\t1\t") or kdc != 1 or
       not (kd =~ ~s|bin/#{rel_app} eval '#{rel_mod}.Release.kms_after_restore(["--count", "1", "--set", "#{list_digest}", "--from-list", "#{rel_named}"])'|) or
       kd2c != 0 or not (kd2 =~ "applied the erasure of 1 subject(s) again") do
    show.(kl <> kd <> kd2, rel_all)
    halt.(1, "FAIL (release after restore): kms_erasure_list did not write a list, or kms_after_restore did not print the exact release-form line and then apply the one erasure the list names.")
  end

  IO.puts("FLAGSHIP: release after restore — Release.kms_erasure_list wrote the erasures on record; Release.kms_after_restore printed the exact line for the one erasure a list names (exit 1, nothing changed) and applied it with that line")

  {_, 0} = :persistent_term.get({:flagship_probe, :stop_release_pg}).()
  :persistent_term.erase({:flagship_probe, :stop_release_pg})
  File.rm_rf!(rel_pg)
  File.rm_rf!(rel_dir)
  IO.puts("FLAGSHIP: release — the throwaway cluster is stopped; phase took #{Float.round((System.monotonic_time(:millisecond) - rel_t0) / 1000, 1)}s")

  end

  if phase?.(:sabotage_a) do
  # --- 3. SABOTAGE (a): delete a `show_fields` entry → api_contract MUST flip ----------
  vertical = Path.join(app_dir, "lib/#{otp_app}/vertical.ex")
  vertical_pristine = File.read!(vertical)

  show_anchor = "show_fields([:id, :name, :segment])"

  unless String.contains?(vertical_pristine, show_anchor) do
    halt.(1, "FAIL: could not find the `show_fields` allowlist to sabotage in #{vertical}.")
  end

  sabotaged_vertical =
    String.replace(vertical_pristine, show_anchor, "show_fields([:id, :name])")

  File.write!(vertical, sabotaged_vertical)

  # Re-run ci.sh WITHOUT re-dumping the api_contract snapshot: the committed snapshot still
  # lists `segment`, the recompiled resource no longer serves it → structural break → fail.
  {sab_a_out, sab_a_code} = run_gate.()
  IO.puts("\nsabotage (a) — dropped :segment from show_fields:")
  IO.puts("  gate exit: #{sab_a_code}  (MUST be non-zero — api_contract structural break)")

  if sab_a_code == 0 do
    IO.puts(sab_a_out)
    halt.(1, "FAIL: gate STILL PASSED after de-allowlisting an API field — api_contract is a TAUTOLOGY.")
  end

  unless String.contains?(last_step.(sab_a_out), "api_contract") do
    IO.puts(sab_a_out)

    halt.(
      1,
      "FAIL: gate failed under sabotage (a) but NOT at the api_contract step " <>
        "(last step reached: #{inspect(last_step.(sab_a_out))} — wrong flip)."
    )
  end

  # Revert byte-exact; the committed snapshot already matches the pristine resource → green.
  File.write!(vertical, vertical_pristine)

  if File.read!(vertical) != vertical_pristine do
    halt.(1, "FAIL: sabotage (a) revert was not byte-exact.")
  end

  {rev_a_out, rev_a_code} = run_gate.()
  IO.puts("  revert gate exit: #{rev_a_code}  (MUST be 0 — green again)")

  if rev_a_code != 0 do
    IO.puts(rev_a_out)
    halt.(1, "FAIL: sabotage (a) revert did not restore the gate to green.")
  end

  IO.puts("FLAGSHIP: sabotage (a) CONFIRMED — api_contract flipped on a de-allowlisted field, recovered.")

  end

  if phase?.(:sabotage_b) do
  # --- 4. SABOTAGE (b): drop `db_statement: :disabled` → no_plaintext_pii MUST flip ----
  config = Path.join(app_dir, "config/config.exs")
  config_pristine = File.read!(config)

  db_anchor = "config :#{otp_app}, :opentelemetry_ecto, db_statement: :disabled"

  unless String.contains?(config_pristine, db_anchor) do
    halt.(1, "FAIL: could not find the observability db_statement config to sabotage in #{config}.")
  end

  # Comment the line out (drop the un-forgettable posture) — the OTel-Ecto dep is still
  # present, so the LogTelemetry tier now sees an unproven SQL-text surface → violation.
  sabotaged_config =
    String.replace(config_pristine, db_anchor, "# (sabotage) " <> db_anchor)

  File.write!(config, sabotaged_config)

  {sab_b_out, sab_b_code} = run_gate.()
  IO.puts("\nsabotage (b) — dropped db_statement: :disabled from observability config:")
  IO.puts("  gate exit: #{sab_b_code}  (MUST be non-zero — no_plaintext_pii LogTelemetry flip)")

  if sab_b_code == 0 do
    IO.puts(sab_b_out)
    halt.(1, "FAIL: gate STILL PASSED with SQL-text recording unproven — no_plaintext_pii is a TAUTOLOGY.")
  end

  unless String.contains?(last_step.(sab_b_out), "no_plaintext_pii") do
    IO.puts(sab_b_out)

    halt.(
      1,
      "FAIL: gate failed under sabotage (b) but NOT at the no_plaintext_pii step " <>
        "(last step reached: #{inspect(last_step.(sab_b_out))} — wrong flip)."
    )
  end

  File.write!(config, config_pristine)

  if File.read!(config) != config_pristine do
    halt.(1, "FAIL: sabotage (b) revert was not byte-exact.")
  end

  {rev_b_out, rev_b_code} = run_gate.()
  IO.puts("  revert gate exit: #{rev_b_code}  (MUST be 0 — green again)")

  if rev_b_code != 0 do
    IO.puts(rev_b_out)
    halt.(1, "FAIL: sabotage (b) revert did not restore the gate to green.")
  end

  IO.puts("FLAGSHIP: sabotage (b) CONFIRMED — no_plaintext_pii flipped on a dropped db_statement, recovered.")

  end

  # Exactly the declared phases ran, in order: a phase that was skipped, or guarded by a name no part declares, fails here.
  t_end = System.monotonic_time(:millisecond)
  ran = Process.get(:flagship_phases) |> Enum.reverse()

  if Enum.map(ran, &elem(&1, 0)) != wanted_phases do
    halt.(1, "FAIL: part #{part} declares the phases #{inspect(wanted_phases)} but ran #{inspect(Enum.map(ran, &elem(&1, 0)))}.")
  end

  for {{name, from}, to} <- Enum.zip(ran, (ran |> Enum.drop(1) |> Enum.map(&elem(&1, 1))) ++ [t_end]) do
    IO.puts("FLAGSHIP PHASE: #{name} took #{Float.round((to - from) / 1000, 1)}s")
  end

  if part == "all" do
  IO.puts("\nRESULT: FLAGSHIP PROBE CONFIRMED (AC-X-1) — `mix samen.gen.app` emitted a RUNNING")
  IO.puts("product (web + api + seeds + observability) that, with ZERO hand-edits: passed its")
  IO.puts("full ci.sh (verifier gate + generated tests + all red-paths), seeded vault-aware via")
  IO.puts("`mix #{otp_app}.seed`, booted + served /healthz + the framework LiveViews + the")
  IO.puts("bounded deny-by-default JSON:API over real HTTP; and BOTH new sabotages (API")
  IO.puts("allowlist, observability db_statement) flipped the gate and reverted byte-exact.")
  else
    IO.puts("\nRESULT: FLAGSHIP PROBE part #{part} CONFIRMED — phases #{Enum.join(wanted_phases, ", ")} passed; the other parts are steps of their own (AC-X-1 holds when every part passes).")
  end

  IO.puts("Total probe runtime: #{Float.round((t_end - t0) / 1000, 1)}s. Zero scratch residue.")

  cleanup.()
rescue
  e ->
    cleanup.()
    IO.puts("FAIL: flagship probe crashed before completion: #{Exception.message(e)}")
    IO.puts(Exception.format(:error, e, __STACKTRACE__))
    System.halt(1)
end
