defmodule Samen.KeysetSecretPlacementTest do
  @moduledoc """
  A production build takes its endpoint secret from the environment (`SECRET_KEY_BASE`) and refuses to start without one;
  development and test carry fixed local values.

  No config file that a production build reads sets `config :ash, :keyset_signing_secret` or an endpoint `secret_key_base`;
  only `config/runtime.exs` does, from `SECRET_KEY_BASE`. The dev and test configs carry the local values, so those
  environments sign keyset cursors and sessions. Every generated web shape and every in-repo host with an endpoint has a
  `runtime.exs` whose production block requires the variable.

  Checked over the in-repo hosts, the generator templates and the golden files of every generated shape. The control assertions
  (dev and test DO carry the settings; the runtime files DO read the environment) keep the tests from passing on an empty file set.
  """
  use ExUnit.Case, async: true

  @setting "keyset_signing_secret"
  @hosts ["config", "../samen_web/config", "../demo/config", "../driftwood/config", "../pawchart/config"]
  @goldens Path.wildcard("test/fixtures/templates_golden/*/config")

  @endpoint_hosts ["../driftwood/config", "../pawchart/config"]
  @web_goldens Path.wildcard("test/fixtures/templates_golden/*/config") |> Enum.reject(&String.contains?(&1, "headless"))

  defp has?(path), do: File.read!(path) =~ @setting

  # An endpoint `secret_key_base` assignment (a keyword entry), not a mention in a comment.
  defp sets_endpoint_secret?(path) do
    path |> File.read!() |> String.split("\n") |> Enum.any?(&(&1 =~ ~r/^[^#]*secret_key_base:/))
  end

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

  test "a headless generated app has no runtime.exs, hence no production key" do
    for dir <- @goldens, String.contains?(dir, "headless") do
      refute File.exists?(Path.join(dir, "runtime.exs.golden")), "#{dir} has a runtime.exs"
    end
  end

  test "ENDPOINTSECRETPLACEMENT no config file read by a production build sets the endpoint secret, except runtime.exs" do
    prod_loaded =
      for dir <- @hosts ++ @goldens, f <- ["config.exs", "prod.exs", "config.exs.golden", "prod.exs.golden"],
          File.regular?(Path.join(dir, f)),
          do: Path.join(dir, f)

    templates = for t <- ["config_exs", "config_exs_web", "config_prod_exs", "config_prod_exs_web"], do: "priv/templates/#{t}.eex"

    for file <- prod_loaded ++ templates do
      refute sets_endpoint_secret?(file), "#{file} is read by a production build and must not set the endpoint secret"
    end

    assert length(prod_loaded) >= 15
  end

  test "CONTROL: dev and test carry the local endpoint secret in every web host and generated web shape" do
    for dir <- @endpoint_hosts, env <- ["dev", "test"] do
      file = Path.join(dir, "#{env}.exs")
      assert sets_endpoint_secret?(file), "#{file} must set the local endpoint secret"
    end

    for dir <- @web_goldens, env <- ["dev", "test"] do
      file = Path.join(dir, "#{env}.exs.golden")
      assert sets_endpoint_secret?(file), "#{file} must set the local endpoint secret"
    end

    for t <- ["dev_exs_web", "test_exs_web"], do: assert(sets_endpoint_secret?("priv/templates/#{t}.eex"), t)
  end

  test "ENDPOINTSECRETRUNTIME every web shape and host has a runtime.exs whose prod block requires SECRET_KEY_BASE" do
    files =
      (for dir <- @web_goldens, do: Path.join(dir, "runtime.exs.golden")) ++
        for dir <- @endpoint_hosts, do: Path.join(dir, "runtime.exs")

    assert length(files) == 6

    for file <- files do
      src = File.read!(file)
      assert File.regular?(file), "#{file} is missing"
      assert src =~ "if config_env() == :prod do", file
      assert src =~ ~r/fetch_secret!\.\(\s*"SECRET_KEY_BASE"/, file
      assert src =~ "secret_key_base: secret_key_base", file
      assert src =~ ~s|"ash keyset signing"|, file
    end

    assert File.regular?("../demo/config/runtime.exs")
    assert File.read!("../demo/config/runtime.exs") =~ ~r/fetch_secret!\.\(\s*"SECRET_KEY_BASE"/
  end
end
