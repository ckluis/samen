defmodule Samen.Gen.TemplatesParityTest do
  @moduledoc """
  BYTE-PARITY ORACLE for the `Samen.Gen.Templates` externalization refactor.

  The templated file set (`Samen.Gen.Templates.files/4`, piped through
  `Samen.Gen.App.render/2`) must be BYTE-FOR-BYTE identical before and after the emitter
  bodies are moved out of the god-file into `priv/templates/*.eex`. This test renders every
  emitted file for representative configurations (headless, web, web+api,
  web+api+deploy), two of them on the managed key store (`--key-store database`), and a `--modules` web variant (which exercises
  `home_live.ex`, the non-empty router mount seams and `--billing`), and asserts each rendered byte-string equals a frozen golden
  fixture captured from the PRE-refactor code.

  Golden fixtures live under `test/fixtures/templates_golden/<set>/<rendered_path>` and are
  committed with this test. To (re)capture them from the CURRENT code:

      SAMEN_UPDATE_GOLDEN=1 mix test test/templates_parity_test.exs

  The bindings are the REAL `Samen.Gen.App.bindings/1` of specs built via
  `Samen.Gen.App.build_spec/1` — which derives all abbrevs purely from the prefix and touches
  NEITHER the abbrev registry NOR the filesystem, so this test is hermetic and side-effect
  free. `target: Samen.Gen.App.default_target()` makes the `samen_core`/`samen_web` dep paths
  resolve to the stable `../samen_core` / `../samen_web`, so the golden is machine-independent.
  """
  import Samen.VaultTokenAssert
  use ExUnit.Case, async: true

  alias Samen.Gen.App
  alias Samen.Gen.Templates

  @golden_root Path.join([__DIR__, "fixtures", "templates_golden"])
  # beside it, because these sets are not whole apps (`golden_files/1`) and other tests read every set of the first one as one
  @golden_database_root Path.join([__DIR__, "fixtures", "templates_golden_database"])
  @golden_tag_root Path.join([__DIR__, "fixtures", "templates_golden_tag"])

  # The mountable `--modules` surfaces (mirrors `Samen.Gen.App`'s private @mountable_modules)
  # — used only to decide whether the `home_live.ex` menu landing rides, exactly as
  # `Samen.Gen.App.files/1` does.
  @mountable [:files, :search, :csv, :settings]

  # {set_label, build_spec opts}. Fixed module/prefix/abbrev so the golden is deterministic.
  defp specs do
    base = [module: "Acme", prefix: "ac", abbrev: "acm", target: App.default_target()]

    [
      {"headless", Keyword.merge(base, web: false, api: false)},
      {"web", Keyword.merge(base, web: true, api: false)},
      {"web_api", Keyword.merge(base, web: true, api: true)},
      {"web_api_deploy", Keyword.merge(base, web: true, api: true, deploy: true)},
      {"web_api_modules",
       Keyword.merge(base, web: true, api: true, modules: "files,search,csv,settings,billing,chat", billing: "stripe")},
      {"headless_database", Keyword.merge(base, web: false, api: false, key_store: "database")},
      {"web_api_deploy_database", Keyword.merge(base, web: true, api: true, deploy: true, key_store: "database")},
      {"web_api_deploy_tag", Keyword.merge(base, web: true, api: true, deploy: true, tag: "v1.0.0", repo: "https://example.test/samen.git")}
    ]
  end

  # Mirror of `Samen.Gen.App.files/1` (private): the base Templates set for the spec's
  # (web?, api?, deploy?), plus the `home_live.ex` landing IFF the web layer is on and at
  # least one mountable surface was selected, plus the files of the payment provider.
  defp file_set(%App{web?: web?, api?: api?, deploy?: deploy?, modules: mods, billing: billing, key_store: key_store, tag: tag}) do
    home = if web? and Enum.any?(mods, &(&1 in @mountable)), do: [{"lib/<%= otp_app %>_web/home_live.ex", Templates.home_live_ex()}], else: []
    Templates.files(web?, api?, deploy?, key_store, if(tag, do: :tag, else: :path)) ++ home ++ Templates.payment_files(billing)
  end

  # %{set_label => %{rendered_path => rendered_content}} for the CURRENT code.
  defp render_all do
    for {label, opts} <- specs(), into: %{} do
      s = App.build_spec(opts)
      b = App.bindings(s)

      rendered =
        for {path_tmpl, content_tmpl} <- file_set(s), into: %{} do
          {App.render(path_tmpl, b), App.render(content_tmpl, b)}
        end

      {label, rendered}
    end
  end

  # What the goldens hold: an app on the managed key store is compared with the same app on the file store, and an app that takes Samen by
  # its tag with the same app by path, so its golden set is the files that differ from that one, and a change that reaches both has one golden to change.
  defp golden_files(actual) do
    for {set, files} <- actual, into: %{} do
      case String.replace(set, ~r/_(database|tag)$/, "") do
        ^set -> {set, files}
        same -> {set, Map.reject(files, fn {rel, content} -> actual[same][rel] == content end)}
      end
    end
  end

  # Golden files carry a `.golden` suffix so ExUnit does NOT try to compile the emitted
  # `*_test.exs` fixtures (they `use Acme.DataCase`, which only exists in a generated app).
  defp golden_path(set, rel) do
    root =
      cond do
        String.ends_with?(set, "_database") -> @golden_database_root
        String.ends_with?(set, "_tag") -> @golden_tag_root
        true -> @golden_root
      end

    Path.join([root, set, rel]) <> ".golden"
  end

  defp write_golden(actual) do
    File.rm_rf!(@golden_root)
    File.rm_rf!(@golden_database_root)
    File.rm_rf!(@golden_tag_root)

    for {set, files} <- actual, {rel, content} <- files do
      dest = golden_path(set, rel)
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, content)
    end
  end

  test "every emitted file is byte-identical to the frozen golden fixture" do
    actual = golden_files(render_all())

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      write_golden(actual)
      IO.puts("\n[golden captured] #{@golden_root}")
    end

    assert File.dir?(@golden_root),
           "golden fixtures missing — capture first with SAMEN_UPDATE_GOLDEN=1"

    # 1. Every rendered file matches its golden byte-for-byte.
    for {set, files} <- actual, {rel, content} <- files do
      gp = golden_path(set, rel)

      assert File.exists?(gp), "no golden fixture for #{set}/#{rel} (re-capture golden)"
      assert File.read!(gp) == content, "byte drift in #{set}/#{rel}"
    end

    # 2. Set parity: no golden file is orphaned (a removed/renamed emitter would leave one).
    actual_keys =
      for {set, files} <- actual, {rel, _} <- files, into: MapSet.new(), do: {set, rel}

    golden_keys =
      for root <- [@golden_root, @golden_database_root],
          path <- Path.wildcard(Path.join(root, "**/*.golden"), match_dot: true),
          File.regular?(path),
          into: MapSet.new() do
        rel = Path.relative_to(path, root)
        [set | rest] = Path.split(rel)
        {set, Path.join(rest) |> String.replace_suffix(".golden", "")}
      end

    assert MapSet.difference(golden_keys, actual_keys) |> MapSet.to_list() == [],
           "orphaned golden fixtures (an emitter was removed/renamed without re-capture)"
  end

  # `render/2` leaves a key without a binding as written, and the golden would freeze it: ask for it by name.
  test "no generated file keeps an unfilled template key" do
    key = ~r/<%= \w+ %>/
    unfilled = for {set, files} <- render_all(), {rel, content} <- files, rel =~ key or content =~ key, do: {set, rel}
    assert unfilled == []

    # positive control: a key nobody binds is seen
    assert App.render("a <%= nobody %>", %{"somebody" => "x"}) =~ key
  end

  test "no generated file keeps a marker line of a template region" do
    assert for({set, files} <- render_all(), {rel, content} <- files, content =~ "@@", do: {set, rel}) == []
  end

  # The two stores make different promises about a backup, so a text of one in an app on the other would be false.
  test "an app on the managed key store names the master key and no key directory, and an app on the file store the reverse" do
    sets = render_all()

    for {set, files} <- sets, {rel, content} <- files do
      if String.ends_with?(set, "_database") do
        for word <- ["SAMEN_KMS_KEY_DIR", "kms_key_dir", "FileBacked", "master.key", "<key_dir>"],
            do: refute(content =~ word, "#{set}/#{rel} says #{word}")
      else
        for word <- ["SAMEN_KMS_MASTER_KEYS", "DatabaseBacked", "kms_store.exs", "in encrypted form until they expire"],
            do: refute(content =~ word, "#{set}/#{rel} says #{word}")
      end
    end

    for set <- ["headless_database", "web_api_deploy_database"] do
      files = sets[set]
      assert files["config/config.exs"] =~ ~r/^config :samen_core, :kms_adapter, Samen\.Kms\.DatabaseBacked$/m
      # how long backups are kept is a fact of the deployment, so no value is chosen for it
      refute files["config/config.exs"] =~ ~r/^config :samen_core, :kms_key_backup_retention_days/m
      assert files["priv/repo/migrations/20260705120100_samen_kms_store.exs"] =~ "Samen.Kms.StoreSchema.up(__MODULE__, version: 2)"
      assert files["ci.sh"] =~ ~r/^mix samen\.verify\.kms_store$/m
      # the way out after a restore is there with and without the web layer
      assert Map.has_key?(files, "lib/mix/tasks/acme.kms.after_restore.ex")
    end

    refute Map.has_key?(sets["headless"], "lib/mix/tasks/acme.kms.after_restore.ex")

    # what both texts of an erasure say of a backup, each true for its store
    assert sets["web_api_deploy_database"]["docs/runbooks/deploy.md"] =~ "their protected fields can be read again until you run the command"
    assert sets["web_api_deploy"]["docs/runbooks/deploy.md"] =~ "**Stays unreadable by itself:** every vaulted field"
  end

  # Every `path:` dependency of a generated app's mix.exs must be copied into the image the generated Dockerfile builds,
  # or `mix deps.get` in the image cannot find it. (Docker itself is not run in a gate: this reads both files.)
  defp path_dep_dirs(mix_exs) do
    for [_, path] <- Regex.scan(~r/\{:\w+, path: "([^"]+)"/, mix_exs) |> Enum.map(fn [m, p] -> [m, p] end) do
      # "../samen_web/../samen_postmark" and "../samen_core" name directories next to the app: the first one that is
      # not a ".." and, after resolving, the directory the path ends in
      path |> Path.expand("/monorepo/app") |> Path.relative_to("/monorepo") |> Path.split() |> hd()
    end
    |> Enum.uniq()
  end

  defp copied_dirs(dockerfile) do
    for [_, dir] <- Regex.scan(~r/^COPY (\S+) \S+$/m, dockerfile), do: dir
  end

  defp uncopied_path_deps(mix_exs, dockerfile), do: path_dep_dirs(mix_exs) -- copied_dirs(dockerfile)

  test "every path dependency of a generated --deploy app's mix.exs has its COPY in the generated Dockerfile" do
    actual = render_all()
    deploy = actual["web_api_deploy"]

    mix_exs = deploy["mix.exs"]
    dockerfile = deploy["Dockerfile"]

    # the dependencies are really found (a matcher that finds none would pass for nothing)
    assert Enum.sort(path_dep_dirs(mix_exs)) == ["samen_core", "samen_postmark", "samen_web"]
    assert uncopied_path_deps(mix_exs, dockerfile) == []

    # positive control: a Dockerfile without the adapter's COPY is caught
    without = String.replace(dockerfile, ~r/^COPY samen_postmark samen_postmark\n/m, "")
    assert uncopied_path_deps(mix_exs, without) == ["samen_postmark"]
  end

  test "an app that takes Samen by its tag names no path, and its image is built from the app alone" do
    actual = render_all()
    {path, tag} = {actual["web_api_deploy"], actual["web_api_deploy_tag"]}

    # nothing else depends on where Samen is
    assert Enum.sort(for({rel, text} <- tag, path[rel] != text, do: rel)) == [".dockerignore", "AGENTS.md", "Dockerfile", "docs/runbooks/deploy.md", "mix.exs"]
    assert Map.keys(path) -- Map.keys(tag) == []

    # CONTROL: the same question of the app by path finds the packages
    assert path_dep_dirs(path["mix.exs"]) != [] and Enum.any?(copied_dirs(path["Dockerfile"]), &(&1 == "samen_core"))
    refute tag["mix.exs"] =~ "path:"
    refute Enum.any?(copied_dirs(tag["Dockerfile"]), &String.starts_with?(&1, "samen_"))
    assert "." in copied_dirs(tag["Dockerfile"]) and tag[".dockerignore"] =~ "/deps/\n"

    # samen_core reads the registry when it compiles, so the file is there before the dependencies are compiled
    [before, _] = String.split(tag["Dockerfile"], "RUN mix deps.compile")
    assert before =~ "COPY priv/abbrev_registry.json priv/"

    for {rel, text} <- Map.merge(path, tag, fn _, a, b -> a <> b end), do: refute(text =~ "@@samen-", rel)
  end

  test "the API of a new app asks whether a suite is off after the key is read and before the query is looked at" do
    actual = render_all()
    endpoints = for {set, files} <- actual, text = files["lib/acme_web/api/endpoint.ex"], do: {set, text}
    assert endpoints != []

    for {set, text} <- endpoints do
      assert ["Samen.Api.Help.ErrorHints", "AcmeWeb.Api.KeyAuthPlug", "Samen.Api.SuiteGate" | _] = for([_, plug] <- Regex.scan(~r/^  plug\(([\w.]+)/m, text), do: plug), set
      assert text =~ "plug(Samen.Api.SuiteGate, router: AcmeWeb.Api.Router)", set
    end
  end

  # The mailbox flag and the mailbox routes go together in EVERY generated variant: a variant whose config sets
  # `config :samen_web, dev_mailbox: true` mounts `samen_dev_mailbox_routes()` in its router, and a variant whose
  # router mounts it sets the flag in its dev and test config.
  test "every generated variant that sets the mailbox flag mounts the mailbox routes, and the reverse" do
    flag = ~r/^config :samen_web, dev_mailbox: true$/m
    sets = render_all()
    assert sets != %{}

    verdicts =
      for {set, files} <- sets do
        flagged = for {rel, c} <- files, String.starts_with?(rel, "config/"), Regex.match?(flag, c), do: rel
        router = files |> Enum.filter(fn {rel, _} -> String.ends_with?(rel, "_web/router.ex") end) |> Enum.map(&elem(&1, 1))
        mounted? = Enum.any?(router, &String.contains?(&1, "samen_dev_mailbox_routes()"))

        assert (flagged != []) == mounted?,
               "#{set}: flag set in #{inspect(flagged)} but router mounts the mailbox routes: #{mounted?}"

        if flagged != [], do: assert(Enum.sort(flagged) == ["config/dev.exs", "config/test.exs"], "#{set}: #{inspect(flagged)}")
        mounted?
      end

    # positive control: the check saw at least one variant that has the mailbox
    assert true in verdicts
  end

  # What a person meets after signing in is the same in EVERY generated variant that has a router: sign-in lands on
  # `/home` (the `tenant_landing` label of the auth routes), `/home` and the setup wizard carry the app's current-org
  # labels (so the wizard resolves the signed-in person's own organisation instead of falling to its no-organisation
  # card), and `/` is the one signed-out page.
  test "every generated router sends sign-in to /home, gives the wizard and /home the current-org labels, and serves one signed-out /" do
    routers =
      for {set, files} <- render_all(),
          {rel, content} <- files,
          String.ends_with?(rel, "_web/router.ex"),
          do: {set, content}

    assert routers != []
    assert length(routers) == length(Enum.uniq_by(routers, &elem(&1, 0))), "one router per variant"

    for {set, router} <- routers do
      assert router =~ ~r/samen_auth_routes\(\s*namespace: Samen\.Scopes\.Identity,\s*repo: Acme\.Repo,\s*labels: %\{tenant_landing: "\/home"\}\s*\)/,
             "#{set}: sign-in does not land on /home"

      # the current-org labels, and with a payment provider the plans of the wizard beside them
      assert router =~ ~r/samen_onboarding_routes\(Samen\.Scopes\.Identity, repo: Acme\.Repo, labels: (@current_org_labels|Map\.put\(@current_org_labels, :plan_labels, \{Acme\.Plans, :choices, \[\]\}\))\)/,
             "#{set}: the onboarding wizard is mounted without the current-org labels"

      assert router =~ "samen_home_routes(Samen.Scopes.Identity, repo: Acme.Repo, labels: @current_org_labels)",
             "#{set}: /home is not mounted with the current-org labels"

      # no hand-kept list of mounted surfaces: the sidebars ask the router, so the router carries none
      refute router =~ "surfaces:", "#{set}: the router names its mounted surfaces by hand"
      refute router =~ "logout_path:", "#{set}: the router hand-labels the sign-out path"

      assert router =~ ~s|get("/", PageController, :index)|, "#{set}: / is not the one signed-out page"
      refute router =~ ~s|live("/", HomeLive)|, "#{set}: the menu is served at /"
    end

    # positive control: the check saw the variant that carries the menu, and that one serves it at /menu
    assert {_set, menu_router} = Enum.find(routers, fn {set, _} -> set == "web_api_modules" end)
    assert menu_router =~ ~s|live("/menu", HomeLive)|
  end

  # A3 gate-parity guard (luminary pre-merge): EVERY generated app's ci.sh must run the B5
  # no_pan_columns sweep — the reference verticals (demo/driftwood/pawchart) all run it, and
  # before this guard the templates emitted a strictly WEAKER gate: a raw-DDL card_number
  # column that bypassed Ash was caught in driftwood and MISSED in an adopter's generated
  # app. Asserted on the RENDERED output (not the golden files) so a template edit that
  # drops the step fails HERE even after a golden re-capture — the leverage guarantee
  # ("generated apps get the reference verticals' enforcement") cannot silently regress.
  test "every generated ci.sh runs samen.verify.no_pan_columns (A3 gate parity with the reference verticals)" do
    for {set, files} <- render_all() do
      ci = files["ci.sh"]

      assert is_binary(ci), "#{set} emitted no ci.sh — the gate-parity guard has nothing to check"

      assert ci =~ "mix samen.verify.no_pan_columns",
             "#{set}/ci.sh is MISSING the B5 no_pan_columns step — a generated app would " <>
               "run a strictly weaker verifier gate than demo/driftwood/pawchart (the " <>
               "information_schema PAN sweep would never run in an adopter's CI)"
    end
  end

  # D3 phase 1: tenant isolation is Ash policy only, and `authorize?: false` turns it off — so EVERY
  # generated app's ci.sh must run the read-scope lint over its OWN lib/ (the reference hosts do), and
  # the app as emitted must PASS it with EXACTLY the sanction ceiling its ci.sh pins (the API-key
  # auth-step lookup is the one org-less read a fresh api app carries). Asserted on the RENDERED output,
  # so a template edit that drops the step, adds an unscoped read, or drifts the ceiling fails here even
  # after a golden re-capture.
  test "every generated ci.sh runs samen.verify.read_scope, and the rendered lib/ passes it at EXACTLY the pinned ceiling (D3 phase 1)" do
    for {set, files} <- render_all() do
      ci = files["ci.sh"]
      assert is_binary(ci), "#{set} emitted no ci.sh — the read-scope guard has nothing to check"

      lib_sources = for {path, src} <- files, String.starts_with?(path, "lib/"), String.ends_with?(path, ".ex"), do: {path, src}
      assert lib_sources != [], "#{set} emitted no lib/*.ex"

      {violations, sanctioned} =
        Enum.reduce(lib_sources, {[], 0}, fn {path, src}, {v, s} ->
          {viol, _gov, sanc} = Samen.Lint.ReadScope.scan_source(src, path)
          {v ++ viol, s + sanc}
        end)

      assert violations == [],
             "#{set}: the generated lib/ FAILS its own read-scope lint: #{inspect(violations)}"

      # a WHOLE, uncommented, unindented command line (a `# mix …` comment or an `|| true` tail must not satisfy it)
      assert ci =~ ~r/^mix samen\.verify\.read_scope --max-sanctioned #{sanctioned}$/m,
             "#{set}/ci.sh must run the read-scope lint pinned at the measured #{sanctioned} sanction(s) — " <>
               "an `authorize?: false` read added to a generated app would otherwise bypass org scoping unnoticed"

      # The writes and raw repo calls of the same lib/: each has its written reason, at exactly the ceilings of the gate.
      scans = for {path, src} <- lib_sources, do: Samen.Lint.ReadScope.scan_calls(src, path)
      calls = Enum.flat_map(scans, & &1.calls)
      assert Enum.filter(calls, &(&1.status == :open)) == [], "#{set}: a write or raw repo call without a reason"
      assert Enum.flat_map(scans, & &1.stale) == [], "#{set}: a marker that covers no call"
      {writes, raw} = {Enum.count(calls, &(&1.kind == :write)), Enum.count(calls, &(&1.kind == :raw))}

      assert ci =~ ~r/^mix samen\.verify\.read_scope --max-sanctioned-writes #{writes} --max-sanctioned-raw #{raw}$/m,
             "#{set}/ci.sh must judge writes and raw repo calls at the measured #{writes} and #{raw}"

      assert ci =~ ~r/^mix samen\.verify\.resources --role-floors$/m, "#{set}/ci.sh must run samen.verify.resources"
      assert ci =~ ~r/^mix samen\.verify\.adapters$/m, "#{set}/ci.sh must run samen.verify.adapters"
      web? = Enum.any?(files, fn {path, _} -> String.ends_with?(path, "_web/router.ex") end)
      assert (ci =~ ~r/^mix samen\.verify\.routes$/m) == web?, "#{set}/ci.sh must run samen.verify.routes exactly when it has a router"
    end
  end

  # F3.4 deny-on-read: the generated api_key table carries `expires_at`, so the generated auth-step lookup must filter an
  # expired key out at the query (the demo host does). Without it an expired key kept authenticating: its actor map
  # carries no expiry, so `Samen.Scope.ApiKey.authorized?` could not refuse it either.
  test "every generated API key auth plug filters expired keys out of the lookup (F3.4 deny-on-read)" do
    plugs = for {set, files} <- render_all(), {path, src} <- files, String.ends_with?(path, "api/key_auth_plug.ex"), do: {set, src}
    assert plugs != [], "no generated app emitted an api/key_auth_plug.ex — the expiry guard has nothing to check"

    for {set, src} <- plugs do
      assert src =~ ~r/Samen\.Scope\.ApiKey\.active_query\(Samen\.Scopes\.Identity\.ApiKey, digest, now\)/,
             "#{set}: the generated API-key lookup is not the shared active_query (digest + revoked + expired) — an expired key could authenticate"
      refute src =~ "Ash.Query.filter(token_digest",
             "#{set}: the generated API-key lookup hand-rolls the digest filter instead of the shared query"
    end
  end

  # ADR-043 §8a (A3): a generated app is correct by construction w.r.t. the catalog-meaning verifier its OWN ci.sh runs.
  # Asserted on the RENDERED output (not the goldens), so a template that drops a description fails here even after a
  # golden re-capture. The descriptions are read from the AST of the emitted source.
  defp vertical_descriptions(src) do
    {:ok, ast} = Code.string_to_quoted(src)

    {_, acc} =
      Macro.prewalk(ast, %{resource: [], fields: %{}}, fn
        {:resource, _, [[do: {:description, _, [d]}]]} = n, acc when is_binary(d) ->
          {n, %{acc | resource: [d | acc.resource]}}

        {call, _, [name, _type, opts]} = n, acc when call in [:attribute, :pii_attribute] and is_list(opts) ->
          {n, %{acc | fields: Map.put(acc.fields, name, opts[:description])}}

        n, acc ->
          {n, acc}
      end)

    acc
  end

  test "every generated vertical resource describes itself and its name, segment and vault fields (ADR-043 §8a)" do
    for {set, files} <- render_all() do
      src = files["lib/acme/vertical.ex"]
      %{resource: resource, fields: fields} = vertical_descriptions(src)

      assert [description] = resource, "#{set}: the vertical Record carries no resource description"
      assert Samen.CatalogMeaning.description_problems(description, ["Record", "record", "acm_record"]) == []
      assert Map.keys(fields) |> Enum.sort() == [:name, :secret, :segment]

      for {name, d} <- fields do
        assert is_binary(d), "#{set}: vertical field #{name} is emitted WITHOUT a description — the generated app's own verifier would fail"
        assert Samen.CatalogMeaning.description_problems(d, [to_string(name)]) == [], "#{set}: #{name}: #{inspect(d)}"
        refute_vault_token(d)
      end

      # The plane wording is what `Samen.Api.PiiResolution` does (pii_resolution_planes_test.exs pins that behaviour):
      # a tenant key reads its own org in clear with no grant; other planes see it masked or omitted without a grant.
      assert fields[:secret] =~ "clear on the owning organization's tenant plane", "#{set}: #{inspect(fields[:secret])}"
      assert fields[:secret] =~ "masked or omitted on other planes", "#{set}: #{inspect(fields[:secret])}"
      refute fields[:secret] =~ "on every read", "#{set}: the vault field is not masked on every read"
    end
  end

  test "every generated aggregate resource describes itself and its five fields, and says only what the read path enforces (ADR-043 §8a)" do
    for {set, files} <- render_all() do
      %{resource: resource, fields: fields} = vertical_descriptions(files["lib/acme/aggregate.ex"])

      assert [description] = resource, "#{set}: the aggregate resource carries no description"

      assert Samen.CatalogMeaning.description_problems(description, ["RecordCountBySegment", "record_count_by_segment", "acm_record_count"]) == []

      assert Map.keys(fields) |> Enum.sort() == [:org_id, :record_count, :refreshed_at, :segment, :tenant_count]

      for {name, d} <- fields do
        assert is_binary(d), "#{set}: aggregate field #{name} is emitted WITHOUT a description — the generated app's own verifier would fail"
        assert Samen.CatalogMeaning.description_problems(d, [to_string(name)]) == [], "#{set}: #{name}: #{inspect(d)}"
      end

      # k-anonymity suppression happens in `Samen.Aggregate.read_all/2` (a raw Ash.read returns raw values), and nothing in
      # the generated app fills the summary table: the text says the first and claims nothing of the second.
      assert fields[:record_count] =~ "Samen.Aggregate read path"
      assert fields[:tenant_count] =~ "Samen.Aggregate read path"
      refute description =~ "readable only by"
    end
  end

  test "the aggregate check is not vacuous: stripping one aggregate description is detected" do
    src = render_all()["web"]["lib/acme/aggregate.ex"]
    stripped = String.replace(src, ~r/,\n\s+description: "Number of items[^"]*"/, "", global: false)
    refute stripped == src
    assert vertical_descriptions(stripped).fields[:record_count] == nil
  end

  test "the field check is not vacuous: stripping one description from the rendered vertical is detected" do
    src = render_all()["web"]["lib/acme/vertical.ex"]
    stripped = String.replace(src, ~r/,\n\s+description: "Name of the item[^"]*"/, "", global: false)
    refute stripped == src
    assert vertical_descriptions(stripped).fields[:name] == nil
  end

  test "every generated ci.sh runs samen.verify.catalog_meaning as step 1c, right after the dict drift check (ADR-043 §8a)" do
    for {set, files} <- render_all() do
      ci = files["ci.sh"]

      assert ci =~ ~r/^mix samen\.verify\.catalog_meaning$/m,
             "#{set}/ci.sh does not run the catalog-meaning verifier — its baseline and descriptions would never be enforced"

      {drift, meaning, parity} =
        {pos(ci, "step 1b/"), pos(ci, "mix samen.verify.catalog_meaning\n"), pos(ci, "mix samen.verify.catalog_parity\n")}

      assert drift < meaning and meaning < parity, "#{set}: step 1c must sit between the dict drift check and catalog_parity"
    end
  end

  defp pos(text, needle), do: text |> :binary.match(needle) |> elem(0)
end
