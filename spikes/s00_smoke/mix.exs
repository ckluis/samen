defmodule SamenSmoke.MixProject do
  use Mix.Project

  def project do
    [
      app: :s00_smoke,
      version: "0.1.0",
      elixir: ">= 1.20.4",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ash, "== 3.38.1"},
      {:ash_postgres, "== 2.15.2"},
      {:spark, "== 2.7.6"},
      {:ecto_sql, "== 3.14.0"},
      {:postgrex, "== 0.22.4"},
      {:stream_data, "== 1.3.0"},
      {:oban, "~> 2.0"}
    ]
  end
end
