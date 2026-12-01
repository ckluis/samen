defmodule Samen.TemplateDepPinsTest do
  @moduledoc """
  Every place that pins Ash, AshPostgres or Spark exactly pins the SAME version: the kernel's own `mix.exs`, `samen_web`'s,
  the three generated-app `mix.exs` templates and their golden files. A generated app that pinned an older Ash than the kernel
  would resolve (or fail to resolve) differently from every host, and `scripts/dep_audit` audits locks, not templates.
  """
  use ExUnit.Case, async: true

  @pinned [:ash, :ash_postgres]
  @pin ~r/\{:(ash|ash_postgres), "== ([0-9][0-9A-Za-z.\-]*)"\}/

  defp pins(path) do
    @pin |> Regex.scan(File.read!(path)) |> Map.new(fn [_, name, version] -> {String.to_atom(name), version} end)
  end

  defp files do
    templates = Path.wildcard("priv/templates/mix_exs*.eex")
    goldens = Path.wildcard("test/fixtures/templates_golden/*/mix.exs.golden")
    ["mix.exs", "../samen_web/mix.exs"] ++ templates ++ goldens
  end

  test "the sources of the pins are all found (the test cannot pass by finding nothing)" do
    assert length(Path.wildcard("priv/templates/mix_exs*.eex")) == 3
    assert length(Path.wildcard("test/fixtures/templates_golden/*/mix.exs.golden")) >= 5
    assert pins("mix.exs") |> Map.keys() |> Enum.sort() == @pinned
  end

  test "TEMPLATEPINS the kernel, samen_web, every template and every golden file pin the same Ash and AshPostgres" do
    kernel = pins("mix.exs")

    for file <- files(), name <- @pinned do
      assert Map.fetch(pins(file), name) == Map.fetch(kernel, name),
             "#{file} pins #{name} #{inspect(Map.get(pins(file), name))}, the kernel pins #{kernel[name]}"
    end
  end
end
