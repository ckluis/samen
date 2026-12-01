defmodule Samen.KeysetSecretPlacementTest do
  @moduledoc """
  `config :ash, :keyset_signing_secret` is set in the dev and test configs only, and in `config/runtime.exs` of a `--deploy` app
  (derived from SECRET_KEY_BASE). Never in `config.exs` or `prod.exs`: those are read by every production build, and a fixed
  value there would be a key that anyone holding the repository (or only the app name) knows. A production build without
  `runtime.exs` runs without a key.

  Checked over the in-repo hosts, the generator templates and the golden files of every generated shape. The control assertions
  (dev, test and the deploy `runtime.exs` DO carry the setting) keep the test from passing on an empty file set.
  """
  use ExUnit.Case, async: true

  @setting "keyset_signing_secret"
  @hosts ["config", "../samen_web/config", "../demo/config", "../driftwood/config", "../pawchart/config"]
  @goldens Path.wildcard("test/fixtures/templates_golden/*/config")

  defp has?(path), do: File.read!(path) =~ @setting

  test "CONTROL: the sources of the config files are all found" do
    assert length(@goldens) == 5
    assert Enum.all?(@hosts, &File.dir?/1)
    for t <- ["config_exs", "config_exs_web", "config_prod_exs", "config_prod_exs_web", "dev_exs_web", "test_exs", "runtime_exs"],
        do: assert(File.regular?("priv/templates/#{t}.eex"), t)
  end

  test "CONTROL: dev and test configs, and the deploy runtime.exs, carry the setting" do
    for dir <- @hosts ++ @goldens, env <- ["dev", "test"] do
      file = Path.join(dir, if(dir in @goldens, do: "#{env}.exs.golden", else: "#{env}.exs"))
      assert has?(file), "#{file} must set #{@setting} (local value)"
    end

    for t <- ["dev_exs_web", "test_exs", "runtime_exs"], do: assert(has?("priv/templates/#{t}.eex"), t)
    assert has?("test/fixtures/templates_golden/web_api_deploy/config/runtime.exs.golden")
  end

  test "KEYSETPLACEMENT no config file read by a production build sets the key, except runtime.exs" do
    prod_loaded =
      for dir <- @hosts, f <- ["config.exs", "prod.exs"], File.regular?(Path.join(dir, f)), do: Path.join(dir, f)

    prod_loaded =
      prod_loaded ++
        for dir <- @goldens, f <- ["config.exs.golden", "prod.exs.golden"], do: Path.join(dir, f)

    templates = for t <- ["config_exs", "config_exs_web", "config_prod_exs", "config_prod_exs_web"], do: "priv/templates/#{t}.eex"

    for file <- prod_loaded ++ templates do
      refute has?(file), "#{file} is read by a production build and must not set #{@setting}"
    end

    assert length(prod_loaded) >= 15
  end

  test "a generated app's headless and non-deploy shapes have no runtime.exs, hence no production key" do
    for dir <- @goldens, not String.contains?(dir, "deploy") do
      refute File.exists?(Path.join(dir, "runtime.exs.golden")), "#{dir} has a runtime.exs"
    end
  end
end
