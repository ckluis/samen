defmodule SamenKmsAws.MixProject do
  use Mix.Project

  # samen_kms_aws: Amazon's key service (AWS KMS) as the master key of the managed key store (ADR-057). A package of its own, so
  # that only an app that uses Amazon depends on it. Path-deps on samen_core only; the HTTP client and the request signing are the
  # ones samen_ses uses.
  def project do
    [
      # Issue #73: the PLT is cached in priv/plts (gitignored); .dialyzer_ignore.exs lists what is no defect, each with its reason.
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        plt_add_apps: [:ex_unit, :mix],
        # the framework is analysed by its own project's run (see samen_ses/mix.exs)
        plt_ignore_apps: [:samen_core, :samen_web],
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true
      ],
      app: :samen_kms_aws,
      version: "0.1.0",
      elixir: ">= 1.20.4",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp deps do
    [
      {:dialyxir, "== 1.4.8", only: [:dev, :test], runtime: false},
      {:samen_core, path: "../samen_core"},
      # House HTTP client for adapter packages (ADR-038 §8.2), pinned per the ADR.
      {:req, "~> 0.5 and >= 0.6.1"},
      # Transitive HTTP packages with published advisories below these releases; `scripts/dep_audit` requires the floor.
      {:mint, "~> 1.0 and >= 1.12.0"},
      {:hpax, "~> 1.0 and >= 1.1.1"},
      # AWS signature version 4: pure Erlang without dependencies of its own, as in samen_ses.
      {:aws_signature, "~> 0.4"}
    ]
  end
end
