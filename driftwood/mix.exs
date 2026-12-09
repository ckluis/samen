defmodule Driftwood.MixProject do
  use Mix.Project

  # Driftwood — the Phase-5 reference vertical (freight brokerage) on the Samen
  # substrate. It mounts the samen_core scopes exactly as demo/ does (path dep),
  # composes vertical resources (Driver / Settlement / DispatchEvent), lays a
  # Driftwood.Context (Carrier/Shipper/Load aliases + the settlement reshape), and
  # runs the FULL verifier gate in its own driftwood/ci.sh.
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
      app: :driftwood,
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
      mod: {Driftwood.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Issue #73: dialyzer runs in the default ./ci.sh (dev/test only, never shipped).
      {:dialyxir, "== 1.4.8", only: [:dev, :test], runtime: false},
      {:samen_core, path: "../samen_core"},
      # ADR-009 — the framework UI library. Driftwood no longer forks the UI kit +
      # CRM/Billing/Support LiveViews driftwood-local; it MOUNTS them from samen_web
      # (Samen.UI components + Samen.Web.{CRM,Billing,Support} via the router macro), so
      # the inherited-80% product surface travels at the framework level like the data.
      {:samen_web, path: "../samen_web"},
      {:phoenix, "~> 1.8.9 and >= 1.8.17"},
      {:phoenix_live_view, "~> 1.2.9 and >= 1.2.16"},
      {:phoenix_html, "~> 4.1 and >= 4.4.0"},
      # T5.3: Bandit is the HTTP server adapter behind the DriftwoodWeb.Endpoint that
      # serves the tenant + operator LiveView planes over localhost. phoenix_pubsub is
      # pulled transitively by phoenix; declared explicitly for the Endpoint's PubSub.
      {:bandit, "~> 1.14 and >= 1.14.1"},
      {:hpax, "~> 1.0 and >= 1.0.4"},
      {:phoenix_pubsub, "~> 2.1"},
      {:jason, "~> 1.4"},
      {:stream_data, "== 1.3.0"},
      {:simple_sat, "~> 0.1"},
      {:ash_json_api, "~> 1.7"}
    ]
  end

  defp aliases do
    []
  end
end
