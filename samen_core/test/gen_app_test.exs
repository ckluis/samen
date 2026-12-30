defmodule Samen.Gen.AppTest do
  @moduledoc """
  Unit coverage for the `mix samen.gen.app` generator engine (T6.4). Exercises the pure
  spec derivation, the fail-closed validation rules (the generator's own guardrails), and
  the reservation in the app's own registry — all WITHOUT touching the framework's
  or compiling an app (a temp target dir keeps it hermetic).

  The end-to-end "generated app passes its own gate" claim is covered by
  `priv/gen_app_gate_probe.exs` (the anti-tautology probe) and, in the workflow, by the
  T6.4 red path that scaffolds Widgetco and runs its ci.sh.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.App, as: Gen

  defp spec(opts \\ []) do
    web? = Keyword.get(opts, :web, true)

    Gen.build_spec(
      module: opts[:module] || "Widgetco",
      prefix: opts[:prefix] || "wg",
      abbrev: opts[:abbrev] || "wid",
      target: opts[:target] || "/tmp/samen_gen_test_target",
      web: web?,
      api: Keyword.get(opts, :api, web?),
      deploy: Keyword.get(opts, :deploy, false),
      key_store: opts[:key_store],
      row_security: opts[:row_security],
      modules: Keyword.get(opts, :modules),
      billing: Keyword.get(opts, :billing),
      port: Keyword.get(opts, :port, 4050),
      tag: opts[:tag],
      repo: opts[:repo]
    )
  end

  # The original T6.4 data-only emission — the `--headless` contract (AC-G4-10).
  @headless_paths [
    "mix.exs",
    ".formatter.exs",
    "config/config.exs",
    "config/dev.exs",
    "config/test.exs",
    "config/prod.exs",
    "lib/<%= otp_app %>/application.ex",
    "lib/<%= otp_app %>/repo.ex",
    "lib/<%= otp_app %>/vertical.ex",
    "lib/<%= otp_app %>/aggregate.ex",
    "priv/repo/migrations/20260705010000_ash_functions.exs",
    "priv/repo/migrations/20260705010100_oban.exs",
    "priv/repo/migrations/20260705010200_vault_tables.exs",
    "priv/repo/migrations/20260705010250_kms_store_binding.exs",
    "priv/repo/migrations/20260705010300_reveal_grants.exs",
    "priv/repo/migrations/20260705010400_erasure.exs",
    "priv/repo/migrations/20260705015000_catalog_tables.exs",
    "priv/repo/migrations/20260705020000_aud_event.exs",
    "priv/repo/migrations/20260705110000_migration_meta.exs",
    "priv/repo/migrations/20260705120000_samen_kernel.exs",
    "priv/repo/migrations/20260706070000_tnt_field.exs",
    "priv/repo/migrations/20260706080000_tnt_object_record.exs",
    "priv/repo/migrations/20260709100000_app_resources.exs",
    "priv/ci_bootstrap.exs",
    "priv/anti_tautology_probe.exs",
    "test/test_helper.exs",
    "test/support/data_case.ex",
    "test/record_vault_test.exs",
    "ci.sh",
    ".gitignore",
    "README.md",
    "AGENTS.md"
  ]

  @web_only_paths [
    # The prod block every web app carries: SECRET_KEY_BASE from the environment (`--deploy` extends it).
    "config/runtime.exs",
    # ADR-052 P2: the replay capture storage every tenant-LiveView host mounts.
    "priv/repo/migrations/20261009100000_samen_replay.exs",
    # the languages of the app
    "lib/<%= otp_app %>/gettext.ex",
    "lib/<%= otp_app %>/samen_words.ex",
    "priv/text_baseline.tsv",
    "priv/dates_baseline.tsv",
    "lib/<%= otp_app %>_web/endpoint.ex",
    "lib/<%= otp_app %>_web/router.ex",
    "lib/<%= otp_app %>_web/layouts.ex",
    "lib/<%= otp_app %>_web/page_controller.ex",
    "lib/<%= otp_app %>_web/error_html.ex"
  ]

  # An account without mail: the create-account command and the demo account (`mix setup` in development), emitted
  # right after the web emissions.
  @account_paths [
    "lib/mix/tasks/<%= otp_app %>.account.create.ex",
    "lib/mix/tasks/<%= otp_app %>.account.password.ex",
    "lib/mix/tasks/<%= otp_app %>.account.connect.ex",
    "lib/mix/tasks/<%= otp_app %>.member.add.ex",
    "lib/mix/tasks/<%= otp_app %>.operator.create.ex",
    "lib/mix/tasks/<%= otp_app %>.demo.account.ex",
    # when the key store and the data disagree: server commands that act on an exact count
    "lib/mix/tasks/<%= otp_app %>.kms.report.ex",
    "lib/mix/tasks/<%= otp_app %>.kms.accept_lost_keys.ex",
    "lib/mix/tasks/<%= otp_app %>.kms.reshred.ex",
    "lib/mix/tasks/<%= otp_app %>.kms.after_restore.ex",
    "lib/mix/tasks/<%= otp_app %>.kms.erasure_list.ex",
    "lib/mix/tasks/<%= otp_app %>.kms.bind.ex"
  ]

  # WS-D D3 (AC-G4-2): the api-only emissions. The PageLimitClamp is deliberately ABSENT
  # from this list — it is the canonical Samen.Web.Api.PageLimitClamp, inherited from the
  # samen_web dep, never re-emitted (design §3 drift guard).
  @api_only_paths [
    "lib/<%= otp_app %>_web/api/router.ex",
    "lib/<%= otp_app %>_web/api/endpoint.ex",
    "lib/<%= otp_app %>_web/api/key_auth_plug.ex",
    "test/support/api_case.ex",
    "test/record_api_test.exs",
    "test/api_key_scope_guard_test.exs",
    "test/mcp_parity_test.exs"
  ]

  # WS-D D4 (AC-G4-4): the seed emissions — a Samen.Factory-backed seeds module, the
  # `<app>.seed` mix task, and the seed vault-routing red path. They ride with the full
  # (web + api) default set (the running product), so they appear in files(true, true).
  @seeds_paths [
    "lib/<%= otp_app %>/seeds.ex",
    "lib/mix/tasks/<%= otp_app %>.seed.ex",
    "test/seeds_vault_test.exs"
  ]

  # WS-D D10 (AC-G16-1/2/3): the fail-honest deploy emissions (ADR-024). Appended on top of
  # the web/api base; the `.gitignore` and `config/runtime.exs` are `[MOD]` swaps (deploy
  # variants of files the web set already carries), so they do NOT appear in this appended list.
  @deploy_paths [
    "fly.toml",
    "lib/<%= otp_app %>/release.ex",
    "Dockerfile",
    "rel/env.sh.eex",
    "docs/runbooks/deploy.md"
  ]

  describe "build_spec/1 derivation" do
    test "derives otp_app, app_dir, resource, and aggregate abbrev" do
      s = spec()

      assert s.otp_app == :widgetco
      assert s.app_dir == "/tmp/samen_gen_test_target/widgetco"
      assert s.resource_module == "Widgetco.Vertical.Record"
      assert s.resource_table == "wid_record"

      assert s.agg_abbrev == "wga"
      assert s.agg_table == "wga_record_count"
    end

    test "the app reserves two abbrevs, with the web layer and without it: its aggregate's and its resource's" do
      for web? <- [true, false] do
        assert Gen.reserved_pairs(spec(web: web?)) == [{"wga", "Widgetco.Aggregate.RecordCountBySegment"}, {"wid", "Widgetco.Vertical.Record"}]
      end
    end
  end

  describe "the framework's domains" do
    @suites [Samen.Scopes.Identity, Samen.Scopes.Primitives, Samen.Scopes.Approvals, Samen.Scopes.Billing, Samen.Scopes.Support]

    test "a new app has no module, abbrev or table of its own for any of them, in any variant" do
      resources = for suite <- @suites, role <- Map.keys(suite.__samen_suite__().prefixes), do: Macro.camelize(to_string(role))
      assert "Session" in resources and "Notification" in resources and "Approval" in resources and "Invoice" in resources and "Ticket" in resources

      for web? <- [true, false], api? <- Enum.uniq([web?, false]) do
        s = spec(web: web?, api: api?)
        owners = Enum.map(Gen.reserved_pairs(s), &elem(&1, 1))
        assert Enum.filter(owners, &(List.last(String.split(&1, ".")) in resources)) == []

        for {path, source} <- suite_files(s) do
          refute source =~ ~r/use Samen\.Scopes\.(Identity|Primitives|Approvals|Billing|Support)\b/, path
          refute source =~ ~r/define_approval|(?<!Tasks\.)Widgetco\.(Primitives|Approvals|Identity|Billing|Support|Operator)\b/, path
          refute source =~ ~r/create\(?\s*table\(:\w{3}_(org|user|membership|role|api_key|session|credential|notification|file|approval|customer|invoice|ticket)\b/, path
        end
      end
    end

    test "CONTROL: what the app has of its own is found by the same patterns" do
      files = Map.new(suite_files(spec()))
      assert files["lib/widgetco/vertical.ex"] =~ ~r/use Samen\.Resource\b/
      assert files["priv/repo/migrations/20260709100000_app_resources.exs"] =~ ~r/create\(?\s*table\(:\w{3}_(record|record_count)\b/
    end

    test "every app lists Approvals and Billing; one with the web layer lists all five, in both lists of domains" do
      listed = fn web? ->
        config = Map.new(suite_files(spec(web: web?)))["config/config.exs"]

        for list <- ["  ash_domains: ", ":host_domains, "] do
          [_, rest] = String.split(config, list, parts: 2)
          {:ok, ast} = rest |> String.split("]", parts: 2) |> hd() |> Kernel.<>("]") |> Code.string_to_quoted()
          for {:__aliases__, _, parts} <- ast, Module.concat(parts) in @suites, do: Module.concat(parts)
        end
      end

      assert listed.(true) == [@suites, @suites]
      assert listed.(false) == List.duplicate([Samen.Scopes.Approvals, Samen.Scopes.Billing], 2)
    end

    test "generated names equal the reserved list: no prefix map in the config, and nothing the app reserves is on it" do
      reserved = Samen.Suite.Reserved.load()
      names = for suite <- @suites, entry = Samen.Suite.Names.entry!(suite, suite.__samen_suite__().defaults, []), {role, prefix} <- entry.prefixes, do: {prefix, inspect(Samen.Suite.Names.resource_module(suite, role))}
      assert Enum.all?(names, fn {prefix, module} -> reserved[prefix] == module end)
      assert length(names) == 36

      for web? <- [true, false] do
        config = Map.new(suite_files(spec(web: web?)))["config/config.exs"]
        refute config =~ "adopted_from" or config =~ "prefixes:"
        for {abbrev, _owner} <- Gen.reserved_pairs(spec(web: web?)), do: refute(Map.has_key?(reserved, abbrev))
      end
    end

    test "a web app says whose rights count when nobody's request is at hand; a headless one has no memberships to name" do
      line = "config :samen_core, Samen.Identity.ActiveMember, membership: Samen.Scopes.Identity.Membership"
      assert Map.new(suite_files(spec()))["config/config.exs"] =~ "\n" <> line <> "\n"
      refute Map.new(suite_files(spec(web: false)))["config/config.exs"] =~ "ActiveMember"
    end

    test "one migration calls the framework at the version that has these tables" do
      for web? <- [true, false] do
        files = Map.new(suite_files(spec(web: web?)))
        assert files["priv/repo/migrations/20260705120000_samen_kernel.exs"] =~ "Samen.Schema.up(__MODULE__, version: #{Samen.Schema.latest_version()},"
      end
    end

    defp suite_files(s) do
      b = Gen.bindings(s)
      for {path, source} <- Samen.Gen.Templates.files(s.web?, s.api?, s.deploy?), do: {Gen.render(path, b), Gen.render(source, b)}
    end
  end

  describe "the key store" do
    test "is the key directory unless the managed store is asked for; another word is refused" do
      assert spec().key_store == :file
      assert spec(key_store: nil).key_store == :file

      for {word, store} <- [{"file", :file}, {"database", :database}] do
        s = spec(key_store: word)
        assert s.key_store == store
        assert Gen.validate_against!(s, %{}) == :ok
      end

      for word <- ["", "Database", "aws", :other] do
        error = assert_raise ArgumentError, fn -> Gen.validate_against!(spec(key_store: word), %{}) end
        assert error.message =~ "--key-store must be file"
        assert error.message =~ inspect(word)
      end
    end

    test "is written into the app: only an app on the managed store has its migration" do
      migration = "priv/repo/migrations/20260705120100_samen_kms_store.exs"

      for web? <- [true, false], store <- [:file, :database] do
        paths = Enum.map(Samen.Gen.Templates.files(web?, web?, false, store), &elem(&1, 0))
        assert migration in paths == (store == :database)
        assert paths == Enum.uniq(paths)
      end

      assert Samen.Gen.Templates.files(true, true, true) == Samen.Gen.Templates.files(true, true, true, :file)
      assert_raise FunctionClauseError, fn -> Samen.Gen.Templates.files(true, true, true, String.to_atom("other")) end
    end
  end

  describe "the second lock (ADR-066)" do
    @files ["priv/repo/migrations/20261230120000_row_security.exs", "test/row_security_test.exs"]

    test "is off unless it is asked for, and then nothing of the app speaks of it but the code that waits for the switch" do
      assert spec().row_security? == false
      assert spec(row_security: true).row_security? == true

      for web? <- [true, false] do
        off = Samen.Gen.Templates.files(web?, web?, web?, :file, :path)
        on = Samen.Gen.Templates.files(web?, web?, web?, :file, :path, true)

        assert Enum.map(on, &elem(&1, 0)) -- Enum.map(off, &elem(&1, 0)) == @files
        waiting = ["lib/<%= otp_app %>/repo.ex" | if(web?, do: ["lib/<%= otp_app %>_web/api/key_auth_plug.ex"], else: [])]
        assert Enum.sort(for {path, text} <- off, text =~ ~r/row.?security/i, do: path) == waiting
        for {_, text} <- on ++ off, do: refute(text =~ "@@row-security")

        on = Map.new(on)
        assert on["config/config.exs"] =~ "config :samen_core, Samen.RowSecurity, enabled: true"
        assert on["ci.sh"] =~ "\nmix samen.verify.row_security\n"
        if web?, do: assert(on["lib/<%= otp_app %>/release.ex"] =~ "Samen.RowSecurity.Owner.run(")
      end
    end
  end

  describe "validate_against!/2 fail-closed rules" do
    @empty %{}

    test "green: a fresh, well-formed spec validates against an empty registry" do
      assert Gen.validate_against!(spec(), @empty) == :ok
    end

    test "red: a non-2-letter prefix is rejected" do
      assert_raise ArgumentError, ~r/prefix must be exactly 2 lowercase letters/, fn ->
        Gen.validate_against!(spec(prefix: "wgx"), @empty)
      end
    end

    test "red: a non-3-letter abbrev is rejected" do
      assert_raise ArgumentError, ~r/abbrev must be exactly 3 lowercase letters/, fn ->
        Gen.validate_against!(spec(abbrev: "wi"), @empty)
      end
    end

    test "red: an invalid module alias is rejected" do
      assert_raise ArgumentError, ~r/valid Elixir module alias/, fn ->
        Gen.validate_against!(spec(module: "widgetco"), @empty)
      end
    end

    test "red: internal collision (resource abbrev == derived aggregate abbrev) is rejected" do
      # prefix "nb" derives aggregate abbrev "nba"; the same abbrev on the resource collides.
      assert_raise ArgumentError, ~r/internal collisions/, fn ->
        Gen.validate_against!(spec(module: "Nb", prefix: "nb", abbrev: "nba"), @empty)
      end
    end

    test "red: an abbrev already owned by a DIFFERENT resource is rejected (permanence)" do
      registry = %{"wid" => "SomeoneElse.Resource"}

      assert_raise ArgumentError, ~r/already reserved to SomeoneElse.Resource/, fn ->
        Gen.validate_against!(spec(), registry)
      end
    end

    test "red: the collision message names the registry file ACTUALLY read, the holding host, and the option it came from" do
      dir = Path.join(System.tmp_dir!(), "gen_app_msg_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      path = Path.join(dir, "scratch_registry.json")

      s = spec(module: "Hx", prefix: "hx", abbrev: "hqz")
      clash = "hxa"

      File.write!(path, ~s({"abbrevs": {}, "hosts": {"harbor": {"#{clash}": "Harbor.Primitives.Notification"}}}))
      registry = Samen.AbbrevRegistry.load(path)

      err = assert_raise ArgumentError, fn -> Gen.validate_against!(s, registry, path) end
      assert err.message =~ ~s(abbrev "#{clash}" is already reserved to Harbor.Primitives.Notification)
      assert err.message =~ ~s(in host "harbor" of #{path})
      assert err.message =~ ~s|--prefix ("hx") and an "a"|

      err = assert_raise ArgumentError, fn -> Gen.validate_against!(s, %{"hqz" => "Harbor.X"}, path) end
      assert err.message =~ "Pick a different --abbrev"
    end

    test "green: an abbrev already owned by the SAME resource is fine (idempotent re-run)" do
      registry = %{"wid" => "Widgetco.Vertical.Record"}
      assert Gen.validate_against!(spec(), registry) == :ok
    end
  end

  describe "the app's own registry (ADR-062)" do
    setup do
      dir = Path.join(System.tmp_dir!(), "samen_gen_own_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      shared = File.read!(Samen.AbbrevRegistry.shared_path())

      on_exit(fn ->
        File.rm_rf!(dir)
        now = File.read!(Samen.AbbrevRegistry.shared_path())
        if now != shared, do: File.write!(Samen.AbbrevRegistry.shared_path(), shared)
        assert now == shared
      end)

      {:ok, dir: dir}
    end

    test "reserve_abbrevs!/1 makes the file with the app's rows and no other, and a second run changes no byte", %{dir: dir} do
      s = spec(target: dir)
      path = Path.join(dir, "widgetco/priv/abbrev_registry.json")
      assert Gen.registry_path(s) == path

      :ok = Gen.reserve_abbrevs!(s)
      assert Samen.AbbrevRegistry.load_namespaced(path) == %{app: "widgetco", global: %{"wga" => "Widgetco.Aggregate.RecordCountBySegment", "wid" => "Widgetco.Vertical.Record"}, hosts: %{}}

      first = File.read!(path)
      :ok = Gen.reserve_abbrevs!(s)
      :ok = Gen.write_app!(s)
      assert File.read!(path) == first
    end

    test "an abbrev of another resource of the app is refused, and nothing is written", %{dir: dir} do
      s = spec(target: dir)
      :ok = Samen.Abbrev.Allocator.write_own!(Gen.registry_path(s), "widgetco", %{"wid" => "Widgetco.Other"})
      before = File.read!(Gen.registry_path(s))
      assert_raise ArgumentError, ~r/already (reserved|owned|registered).*Widgetco.Other/, fn -> Gen.reserve_abbrevs!(%{s | agg_abbrev: "wid"}) end
      assert File.read!(Gen.registry_path(s)) == before
    end

    test "a new app may take an abbrev that another app has in the shared file, never one of the framework", %{dir: dir} do
      assert Samen.AbbrevRegistry.load(Samen.AbbrevRegistry.shared_path())["drv"] == "Driftwood.Freight.Driver"
      s = spec(target: dir, abbrev: "drv")
      assert Gen.validate!(s) == :ok
      :ok = Gen.reserve_abbrevs!(s)
      assert Samen.AbbrevRegistry.load(Gen.registry_path(s))["drv"] == "Widgetco.Vertical.Record"

      assert_raise ArgumentError, ~r/Samen/, fn -> Gen.validate!(spec(target: dir, module: "Otherco", abbrev: "aud")) end
    end

    test "the command writes the file, also without a row, and the config of every shape names it", %{dir: dir} do
      for {flags, i} <- Enum.with_index([[], ["--headless"], ["--deploy"], ["--no-reserve-abbrevs"]]) do
        target = Path.join(dir, to_string(i))
        File.mkdir_p!(target)
        args = ~w(--module Widgetco --prefix wg --abbrev wid --no-compile --target #{target}) ++ flags
        ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Samen.Gen.App.run(args) end)

        app = Path.join(target, "widgetco")
        config = app |> Path.join("config/config.exs") |> Config.Reader.read!(env: :test)
        assert config[:samen_core][:abbrev_registry] == Path.join(app, "priv/abbrev_registry.json"), inspect(flags)
        rows = Samen.AbbrevRegistry.load(config[:samen_core][:abbrev_registry])
        assert map_size(rows) == if(flags == ["--no-reserve-abbrevs"], do: 0, else: 2)
      end
    end
  end

  describe "Samen by its git tag (ADR-062 section 5)" do
    test "every package has the tag and its directory, and samen_core stands for the one the others name" do
      b = Gen.bindings(spec(tag: "v1.2.3", billing: "stripe", deploy: true))
      at = ~s(git: "https://github.com/ckluis/samen.git", tag: "v1.2.3", subdir: )
      assert b["samen_core_dep"] == at <> ~s("samen_core", override: true)
      assert b["samen_web_dep"] == at <> ~s("samen_web")
      assert b["samen_adapter_dep"] == at <> ~s(")
      assert b["payments_mix_dep"] =~ "{:samen_stripe, " <> at <> ~s("samen_stripe"},)
      assert {b["payments_dockerfile_mix"], b["payments_dockerfile_src"]} == {"", ""}
      assert b["samen_core_path"] == "deps/samen_core/samen_core"
      assert Gen.bindings(spec(web: false, tag: "v1.2.3", repo: "git@example.test:mirror/samen.git"))["samen_core_dep"] =~ ~s(git: "git@example.test:mirror/samen.git", tag: "v1.2.3")

      # CONTROL: without a tag the same bindings are paths
      p = Gen.bindings(spec(target: Gen.default_target(), billing: "stripe", deploy: true))
      assert p["samen_core_dep"] == ~s(path: "../samen_core") and p["samen_adapter_dep"] == ~s(path: "../samen_web/../)
      assert p["payments_mix_dep"] =~ ~s({:samen_stripe, path: "../samen_web/../samen_stripe"},) and p["payments_dockerfile_src"] =~ "COPY samen_stripe"
    end

    test "only the release the generator is of can be named, and none before 0.9" do
      assert Gen.check_tag(spec(tag: "v1.2.3"), "1.2.3") == :ok
      assert Gen.check_tag(spec(tag: "v1.0.0-rc.1"), "1.0.0-rc.1") == :ok
      for version <- ["0.9.0", "0.9.1"], do: assert(Gen.check_tag(spec(tag: "v" <> version), version) == :ok)
      assert Gen.check_tag(spec(), "0.1.0") == :ok

      for tag <- ["1.2.3", "v1.2.4", "main", ""] do
        assert {:error, reason} = Gen.check_tag(spec(tag: tag), "1.2.3")
        assert reason =~ "--tag must be v1.2.3"
      end

      for version <- ["0.1.0", "0.8.9", "0.9.0-rc.1"] do
        assert {:error, reason} = Gen.check_tag(spec(tag: "v" <> version), version)
        assert reason =~ "no release to depend on before v0.9.0 "
      end

      assert {:error, reason} = Gen.check_tag(spec(repo: "https://example.test/samen.git"), "1.2.3")
      assert reason =~ "pass both"
      for repo <- [~s(x", path: "y), "a b", "-upload"], do: assert({:error, "--repo is the address" <> _} = Gen.check_tag(spec(tag: "v1.2.3", repo: repo), "1.2.3"))
    end

    test "the command asks it before it writes" do
      dir = Path.join(System.tmp_dir!(), "samen_gen_tag_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      args = ~w(--module Widgetco --prefix wg --abbrev wid --no-compile --target #{dir})
      assert_raise ArgumentError, ~r/--tag/, fn -> Mix.Tasks.Samen.Gen.App.run(args ++ ["--tag", "v0.0.1"]) end
      assert_raise ArgumentError, ~r/--repo/, fn -> Mix.Tasks.Samen.Gen.App.run(args ++ ["--repo", "https://example.test/samen.git"]) end
      assert File.ls!(dir) == []
    end
  end

  describe "samen_core_rel_path/1" do
    test "a direct sibling resolves to ../samen_core" do
      s = spec(target: Gen.default_target())
      assert Gen.samen_core_rel_path(s) == "../samen_core"
    end

    test "a nested scratch parent resolves with extra .. segments" do
      s = spec(target: Path.join(Gen.default_target(), "_scratch"))
      assert Gen.samen_core_rel_path(s) == "../../samen_core"
    end
  end

  describe "AGENTS.md (AX-3 — agent instructions travel with every generated app)" do
    for {label, args} <- [headless: [false, false], web: [true, false], api: [true, true], deploy: [true, true, true]] do
      test "#{label} apps emit a rendered AGENTS.md with the gate, failure index and hands-off rules" do
        {"AGENTS.md", template} =
          Enum.find(apply(Samen.Gen.Templates, :files, unquote(args)), &(elem(&1, 0) == "AGENTS.md"))

        out = Gen.render(template, Gen.bindings(spec()))

        refute out =~ "<%=", "every binding must be substituted"
        assert out =~ "# Widgetco"
        assert out =~ "MIX_ENV=test bash ci.sh"
        assert out =~ "widgetco CI gate: ALL PASSED"
        assert out =~ "docs/guides/gate-failures.md"
        assert out =~ "mix samen.abbrev.reserve --abbrev <abc>"
        assert out =~ "NEVER add or edit rows"
        assert out =~ "schema.dict.json"
        assert out =~ "## Upgrading samen"
        assert out =~ "github.com/ckluis/samen/tree/main/docs/upgrade/"
        assert length(String.split(out, "\n")) <= 80
      end
    end
  end

  describe "render/2 template substitution" do
    test "replaces <%= key %> tokens and leaves unrelated text intact" do
      out = Gen.render("app=<%= otp_app %> mod=<%= module %> x<%= abbrev %>y", Gen.bindings(spec()))
      assert out == "app=widgetco mod=Widgetco xwidy"
    end
  end

  # ------------------------------------------------------------------ WS-D D2: --web
  describe "the kernel delegate migration (ADR-055)" do
    @kernel_path "priv/repo/migrations/20260705120000_samen_kernel.exs"

    defp migration_paths(files), do: files |> Enum.map(&elem(&1, 0)) |> Enum.filter(&String.contains?(&1, "priv/repo/migrations/"))

    test "every emitted set carries exactly ONE kernel delegate, after the catalog and the audit event tier" do
      for files <- [
            Samen.Gen.Templates.files(false, false),
            Samen.Gen.Templates.files(true, false),
            Samen.Gen.Templates.files(true, true)
          ] do
        paths = migration_paths(files)
        assert Enum.count(paths, &(&1 == @kernel_path)) == 1
        # the delegate writes catalog rows, so the catalog tables come first; a nine-table template per kernel table
        # (the old shape) would be a path of its own
        assert Enum.sort(paths) == paths
        assert Enum.find_index(paths, &(&1 == @kernel_path)) > Enum.find_index(paths, &String.ends_with?(&1, "_catalog_tables.exs"))
        assert Enum.find_index(paths, &(&1 == @kernel_path)) > Enum.find_index(paths, &String.ends_with?(&1, "_aud_event.exs"))
      end
    end

    test "every generated application refuses to boot against a database without the kernel schema (ADR-055)" do
      for files <- [Samen.Gen.Templates.files(false, false), Samen.Gen.Templates.files(true, true)] do
        {_, template} = Enum.find(files, &(elem(&1, 0) == "lib/<%= otp_app %>/application.ex"))
        out = Gen.render(template, Gen.bindings(spec()))
        assert out =~ "Samen.Schema.Status.checked(Widgetco.Repo, Application.get_env(:widgetco, :start_repo?, true))"
        # and it refuses before a job runs or a request is answered: the checks are the child after the repo, and come before both
        {at, _} = :binary.match(out, "{Samen.Schema.Status, Widgetco.Repo},\n")
        assert {repo, _} = :binary.match(out, "Widgetco.Repo,\n")
        assert {oban, _} = :binary.match(out, "{Oban, ")
        assert repo < at and at < oban
        assert :binary.match(binary_part(out, 0, at), "WidgetcoWeb.Endpoint]") == :nomatch
      end
    end

    test "the delegate is short, pins the framework's newest version, and names this app's repo and otp_app" do
      files = Samen.Gen.Templates.files(true, true)
      {_, template} = Enum.find(files, &(elem(&1, 0) == @kernel_path))
      out = Gen.render(template, Gen.bindings(spec()))

      assert {:ok, _} = Code.string_to_quoted(out)
      assert out =~ "defmodule Widgetco.Repo.Migrations.SamenKernel do"
      assert out =~ "Samen.Schema.up(__MODULE__, version: #{Samen.Schema.latest_version()}, otp_app: :widgetco, repo: Widgetco.Repo)"
      assert out =~ "Samen.Schema.down(__MODULE__, version: 0, otp_app: :widgetco, repo: Widgetco.Repo)"
      # consent to destroy rows is never in the file
      refute out =~ "allow_data_loss"
      # a delegate carries no DDL of its own
      refute out =~ "CREATE TABLE"
      refute out =~ "create table"
      assert length(String.split(out, "\n")) < 30
    end

    test "the kernel tables a generated app never had are created by the delegate and by no other emitted migration" do
      files = Samen.Gen.Templates.files(true, true)
      b = Gen.bindings(spec())

      owners =
        for table <- Samen.Schema.V01.tables(), table != "samen_schema_version" do
          creators =
            for {path, template} <- files,
                String.contains?(path, "priv/repo/migrations/"),
                Gen.render(template, b) =~ ~r/(CREATE TABLE|create table\(:?)\s*#{table}\b/i,
                do: path

          {table, creators}
        end

      # the delegate names none of them (the framework body does); no other emitted migration creates them either, which is
      # exactly why a generated app lacked them before the delegate existed
      assert Enum.all?(owners, fn {_table, creators} -> creators == [] end)

      # POSITIVE CONTROL: the same scan finds the tables the substrate templates DO create
      for {table, path} <- [{"rvq_reveal_request", "_reveal_grants.exs"}, {"aud_event", "_aud_event.exs"}] do
        found =
          for {p, template} <- files,
              String.contains?(p, "priv/repo/migrations/"),
              Gen.render(template, b) =~ ~r/(CREATE TABLE|create table\(:?)\s*#{table}\b/i,
              do: p

        assert [one] = found
        assert String.ends_with?(one, path)
      end
    end

    test "what the Vertical module claims about the substrate is true: it names the delegate, and the delegate is emitted" do
      for files <- [Samen.Gen.Templates.files(false, false), Samen.Gen.Templates.files(true, true)] do
        {_, vertical} = Enum.find(files, &(elem(&1, 0) == "lib/<%= otp_app %>/vertical.ex"))
        assert vertical =~ "20260705120000_samen_kernel.exs"
        assert vertical =~ "hash chain"
        assert @kernel_path in Enum.map(files, &elem(&1, 0))
      end
    end
  end

  describe "files/2 conditional emission (ADR-022)" do
    test "headless file set is EXACTLY the original data-only emission (AC-G4-10)" do
      assert Enum.map(Samen.Gen.Templates.files(false, false), &elem(&1, 0)) == @headless_paths
      # The files/1 convenience head follows the flag pairing (headless ⇒ no api).
      assert Samen.Gen.Templates.files(false) == Samen.Gen.Templates.files(false, false)
    end

    test "web-only file set = the headless paths + the 9 web emissions, in order (AC-G4-1)" do
      assert Enum.map(Samen.Gen.Templates.files(true, false), &elem(&1, 0)) ==
               @headless_paths ++ @web_only_paths ++ @account_paths
    end

    test "headless templates carry NO web dependency (byte-level red path)" do
      rendered =
        for {path, template} <- Samen.Gen.Templates.files(false, false), into: %{} do
          {path, Gen.render(template, Gen.bindings(spec(web: false)))}
        end

      refute rendered["mix.exs"] =~ "phoenix"
      refute rendered["mix.exs"] =~ "samen_web"
      refute rendered["mix.exs"] =~ "bandit"
      refute rendered["mix.exs"] =~ "ash_json_api"
      refute rendered["config/config.exs"] =~ "Endpoint"
      refute rendered["config/config.exs"] =~ "PubSub"
      refute rendered["lib/<%= otp_app %>/application.ex"] =~ "Endpoint"
    end

    test "web mix.exs/config/application gain the web deps + plane (AC-G4-1)" do
      b = Gen.bindings(spec())

      rendered =
        for {path, template} <- Samen.Gen.Templates.files(true, false), into: %{} do
          {Gen.render(path, b), Gen.render(template, b)}
        end

      mix_exs = rendered["mix.exs"]
      assert mix_exs =~ ~s({:samen_web, path:)
      assert mix_exs =~ ~s({:phoenix, "~> 1.7 and >= 1.8.18"})
      assert mix_exs =~ ~s({:phoenix_live_view, "~> 1.0 and >= 1.2.17"})
      assert mix_exs =~ ~s({:phoenix_html, "~> 4.1 and >= 4.4.0"})
      assert mix_exs =~ ~s({:bandit, "~> 1.14 and >= 1.14.1"})
      assert mix_exs =~ ~s({:phoenix_pubsub, "~> 2.1"})

      config = rendered["config/config.exs"]
      assert config =~ "config :widgetco, WidgetcoWeb.Endpoint"
      assert config =~ "adapter: Bandit.PhoenixAdapter"
      assert config =~ "pubsub_server: Widgetco.PubSub"
      for suite <- ["Identity", "Primitives", "Approvals", "Billing", "Support"], do: assert(length(String.split(config, "  Samen.Scopes.#{suite},\n")) == 3)
      assert config =~ ~s(config :widgetco, :operator_org_id)
      # The Samen UI stylesheet is served from the samen_web dep (ADR-009).
      assert rendered["lib/widgetco_web/endpoint.ex"] =~
               ~s(from: {:samen_web, "priv/static/assets"})

      assert rendered["lib/widgetco_web/endpoint.ex"] =~ "samen_ui.css"

      app = rendered["lib/widgetco/application.ex"]
      assert app =~ "{Phoenix.PubSub, name: Widgetco.PubSub}"
      assert app =~ "WidgetcoWeb.Endpoint"
    end

    test "the emitted router mounts framework macros ONLY — zero authored LiveViews (AC-G4-1)" do
      b = Gen.bindings(spec())

      {_, router_t} =
        Enum.find(Samen.Gen.Templates.files(true, false), fn {p, _} -> p =~ "router" end)

      router = Gen.render(router_t, b)

      # The default mount set: the home page, the record screen, notifications and the
      # operator plane (+ the session write), via Samen.Web.Router macros, and the pages of the Billing suite, in which an
      # organisation bills its own customers (switched off in the config).
      assert router =~ "import Samen.Web.Router"
      assert [_, _] = String.split(router, "samen_module_routes(")
      assert router =~ "samen_module_routes(:billing, Samen.Scopes.Billing,"
      assert router =~ "samen_notifications_routes(:notifications, Samen.Scopes.Primitives,"
      assert router =~ "samen_operator_routes(Samen.Scopes.Identity,"
      assert router =~ "samen_session_routes(namespace: Samen.Scopes.Identity, repo: Widgetco.Repo, labels: @current_org_labels)"
      # ADR-056 D4: the operator's masked drill-in shows the resource the tenant's record screen shows.
      assert router =~ "records: [domain: Widgetco.Vertical, resource: Widgetco.Vertical.Record],"
      assert router =~ "flags_namespace: Samen.Scopes.Primitives"

      # A9 (T10) — the FULL auth spine is emitted by DEFAULT: the ADR-035 §5 identity
      # surfaces (signup→verify→invite) + the A8 first-run onboarding wizard, over the
      # framework's Identity, zero hand-edits.
      assert router =~ ~s|samen_auth_routes(\n      namespace: Samen.Scopes.Identity,\n      repo: Widgetco.Repo,\n      labels: %{tenant_landing: "/home"}\n    )|
      assert router =~ "samen_onboarding_routes(Samen.Scopes.Identity, repo: Widgetco.Repo, labels: @current_org_labels)"
      assert router =~ "samen_home_routes(Samen.Scopes.Identity, repo: Widgetco.Repo, labels: @current_org_labels)"

      # Addendum 3 / ADR-045 §2 — the `:authn` prod-safety gate is wired on every tenant mount
      # by default (ARMED BY DEFAULT in prod), so a generated prod app never resolves an arbitrary
      # org via `?org=`; the `:identity_namespace` seam is co-wired so an armed host derives the
      # caller's REAL Membership role for admin writes (ADR-045 §4.4) rather than failing closed.
      assert router =~ "@current_org_labels %{"
      assert router =~ "authn: {:app_env, :widgetco, :auth_required?}"
      assert router =~ "identity_namespace: Samen.Scopes.Identity"

      # T117 (P9-F1 fix) — the OPERATOR control plane is conn-gated in prod. The generated
      # router declares the `:require_authenticated_operator` pipeline over `Samen.Web.AuthGate`
      # and pipes the operator scope through it (NOT the bare `:browser` pipeline), so a deployed
      # prod app redirects an anonymous `/operator/*` request to `/login`. Mirrors driftwood's
      # `plug(DriftwoodWeb.Auth)` house gate, scoped to the operator plane.
      assert router =~ "pipeline :require_authenticated_operator do"
      assert router =~ "plug(Samen.Web.AuthGate, otp_app: :widgetco, namespace: Samen.Scopes.Identity)"
      # operator authority is membership of the configured operator organisation, read from the framework sign-in
      assert router =~ "operator_authority: {Samen.Web.Operator.Authz, :operator_org_member_role, [:widgetco, Samen.Scopes.Identity]}"
      assert router =~ "identity_namespace: Samen.Scopes.Identity,\n        # WS-B B6"
      assert router =~ "pipe_through([:browser, :require_authenticated_operator])"

      assert router =~ ~s{get("/healthz", PageController, :healthz)}
      # F1.2 — the readiness route sits alongside liveness (Repo/KMS/Oban probe).
      assert router =~ ~s{get("/readyz", PageController, :readyz)}

      # Zero authored LiveView modules: the ONLY module defined is the router itself,
      # and no live/2 route is declared outside the framework macros.
      assert Regex.scan(~r/defmodule /, router) |> length() == 1
      refute router =~ ~r/^\s+live\(/m
      refute router =~ "use Phoenix.LiveView"
    end

    test "the emitted layouts is a one-liner over the extracted Samen.Web.Layouts (ADR-022)" do
      b = Gen.bindings(spec())

      {_, layouts_t} =
        Enum.find(Samen.Gen.Templates.files(true, false), fn {p, _} -> p =~ "layouts" end)

      layouts = Gen.render(layouts_t, b)

      assert layouts =~ ~s(use Samen.Web.Layouts, title: "Widgetco")
      # The shell HTML is inherited, never re-emitted (the §3 drift guard).
      refute layouts =~ "<html"
      refute layouts =~ "inner_content"
    end

    test "web bindings derive the salts/port/paths deterministically" do
      b = Gen.bindings(spec())

      assert b["http_port"] == "4050"
      assert String.length(b["secret_key_base"]) >= 64
      assert b["secret_key_base"] =~ "widgetco_local_dogfood_secret_key_base_"
      # an abbrev of the framework's own domains is no binding: the app writes none of their names
      refute Enum.any?(["p_nt", "o_org", "o_key", "approval_abbrev", "bc", "o_sev", "o_csat_token"], &Map.has_key?(b, &1))

      # Headless bindings carry NO web keys (the substitution engine stays exact).
      hb = Gen.bindings(spec(web: false))
      refute Map.has_key?(hb, "http_port")
      refute Map.has_key?(hb, "samen_web_path")
    end

    test "samen_web_rel_path resolves the sibling samen_web like samen_core's" do
      s = spec(target: Gen.default_target())
      assert Gen.samen_web_rel_path(s) == "../samen_web"
    end
  end

  # ------------------------------------------------------------------ WS-D D3: --api
  describe "the api flag (WS-D D3, ADR-022)" do
    test "api? defaults to web? (ON with the web layer, OFF under --headless)" do
      assert spec().api? == true
      assert Gen.build_spec(
               module: "Widgetco",
               prefix: "wg",
               abbrev: "wid",
               target: "/tmp/samen_gen_test_target",
               web: false
             ).api? == false
    end

    test "red: api WITHOUT the web layer fails closed (the host router forwards /api/v1)" do
      assert_raise ArgumentError, ~r/--api requires the web layer/, fn ->
        Gen.validate_against!(spec(web: false, api: true), %{})
      end
    end

    test "red: files(false, true) has NO clause — an api-without-web file set cannot exist" do
      # `apply/3` keeps the deliberately-invalid call out of the compiler's static type
      # pass (which would flag the missing clause as a type warning under
      # --warnings-as-errors) while still proving the runtime fail-closed guarantee.
      assert_raise FunctionClauseError, fn ->
        apply(Samen.Gen.Templates, :files, [false, true])
      end
    end

    test "full file set = headless + web + the 7 api + the 3 seed emissions, in order (AC-G4-2/4)" do
      assert Enum.map(Samen.Gen.Templates.files(true, true), &elem(&1, 0)) ==
               @headless_paths ++ @web_only_paths ++ @account_paths ++ @api_only_paths ++ @seeds_paths

      # files/1 with web on defaults api on (the ADR-022 default pairing).
      assert Samen.Gen.Templates.files(true) == Samen.Gen.Templates.files(true, true)
    end

    test "web-only (--no-api) emits NO api file and no ash_json_api dep (red path)" do
      web_only = Samen.Gen.Templates.files(true, false)
      paths = Enum.map(web_only, &elem(&1, 0))

      for api_path <- @api_only_paths, do: refute(api_path in paths)
      # The seeds ride with the full running product (they anchor on the API's data);
      # the headless/web-only sets do NOT emit them.
      for seed_path <- @seeds_paths, do: refute(seed_path in paths)

      {_, mix_t} = Enum.find(web_only, fn {p, _} -> p == "mix.exs" end)
      refute Gen.render(mix_t, Gen.bindings(spec(api: false))) =~ "ash_json_api"

      {_, vertical_t} = Enum.find(web_only, fn {p, _} -> p =~ "vertical" end)
      refute Gen.render(vertical_t, Gen.bindings(spec(api: false))) =~ "json_api"
    end
  end

  # The full (web + api) file set rendered with the default Widgetco spec — the
  # D3 assertions below read individual files out of it. Module-level (defp is not
  # permitted inside `describe`).
  defp rendered_api_files do
    b = Gen.bindings(spec())

    for {path, template} <- Samen.Gen.Templates.files(true, true), into: %{} do
      {Gen.render(path, b), Gen.render(template, b)}
    end
  end

  describe "the api emission (WS-D D3 — deny-by-default allowlist + bounded read)" do
    test "mix.exs gains the ash_json_api dep (AC-G4-2)" do
      assert rendered_api_files()["mix.exs"] =~ ~s({:ash_json_api, "~> 1.9"})
    end

    test "the authored resource carries the DENY-BY-DEFAULT json_api allowlist + bounded :api_read (AC-G4-3)" do
      vertical = rendered_api_files()["lib/widgetco/vertical.ex"]

      # The AshJsonApi extensions (the demo Contact idiom).
      assert vertical =~ "extensions: [AshJsonApi.Domain]"
      assert vertical =~ "extensions: [AshJsonApi.Resource]"

      # The allowlist: EXACTLY the non-PII catalog fields.
      assert vertical =~ ~s{show_fields([:id, :name, :segment])}
      assert vertical =~ ~s{type("record")}

      # THE RED PATH (deny-by-default): the vault field `secret` lives ON the resource
      # (pii_attribute) but NOT on the allowlist; `org_id` likewise.
      [show_fields_line] =
        vertical |> String.split("\n") |> Enum.filter(&(&1 =~ "show_fields(["))

      refute show_fields_line =~ "secret"
      refute show_fields_line =~ "org_id"
      assert vertical =~ ~r/pii_attribute\(:secret, :string,\s+vault: :pii_sensitive,/

      # F3.7 — the filter surface matches the serialization surface.
      assert vertical =~ "derive_filter?(false)"

      # The BOUNDED api_read the routes bind to (default_limit 50 / max_page_size 200).
      assert vertical =~ "read :api_read do"
      assert vertical =~ "default_limit: 50"
      assert vertical =~ "max_page_size: 200"
      assert vertical =~ "paginate_by_default?: true"
      assert vertical =~ ~s{base("/records")}
      assert vertical =~ "get(:api_read)"
      assert vertical =~ "index(:api_read)"
    end

    test "the api endpoint pipeline is ErrorHints → KeyAuthPlug → the INHERITED PageLimitClamp → UnsupportedFilter → AshJsonApi router (AC-G4-2, §3 drift guard)" do
      files = rendered_api_files()
      endpoint = files["lib/widgetco_web/api/endpoint.ex"]

      assert endpoint =~ "use Plug.Builder"
      assert endpoint =~ "plug(WidgetcoWeb.Api.KeyAuthPlug)"
      assert endpoint =~ "plug(Samen.Web.Api.PageLimitClamp)"
      assert endpoint =~ "plug(WidgetcoWeb.Api.Router)"

      # Pipeline ORDER: the error hints wrap everything, then auth → clamp → filter refusal → router.
      [hints_idx, auth_idx, clamp_idx, filter_idx, router_idx] =
        for probe <- [
              "plug(Samen.Api.Help.ErrorHints, router: WidgetcoWeb.Api.Router)",
              "plug(WidgetcoWeb.Api.KeyAuthPlug)",
              "plug(Samen.Web.Api.PageLimitClamp)",
              "plug(Samen.Api.UnsupportedFilter, router: WidgetcoWeb.Api.Router)",
              "plug(WidgetcoWeb.Api.Router)"
            ] do
          {idx, _} = :binary.match(endpoint, probe)
          idx
        end

      assert hints_idx < auth_idx and auth_idx < clamp_idx and clamp_idx < filter_idx and filter_idx < router_idx

      # §3 drift guard: the clamp is inherited from samen_web — NEVER re-emitted as a
      # local mirror (the demo mirror exists only because demo is samen_core-only).
      refute endpoint =~ "defmodule WidgetcoWeb.Api.PageLimitClamp"
      refute Map.has_key?(files, "lib/widgetco_web/api/page_limit_clamp.ex")

      router = files["lib/widgetco_web/api/router.ex"]
      assert router =~ "use AshJsonApi.Router,"
      assert router =~ "domains: [Widgetco.Vertical, Samen.Scopes.Support],"
      assert router =~ ~s{prefix: "/api/v1"}
    end

    test "the host router forwards /api/v1 to the api endpoint (the driftwood idiom)" do
      router = rendered_api_files()["lib/widgetco_web/router.ex"]
      assert router =~ ~s{forward("/api/v1", WidgetcoWeb.Api.Endpoint)}

      # `/api/help` is mounted beside it, with the host's own router and key plug.
      assert router =~ ~s{forward("/api/help", Samen.Api.Help.Endpoint,}
      assert router =~ "router: WidgetcoWeb.Api.Router,"
      assert router =~ "key_auth: WidgetcoWeb.Api.KeyAuthPlug"

      # Still zero authored LiveViews (the AC-G4-1 invariant holds under --api).
      assert Regex.scan(~r/defmodule /, router) |> length() == 1
      refute router =~ ~r/^\s+live\(/m
    end

    test "the host router mounts the MCP server over the API's own router and key plug, ahead of every browser scope" do
      router = rendered_api_files()["lib/widgetco_web/router.ex"]
      mount = "samen_mcp_route(router: WidgetcoWeb.Api.Router, key_auth: WidgetcoWeb.Api.KeyAuthPlug)"
      assert [before_mount, after_mount] = String.split(router, "\n  " <> mount <> "\n")
      refute before_mount =~ "pipe_through"
      assert after_mount =~ "pipe_through(:browser)"

      # CONTROL: an app without the API has no key plug to mount it with.
      {_, web_only} = Enum.find(Samen.Gen.Templates.files(true, false), fn {p, _} -> p =~ "_web/router.ex" end)
      refute web_only =~ "samen_mcp_route"
    end

    test "the key map names the key, so the MCP rate limit and telemetry count it by its id" do
      plug = rendered_api_files()["lib/widgetco_web/api/key_auth_plug.ex"]
      assert [_, map] = Regex.run(~r/key = %\{\n(.*?)\n\s+\}/s, plug)
      assert map =~ "id: to_string(key_row.id),"
    end

    test "the generated MCP and key-scope tests ride with the API, each with a control, and the parity seam is test-only" do
      files = rendered_api_files()

      for path <- ["test/api_key_scope_guard_test.exs", "test/mcp_parity_test.exs"] do
        assert files[path] =~ ~s{test "CONTROL: }, path
        assert {:ok, _} = Code.string_to_quoted(files[path])
      end

      seam = "config :samen_core, :mcp_ash_alone_for_test, true"
      assert files["config/test.exs"] =~ seam
      for path <- ["config/config.exs", "config/dev.exs", "config/prod.exs", "config/runtime.exs"], do: refute(files[path] =~ seam, path)

      # CONTROL: an app without the API gets neither the seam nor a marker line of its region.
      {_, web_only} = Enum.find(Samen.Gen.Templates.files(true, false), fn {p, _} -> p == "config/test.exs" end)
      refute web_only =~ "mcp_ash_alone_for_test"
      for config <- [web_only, files["config/test.exs"]], do: refute(config =~ "@@")
    end

    test "ci.sh checks the generated MCP tools" do
      ci = rendered_api_files()["ci.sh"]
      assert ci =~ "\nmix samen.verify.tool_actor_identity\n"
      assert ci =~ "\nmix samen.verify.tool_surface\n"
      assert ci =~ "\nmix samen.verify.suite_gates\n"
    end

    test "the KeyAuthPlug resolves keys off the framework's Identity, fail closed" do
      plug = rendered_api_files()["lib/widgetco_web/api/key_auth_plug.ex"]

      assert plug =~ "Samen.Scopes.Identity.ApiKey"
      assert plug =~ "Samen.Scopes.Identity.Membership"
      # the digest + not-revoked + not-expired conditions live in ONE shared query
      # (`Samen.Scope.ApiKey.active_query/3`, behaviour-tested in samen_web identity_authz_test)
      assert plug =~ "Samen.Scope.ApiKey.active_query(Samen.Scopes.Identity.ApiKey, digest, now)"
      refute plug =~ "Ash.Query.filter(token_digest"
      # SHA-256 digest lookup — the raw key is never persisted or compared in clear.
      assert plug =~ ":crypto.hash(:sha256, raw)"
      # Fail closed: no valid key → no actor.
      assert plug =~ "_ -> conn"
    end

    test "ci.sh gains the api_contract + ai_prompt_masking steps (19 steps) and README documents the API" do
      files = rendered_api_files()
      ci = files["ci.sh"]

      assert ci =~ "step 16/19: mix samen.verify.api_contract --version v1"
      assert ci =~ ~s{--snapshot "$APP_DIR/api_contract.v1.json"}
      assert ci =~ ~s{mix samen.verify.openapi --router WidgetcoWeb.Api.Router --version v1 --file "$APP_DIR/openapi.v1.json"}
      # T134: the app re-verifies its OWN AI surface / vault resources (last verify.* step,
      # mirroring demo/ci.sh) — inserted between api_contract and the default suite.
      assert ci =~ "step 17/19: mix samen.verify.ai_prompt_masking"
      assert ci =~ "step 18/19: mix test"
      assert ci =~ "step 19/19: anti-tautology probe"
      # Not the headless template (which totals /18: after T134 renumber).
      refute ci =~ "/18:"

      readme = files["README.md"]
      assert readme =~ "/api/v1"
      assert readme =~ "api_contract.v1.json"
      assert readme =~ "openapi.v1.json"
    end

    test "the gen'd API red-path suite covers bounded/clamp/deny-by-default (AC-G4-3)" do
      files = rendered_api_files()
      api_test = files["test/record_api_test.exs"]

      # Bounded by default + clamped at the cap (the PageLimitClamp e2e pattern) — the
      # seed EXCEEDS the cap so both bounds are non-vacuous.
      assert api_test =~ "@seed 210"
      assert api_test =~ "length(data) == 50"
      assert api_test =~ "page[limit]=10000"
      assert api_test =~ "length(data) == 200"

      # THE RED PATH: the un-allowlisted vault field is absent from every payload,
      # including via ?fields=; positive controls keep it non-vacuous.
      assert api_test =~ ~s{refute Map.has_key?(attrs, "secret")}
      assert api_test =~ "fields[record]=secret"
      assert api_test =~ ~s{assert Map.has_key?(attrs, "name")}
      assert api_test =~ ~s{refute Map.has_key?(attrs, "org_id")}

      api_case = files["test/support/api_case.ex"]
      assert api_case =~ "Samen.Scopes.Identity.ApiKey"
      assert api_case =~ "WidgetcoWeb.Api.KeyAuthPlug.digest(raw)"
      assert api_case =~ "WidgetcoWeb.Api.Endpoint.call"
    end
  end

  describe "the seeds emission (WS-D D4 — vault-aware via Samen.Factory, AC-G4-4)" do
    test "seeds.ex writes through Samen.Factory (the SampleData vault path), not raw Ash" do
      seeds = rendered_api_files()["lib/widgetco/seeds.ex"]

      # The load-bearing idiom: seeded PII routes through Samen.Factory.create!/3 (the
      # same guarded create action a real tenant write takes) — NOT a hand-rolled
      # Ash.Changeset that could skip the vault chokepoint.
      assert seeds =~ "Samen.Factory.create!"
      assert seeds =~ "Widgetco.Vertical.Record"
      # The 🔒 secret is passed as an ordinary attr; the create action vault-routes it.
      assert seeds =~ "secret:"
      assert seeds =~ "def run"
      # Anchored on the well-known operator org so the seeded rows are addressable.
      assert seeds =~ "operator_org_id" or seeds =~ ~s{@org_id}
    end

    test "the <app>.seed mix task wraps Seeds.run/0 after starting the app" do
      task = rendered_api_files()["lib/mix/tasks/widgetco.seed.ex"]

      assert task =~ "defmodule Mix.Tasks.Widgetco.Seed"
      # no HTTP listener (dev config has `server: true`; it would die with :eaddrinuse next to a dev server)
      refute task =~ ~s{@requirements ["app.start"]}
      assert task =~ "Samen.SeedBoot.start!(:widgetco, WidgetcoWeb.Endpoint)"
      assert task =~ "Widgetco.Seeds.run()"
    end

    test "the gen'd seed vault-routing red path scans raw rows for seeded plaintext (AC-G4-4)" do
      test_file = rendered_api_files()["test/seeds_vault_test.exs"]

      # Runs the seeds, then a raw-SQL scan of the physical vault column — the token must
      # be vt_*, and NO seeded plaintext may appear at rest (non-vacuous: it names the
      # exact seeded secrets, so a vault-bypassing seed would flip it to fail).
      assert test_file =~ "Widgetco.Seeds.run()"
      assert test_file =~ ~s{"SELECT pii_wid_secret FROM wid_record}
      assert test_file =~ ~s{String.starts_with?(raw, "vt_")}
      assert test_file =~ "refute raw == plaintext"
    end
  end

  describe "the observability wiring (WS-D D5 — un-forgettable db_statement, AC-G4-6)" do
    test "application.ex splices Samen.Observability.child_specs/1 into the repo plane" do
      # The running product wires observability via the framework helper (which OWNS the
      # db_statement: :disabled default), byte-matching the pawchart reference — NOT
      # hand-copied OpentelemetryEcto.setup calls.
      app = rendered_api_files()["lib/widgetco/application.ex"]

      assert app =~ "Samen.Observability.child_specs(:widgetco)"
      refute app =~ "OpentelemetryEcto.setup"
    end

    test "config.exs sets the un-forgettable db_statement: :disabled + lists otel as a DIRECT dep" do
      files = rendered_api_files()
      config = files["config/config.exs"]
      mix = files["mix.exs"]

      # The config the no_plaintext_pii LogTelemetry tier asserts (config-level check).
      assert config =~ "config :widgetco, :opentelemetry_ecto, db_statement: :disabled"

      # opentelemetry_ecto is a DIRECT dep so the tier (which reads Mix.Project.config
      # [:deps], not transitive apps) SEES the leak surface and arms the assertion —
      # this is what makes the D6 db_statement sabotage non-vacuous.
      assert mix =~ ~s({:opentelemetry_ecto, "~> 1.2"})
    end
  end

  # ------------------------------------------------------------------ WS-D D10: --deploy
  describe "the account task modules are the ones Mix looks up" do
    test "a module with capitals inside (GenflagEA) names its tasks Mix.Tasks.GenflagEa.*, the module Mix expects for `mix genflag_ea.demo.account`" do
      b = Gen.bindings(spec(module: "GenflagEA"))
      assert b["task_module"] == "GenflagEa"

      for {path, template} <- Samen.Gen.Templates.files(true, true, false), String.contains?(path, "mix/tasks"), String.contains?(path, "account") do
        rendered = Gen.render(template, b)
        assert rendered =~ "defmodule Mix.Tasks.GenflagEa.", "#{path}: #{String.slice(rendered, 0, 60)}"
      end
    end
  end

  describe "the seed task module is the one Mix looks up" do
    test "a module with capitals inside (GenflagEA) names its seed task Mix.Tasks.GenflagEa.Seed, the module Mix expects for `mix genflag_ea.seed`" do
      b = Gen.bindings(spec(module: "GenflagEA"))

      {_path, template} =
        Enum.find(Samen.Gen.Templates.files(true, true, false), fn {path, _} -> String.ends_with?(path, ".seed.ex") end)

      rendered = Gen.render(template, b)
      assert rendered =~ "defmodule Mix.Tasks.GenflagEa.Seed do", String.slice(rendered, 0, 60)
    end
  end

  describe "the deploy flag (WS-D D10, ADR-024 — opt-in, fail-honest)" do
    test "deploy? defaults OFF (opt-in — AC-G16 / ADR-024 §2.6)" do
      assert spec().deploy? == false
      assert spec(deploy: true).deploy? == true
    end

    test "red: --deploy WITHOUT the web layer fails closed (runtime.exs/fly.toml need the endpoint)" do
      assert_raise ArgumentError, ~r/--deploy requires the web layer/, fn ->
        Gen.validate_against!(spec(web: false, deploy: true), %{})
      end
    end

    test "red: files(false, _, true) has NO clause — a deploy-without-web file set cannot exist" do
      # apply/3 keeps the deliberately-invalid call out of the compiler's static type pass.
      assert_raise FunctionClauseError, fn ->
        apply(Samen.Gen.Templates, :files, [false, false, true])
      end
    end

    test "full deploy set = headless + web + api + seeds + the 5 deploy emissions, in order (AC-G16-1)" do
      assert Enum.map(Samen.Gen.Templates.files(true, true, true), &elem(&1, 0)) ==
               @headless_paths ++ @web_only_paths ++ @account_paths ++ @api_only_paths ++ @seeds_paths ++
                 @deploy_paths

      # files/2 never emits the deploy layer (default OFF) — it equals files/3 with deploy? false.
      assert Samen.Gen.Templates.files(true, true) == Samen.Gen.Templates.files(true, true, false)
    end

    test "deploy on a --no-api web app appends the deploy files onto the web-only base" do
      paths = Enum.map(Samen.Gen.Templates.files(true, false, true), &elem(&1, 0))
      assert paths == @headless_paths ++ @web_only_paths ++ @account_paths ++ @deploy_paths
    end

    test "the default set (no --deploy) emits NONE of the deploy files (red path)" do
      paths = Enum.map(Samen.Gen.Templates.files(true, true, false), &elem(&1, 0))
      for deploy_path <- @deploy_paths, do: refute(deploy_path in paths)
    end
  end

  # The full deploy file set rendered with the default Widgetco spec (deploy ON).
  defp rendered_deploy_files do
    b = Gen.bindings(spec(deploy: true))

    for {path, template} <- Samen.Gen.Templates.files(true, true, true), into: %{} do
      {Gen.render(path, b), Gen.render(template, b)}
    end
  end

  describe "config/runtime.exs is fail-closed (WS-D D10 / AC-G16-2)" do
    setup do
      %{runtime: rendered_deploy_files()["config/runtime.exs"]}
    end

    test "reads every required secret, gated to :prod", %{runtime: rt} do
      assert rt =~ "if config_env() == :prod do"

      for var <- ~w(DATABASE_URL SECRET_KEY_BASE PHX_HOST) do
        assert rt =~ var, "runtime.exs must read the required secret #{var}"
      end
    end

    test "each secret is read through the fail-closed fetch_secret! (raises named on missing)",
         %{runtime: rt} do
      # The reader raises a NAMED error (the missing var interpolated) rather than a
      # silent insecure boot — the ADR-024 boot-honest guarantee.
      assert rt =~ "fetch_secret! = fn var, hint ->"
      assert rt =~ ~s|raise|
      assert rt =~ "is missing the required secret environment variable \#{var}"
      # An EMPTY secret is treated as missing (also fail-closed).
      assert rt =~ "is set but EMPTY"

      # Every required secret is routed through fetch_secret! (no bare System.get_env
      # fallback for a required one): the var name appears as the first arg of a
      # `fetch_secret!.(` call (indentation-agnostic).
      for var <- ~w(DATABASE_URL SECRET_KEY_BASE PHX_HOST) do
        assert Regex.match?(~r/fetch_secret!\.\(\s*"#{var}"/, rt),
               "required secret #{var} must be read through the fail-closed fetch_secret!"
      end
    end

    test "selects the file-backed key store (vault keystore); the raise-only AWS skeleton is not configured", %{runtime: rt} do
      # code lines, not comments: a comment may name the variable or the skeleton
      code = for line <- String.split(rt, "\n"), not String.starts_with?(String.trim(line), "#"), do: line
      code = Enum.join(code, "\n")
      assert code =~ "config :samen_core, :kms_adapter, Samen.Kms.FileBacked"
      refute code =~ "AwsKmsDynamo"
      refute code =~ "aws_kms_dynamo_enabled"
    end

    test "NO insecure dev fallback (empty password / localhost) in the prod runtime", %{runtime: rt} do
      refute rt =~ ~s(password: "")
      refute rt =~ ~s(hostname: "localhost")
    end
  end

  describe "fly.toml + Dockerfile + release (WS-D D10 / AC-G16-1)" do
    setup do
      %{files: rendered_deploy_files()}
    end

    test "fly.toml binds the endpoint port, the /readyz check, and a migrate release_command",
         %{files: f} do
      fly = f["fly.toml"]
      # The endpoint port the web plane owns (default 4050).
      assert fly =~ "internal_port = 4050"
      assert fly =~ "[http_service]"
      assert fly =~ "[[http_service.checks]]"
      # F1.2: the traffic gate hits the READINESS probe, not the static-200 liveness route —
      # a machine whose Postgres/KMS/Oban is down is drained, not sent traffic it can only 500.
      assert fly =~ ~s(path = "/readyz")
      refute fly =~ ~s(path = "/healthz")
      assert fly =~ "release_command"
      assert fly =~ "Widgetco.Release.migrate"
    end

    test "fly.toml is structurally-valid TOML (parses into sections + key=value pairs)",
         %{files: f} do
      # A focused structural validator (no TOML dep): every non-blank, non-comment line is
      # either a `[section]` / `[[array]]` header or a `key = value` pair; brackets balance.
      # This is the ADR-024 proof bound ("fly.toml parses") without a live `fly` call.
      assert toml_structurally_valid?(f["fly.toml"])
    end

    test "the release module runs migrations without Mix (release-safe)", %{files: f} do
      rel = f["lib/widgetco/release.ex"]
      assert rel =~ "defmodule Widgetco.Release do"
      assert rel =~ "def migrate do"
      assert rel =~ "Ecto.Migrator"
      # No Mix at runtime.
      refute rel =~ "Mix."
    end

    test "the Dockerfile is a two-stage mix release build over the monorepo context", %{files: f} do
      docker = f["Dockerfile"]
      assert docker =~ "AS builder"
      assert docker =~ "mix release"
      assert docker =~ "COPY samen_core"
      assert docker =~ "COPY samen_web"
      assert docker =~ ~s(CMD ["/app/bin/widgetco", "start"])
    end
  end

  describe "docs/runbooks/deploy.md operator-TODO block (WS-D D10 / AC-G16-3)" do
    setup do
      %{runbook: rendered_deploy_files()["docs/runbooks/deploy.md"]}
    end

    test "has an explicit Operator TODO section", %{runbook: rb} do
      assert rb =~ "## Operator TODO"
    end

    test "the Operator TODO names all four human prerequisites", %{runbook: rb} do
      todo = rb |> String.split("## Operator TODO") |> List.last()
      # Fly account, Neon project, key directory, OTLP exporter — the honest carries.
      assert todo =~ ~r/Fly account/i
      assert todo =~ ~r/Neon project/i
      assert todo =~ ~r/key directory/i
      assert todo =~ ~r/OTLP exporter/i
    end

    test "the Operator TODO names the P2-A boot-blockers by consequence (KMS adapter, arming, aud role)",
         %{runbook: rb} do
      todo = rb |> String.split("## Operator TODO") |> List.last()
      # O5: the KMS adapter is a raise-only skeleton — the app REFUSES TO BOOT until wired.
      assert todo =~ ~r/refuses to boot/i
      assert todo =~ "Samen.Kms.assert_prod_adapter_ready!"
      # O4: the aud_event REVOKE role knob.
      assert todo =~ ":aud_event_app_role"
      # V-F1: the armed tenant-gate arming step.
      assert todo =~ "auth_required?"
    end

    test "documents Neon branch-per-env + the secrets checklist (incl. KMS + SECRET_KEY_BASE)",
         %{runbook: rb} do
      assert rb =~ ~r/branch-per-env/i
      assert rb =~ "SECRET_KEY_BASE"
      assert rb =~ "SAMEN_KMS_KEY_DIR"
      assert rb =~ "mix phx.gen.secret"
    end

    test "is honest — no aspirational turnkey 'just run fly deploy'", %{runbook: rb} do
      refute rb =~ ~r/just run `fly deploy`/i
      assert rb =~ "fail-honest"
    end
  end

  # ------------------------------------------------------------------ WS-E: --modules
  # ------------------------------------------------------------------ --billing <provider>
  describe "the payment provider (--billing)" do
    defp rendered(spec) do
      b = Gen.bindings(spec)
      files = Samen.Gen.Templates.files(spec.web?, spec.api?, spec.deploy?) ++ Samen.Gen.Templates.payment_files(spec.billing)
      Map.new(files, fn {path, template} -> {Gen.render(path, b), Gen.render(template, b)} end)
    end

    test "default: none, and no generated file names a payment adapter, a plan page or a webhook endpoint" do
      for s <- [spec(), spec(deploy: true)] do
        assert s.billing == nil

        for {path, content} <- rendered(s), word <- ["samen_stripe", "samen_plan_routes", "samen_webhook_routes()", "STRIPE_", "plans.sync"] do
          refute content =~ word, "#{path}: #{word}"
        end
      end

      # CONTROL: with the option every one of them is there
      all = spec(deploy: true, billing: "stripe") |> rendered() |> Map.values() |> Enum.join()
      for word <- ["samen_stripe", "samen_plan_routes", "samen_webhook_routes()", "STRIPE_", "plans.sync"], do: assert(all =~ word)
    end

    test "with it the app has the plans, the page, the endpoint outside the browser pipeline, and the operator's book as the mirror" do
      files = rendered(spec(billing: " Stripe "))
      assert files["lib/widgetco/plans.ex"] =~ "defmodule Widgetco.Plans do"
      assert files["lib/mix/tasks/widgetco.plans.sync.ex"] =~ "defmodule Mix.Tasks.Widgetco.Plans.Sync do"
      assert files["test/plans_test.exs"] =~ "defmodule Widgetco.PlansTest do"
      assert files["mix.exs"] =~ ~s({:samen_stripe, path: )
      assert files["mix.exs"] =~ ~s("ecto.migrate", "widgetco.plans.sync", "widgetco.demo.account --setup")

      router = files["lib/widgetco_web/router.ex"]
      assert router =~ ~s|  scope "/" do\n    samen_webhook_routes()\n  end|
      assert router =~ "samen_plan_routes(Samen.Scopes.Billing, repo: Widgetco.Repo, labels: @current_org_labels)"
      assert router =~ "{Widgetco.Plans, :choices, []}"

      config = files["config/config.exs"]
      assert config =~ "platform = %{namespace: Samen.Scopes.Billing, repo: Widgetco.Repo, otp_app: :widgetco}"
      for slot <- ["billing_checkout_mirror", "billing_mirror"], do: assert(config =~ ":#{slot}, {Samen.Billing.PlatformMirror, platform}")
      assert config =~ "queues: [webhooks_in: 1]"
    end

    test "a --deploy app copies the adapter into the image, writes its plans from the release, and its runbook says so" do
      files = rendered(spec(deploy: true, billing: "stripe"))
      assert files["Dockerfile"] =~ "COPY samen_stripe/mix.exs samen_stripe/\n"
      assert files["Dockerfile"] =~ "COPY samen_stripe samen_stripe\n"
      assert files["lib/widgetco/release.ex"] =~ "def plans_sync([]) do"
      assert files["docs/runbooks/deploy.md"] =~ "Widgetco.Release.plans_sync([])"
      assert {:ok, _} = Code.string_to_quoted(files["lib/widgetco/release.ex"])
    end

    test "RED: an unknown provider, and a provider without the web layer, are refused; CONTROL: the known one validates" do
      assert_raise ArgumentError, ~r/"paypol" is not a payment provider the generator knows: stripe/, fn ->
        Gen.validate_against!(spec(billing: "paypol"), %{})
      end

      assert_raise ArgumentError, ~r/--billing requires the web layer/, fn ->
        Gen.validate_against!(spec(web: false, billing: "stripe"), %{})
      end

      assert Gen.validate_against!(spec(billing: "stripe"), %{}) == :ok
    end

    test "the two keys: neither starts without a provider, both configure it, one alone refuses the start and names the other" do
      path = Path.join(System.tmp_dir!(), "samen_gen_runtime_#{System.unique_integer([:positive])}.exs")
      File.write!(path, rendered(spec(billing: "stripe"))["config/runtime.exs"])
      vars = ["STRIPE_SECRET_KEY", "STRIPE_WEBHOOK_SECRET"]
      before = Map.new(vars, &{&1, System.get_env(&1)})

      on_exit(fn ->
        File.rm(path)
        System.put_env(before)
      end)

      read = fn values, env ->
        System.put_env(Map.new(Enum.zip(vars, values)))
        Config.Reader.read!(path, env: env)
      end

      assert read.([nil, nil], :dev)[:samen_core][:billing_provider] == nil
      assert read.([nil, "  "], :dev)[:samen_core][:billing_provider] == nil

      both = read.([" sk_test_1 ", "whsec_1"], :dev)
      # both slots hold both keys: the adapter answers `:not_configured` for an event without the API key
      stripe = {SamenStripe.Provider, %{secret_key: "sk_test_1", webhook_secret: "whsec_1"}}
      assert both[:samen_core][:billing_provider] == stripe
      assert both[:samen_web][Samen.Web.Webhook][:providers] == %{"stripe" => stripe}

      assert_raise RuntimeError, ~r/STRIPE_SECRET_KEY is set but STRIPE_WEBHOOK_SECRET is missing/, fn -> read.(["sk_test_1", nil], :dev) end
      assert_raise RuntimeError, ~r/STRIPE_WEBHOOK_SECRET is set but STRIPE_SECRET_KEY is missing/, fn -> read.(["", "whsec_1"], :dev) end

      # a test run reads neither: it configures what it needs
      assert read.(["sk_test_1", nil], :test) == []
    end
  end

  describe "the --modules surface selection (WS-E)" do
    defp rendered_router(spec) do
      {_, t} = Enum.find(Samen.Gen.Templates.files(true, true, false), fn {p, _} -> p =~ "router" end)
      Gen.render(t, Gen.bindings(spec))
    end

    test "default: no --modules is byte-safe (root route + metrics tail unchanged, no menu)" do
      s = spec()
      assert s.modules == []

      b = Gen.bindings(s)
      assert [_before, _after] = String.split(b["module_mounts"], "samen_module_routes(")
      assert b["menu_nav_items"] == ""
      assert b["menu_route"] == ""

      router = rendered_router(s)
      assert router =~ "\n    get(\"/\", PageController, :index)\n"
      assert router =~ "\n    samen_metrics_route(name: :widgetco_prometheus)\n"
      # ADR-044 §9.2 (T82 fix round, WS-J J1/J5): the fleet reporting-side
      # routes are now the tail of this scope's ≈0-LOC leverage list — mounted
      # unconditionally (zero config), regardless of --modules.
      assert router =~ "\n    samen_fleet_routes(otp_app: :widgetco)\n\n"
      assert router =~ "labels: @current_org_labels)\n  end\n"
      refute router =~ "HomeLive"
      refute router =~ "samen_files_routes"
      refute router =~ "--modules"
    end

    test "normalizes a comma-separated string into known surface atoms (order-stable, unique)" do
      s = spec(modules: "settings, files ,files,search")
      assert s.modules == [:settings, :files, :search]
    end

    test "validate: an unknown surface fails closed" do
      s = spec(modules: "files,frobnicate")
      assert_raise ArgumentError, ~r/unknown surface/, fn -> Gen.validate_against!(s, %{}) end
    end

    test "validate: --modules without the web layer fails closed" do
      s = spec(web: false, api: false, modules: "files")
      assert_raise ArgumentError, ~r/--modules requires the web layer/, fn ->
        Gen.validate_against!(s, %{})
      end
    end

    test "mounts the mountable surfaces over the app's existing mounts + serves the HomeLive menu at /menu" do
      router = rendered_router(spec(modules: "files,search,csv,settings"))

      # Each mountable surface carries the `@current_org_labels` (:authn prod gate) seam;
      # settings ALSO opts into `spine_totp: true` so its Security surface exposes the
      # real TOTP-enroll route (Addenda 2 & 3).
      assert router =~ "samen_files_routes(:files, Samen.Scopes.Primitives, repo: Widgetco.Repo, labels: @current_org_labels)"
      assert router =~ "samen_search_routes(:search, Samen.Scopes.Primitives, repo: Widgetco.Repo, labels: @current_org_labels)"
      assert router =~ "samen_csv_routes(:csv, Widgetco.Vertical, repo: Widgetco.Repo, labels: @current_org_labels)"
      assert router =~ "samen_settings_routes(:settings, Samen.Scopes.Identity,"
      assert router =~ "spine_totp: true"
      # ...and the sessions section of that page is real (the identity spine's own sessions), not "managed by your provider"
      assert router =~ "spine_sessions: true"
      # The Samen.UI menu LiveView is served at /menu (bare name — the scope aliases it); `/` stays the signed-out page.
      assert router =~ ~s{live("/menu", HomeLive)}
      refute router =~ ~s{live("/", HomeLive)}
      assert router =~ ~s{get("/", PageController, :index)}
    end

    test "a new app has the pages of the Billing suite once and starts with the suite off; --modules billing starts with it on" do
      suite = "samen_module_routes(:billing, Samen.Scopes.Billing, repo: Widgetco.Repo, labels: @current_org_labels)"

      for {modules, off} <- [{nil, "[:billing]"}, {"files", "[:billing]"}, {"billing", "[]"}, {"files,billing", "[]"}] do
        s = spec(modules: modules)
        assert [_before, _after] = String.split(rendered_router(s), suite)
        assert rendered(s)["config/config.exs"] =~ "\nconfig :samen_core, Samen.Suites, off: #{off}\n"
      end

      assert Gen.bindings(spec(modules: "billing"))["menu_route"] == ""
      refute Gen.bindings(spec(modules: "billing,files"))["menu_nav_items"] =~ "illing"
    end

    test "chat is documented-with-prerequisite, never half-mounted" do
      router = rendered_router(spec(modules: "chat,files"))

      # files still mounts for real...
      assert router =~ "samen_files_routes(:files, Samen.Scopes.Primitives"
      # ...but chat is a prerequisite COMMENT, not a samen_chat_routes mount.
      assert router =~ "chat requested but NOT auto-mounted"
      assert router =~ "docs/guides/generators.md"
      refute router =~ ~r/^\s*samen_chat_routes\(/m
    end

    test "a chat-only request mounts nothing and ships no menu landing (honest)" do
      s = spec(modules: "chat")
      router = rendered_router(s)

      assert router =~ "chat requested but NOT auto-mounted"
      # No mountable surface → the landing stays the plain PageController index.
      assert router =~ ~s{get("/", PageController, :index)}
      refute router =~ "HomeLive"
      assert Gen.bindings(s)["menu_nav_items"] == ""
    end

    test "the HomeLive menu leans on the Samen.UI kit and lists the mounted surfaces" do
      s = spec(modules: "files,search,settings")
      home = Gen.render(Samen.Gen.Templates.home_live_ex(), Gen.bindings(s))

      assert home =~ "defmodule WidgetcoWeb.HomeLive do"
      assert home =~ "import Samen.UI"
      assert home =~ "<.app_shell>"
      assert home =~ "<.module_nav"
      assert home =~ ~s|<.nav_group label={gettext("Product")}>|
      assert home =~ ~s|<.nav_item label={gettext("Files")}|
      assert home =~ ~s|<.nav_item label={gettext("Search")}|
      assert home =~ ~s|<.nav_item label={gettext("Settings")}|
      # No CSV was selected here — the menu lists only what is mounted.
      refute home =~ ~s|<.nav_item label={gettext("CSV import")}|
    end

    # The menu's org id is the organisation the person is signed in for (`CurrentOrg.resolve/3`; `?org=` only selects among
    # their own), URL-encoded once, so every nav href carries it as one query value.
    test "the HomeLive menu URL-encodes the org id once, after resolving it through CurrentOrg" do
      home = Gen.render(Samen.Gen.Templates.home_live_ex(), Gen.bindings(spec(modules: "files,search,settings")))

      assert home =~ "Samen.Web.CurrentOrg.resolve(socket.assigns.samen_mount, params, session)"
      assert home =~ ~s{org_q: URI.encode_www_form(org_id || "")}
      refute home =~ ~s|assign(socket, org_id: params["org"])|
    end

    # X1 (ADR-045 §4.1), now by the router: the menu's inherited `module_nav/1` is constrained to what the page's own
    # router serves (`Samen.UI.mounted_surfaces/1`), so a generated `--modules` subset app never renders a nav link to a route it
    # never mounts, and the generator keeps no list of surfaces that could drift from the router.
    test "the HomeLive menu asks its router which surfaces are mounted, and carries the account footer" do
      for modules <- ["files,search,settings", "files,search"] do
        home = Gen.render(Samen.Gen.Templates.home_live_ex(), Gen.bindings(spec(modules: modules)))
        assert home =~ "<.module_nav mount={@samen_mount}"
        assert home =~ "<.account_footer mount={@samen_mount}"
        refute home =~ ~r/surfaces=\{\[/, "#{modules}: a literal surface list"
      end

      refute Map.has_key?(Gen.bindings(spec(modules: "files")), "home_surfaces")
      refute Map.has_key?(Gen.bindings(spec(modules: "files")), "mounted_surfaces")
    end
  end

  # A minimal structural TOML validator for the deploy proof bound (no TOML dep in
  # samen_core). Asserts: balanced brackets on header lines; every non-blank, non-comment
  # line is a `[section]` / `[[array]]` header OR a `key = value` pair. Multi-line values
  # aren't emitted by the fly.toml template, so a line-oriented check is sufficient + honest.
  defp toml_structurally_valid?(toml) do
    toml
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.all?(fn line ->
      header? =
        (String.starts_with?(line, "[") and String.ends_with?(line, "]")) and
          balanced_brackets?(line)

      kv? = Regex.match?(~r/\A\S+\s*=\s*.+\z/, line)

      header? or kv?
    end)
  end

  defp balanced_brackets?(line) do
    opens = line |> String.graphemes() |> Enum.count(&(&1 == "["))
    closes = line |> String.graphemes() |> Enum.count(&(&1 == "]"))
    opens == closes and opens > 0
  end

  describe "ADR-043 §8a (A3): a new app is described from its first day" do
    test "RED: the post-compile steps dump the catalog, THEN check it without a baseline" do
      for api <- [false, true] do
        assert Gen.dump_steps(spec(api: api)) == [
                 ["samen.catalog.dump", "--output", "schema.dict.json"],
                 ["samen.verify.catalog_meaning"]
               ]
      end
    end

    defp recording_run do
      {:ok, log} = Agent.start_link(fn -> [] end)

      run = fn %Gen{}, args ->
        Agent.update(log, &[args | &1])
        :ok
      end

      {run, fn -> Agent.get(log, &Enum.reverse/1) end}
    end

    test "RED: compile_and_dump! runs the dump, then the strict check, then the API snapshot, in that order" do
      target = Path.join(System.tmp_dir!(), "gen_app_init_#{System.unique_integer([:positive])}")
      s = Gen.build_spec(module: "Widgetco", prefix: "wg", abbrev: "wid", target: target, web: true, api: true)
      {run, calls} = recording_run()

      assert Gen.compile_and_dump!(s, run) == :ok

      assert calls.() == [
               ["deps.get"],
               ["compile", "--warnings-as-errors"],
               ["samen.catalog.dump", "--output", "schema.dict.json"],
               ["samen.verify.catalog_meaning"],
               ["samen.verify.api_contract", "--version", "v1", "--update"],
               ["samen.verify.openapi", "--router", "WidgetcoWeb.Api.Router", "--version", "v1", "--update"]
             ]
    end

    test "RED: compile_and_dump! stops at an undescribed table or field and writes no baseline" do
      target = Path.join(System.tmp_dir!(), "gen_app_own_#{System.os_time()}_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(target) end)
      s = Gen.build_spec(module: "Widgetco", prefix: "wg", abbrev: "wid", target: target, web: true, api: true)
      {:ok, log} = Agent.start_link(fn -> [] end)

      run = fn _s, args ->
        Agent.update(log, &[args | &1])
        if hd(args) == "samen.verify.catalog_meaning", do: raise("mix #{hd(args)} failed"), else: :ok
      end

      assert_raise RuntimeError, ~r/catalog_meaning failed/, fn -> Gen.compile_and_dump!(s, run) end
      assert hd(Agent.get(log, & &1)) == ["samen.verify.catalog_meaning"]
      refute File.exists?(Path.join(s.app_dir, "catalog_meaning.baseline"))
    end
  end
end
