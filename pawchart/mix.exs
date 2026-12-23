defmodule PawChart.MixProject do
  use Mix.Project

  # PawChart — the Phase-6 SECOND-VERTICAL THIN SLICE (T6.2 → T6.3), the reuse-
  # measurement probe. A vet-clinic SaaS on the Samen substrate:
  #
  #   * MOUNTS the samen_core Billing scope AS-IS — plain subscriptions, NO reshape.
  #   * MOUNTS the samen_core CRM scope AS-IS — clinic contacts, referring vets, vendors.
  #   * MOUNTS the samen_core Support scope AS-IS — clinics file tickets with the platform.
  #   * MOUNTS the samen_web CRM/Billing/Support LiveView modules via samen_module_routes
  #     (ADR-009) — the inherited-80% product UI at framework level.
  #   * AUTHORS two vertical resources: Patient + Pet (the doc's "two PII subjects").
  #   * DEFINES a Tier-2 VaccineLot custom object (tnt_object).
  #   * RUNS the FULL samen_core verifier gate in its own pawchart/ci.sh.
  #
  # REUSE MEASUREMENT: the mount line-count (see docs/mount-reuse-report.md) quantifies
  # inherited-vs-authored: ~3 lines to inherit all three product modules in the router.
  def project do
    [
      # Issue #73: PLT cached in priv/plts (gitignored); pre-existing warnings that are
      # false positives or deliberate code are listed, each with its reason, in
      # .dialyzer_ignore.exs, so the gate fails on NEW warnings only.
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        plt_add_apps: [:ex_unit, :mix],
        # The in-repo framework (samen_core, samen_web) is analysed by its OWN project's run.
        # Kept out of this PLT, a framework change never forces this app's PLT to rebuild (a
        # path dep is invisible to dialyxir's lockfile hash, so it would otherwise go stale).
        # The calls into it that dialyzer then cannot resolve are ignored by a `Samen.`-scoped
        # pattern in .dialyzer_ignore.exs, so an unknown call to anything ELSE still fails.
        plt_ignore_apps: [:samen_core, :samen_web],
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true
      ],
      app: :pawchart,
      version: "0.1.0",
      elixir: ">= 1.20.4",
      elixirc_paths: elixirc_paths(Mix.env()),
      consolidate_protocols: Mix.env() != :test,
      # Issue #96 D3: consolidates Ash.Signals listeners once per build, like protocols, so an
      # emit never searches the code path for them (`Mix.Tasks.Compile.AshSignals`).
      compilers: [:ash_signals] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {PawChart.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Issue #73: dialyzer runs in the default ./ci.sh (dev/test only, never shipped).
      {:dialyxir, "== 1.4.8", only: [:dev, :test], runtime: false},
      {:samen_core, path: "../samen_core"},
      # ADR-009 — the framework UI library. PawChart mounts the inherited CRM/Billing/
      # Support LiveViews from samen_web (3 lines in the router), so the entire
      # inherited-80% product UI is framework-level, not per-vertical.
      {:samen_web, path: "../samen_web"},
      # The host's versioned JSON:API (`/api/v1`), described by `/api/help` (OD-6: AshJsonApi only).
      {:ash_json_api, "~> 1.7"},
      {:phoenix, "~> 1.8.9 and >= 1.8.18"},
      {:phoenix_live_view, "~> 1.2.9 and >= 1.2.17"},
      {:phoenix_html, "~> 4.1 and >= 4.4.0"},
      # Bandit: the HTTP adapter behind PawChartWeb.Endpoint.
      {:bandit, "~> 1.14 and >= 1.14.1"},
      {:hpax, "~> 1.0 and >= 1.1.1"},
      {:phoenix_pubsub, "~> 2.1"},
      {:jason, "~> 1.4"},
      {:stream_data, "== 1.3.0"},
      # simple_sat: the Ash policy authorizer's pure-Elixir SAT solver.
      {:simple_sat, "~> 0.1"}
    ]
  end

  defp aliases do
    []
  end
end
