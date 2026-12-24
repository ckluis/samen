defmodule Samen.TemplateDepPinsTest do
  @moduledoc """
  Every exact (`==`) dependency pin of the kernel (`samen_core/mix.exs`: ash, ash_postgres, spark, ecto_sql, postgrex, stream_data,
  oban, dialyxir, ...) is pinned to the SAME version wherever else it is pinned: `samen_web`, the three verticals, the six adapters,
  the seven spikes, the three generated-app `mix.exs` templates and their golden files. A generated app that pinned an older Ash
  than the kernel would resolve (or fail to resolve) differently from every host, and `scripts/dep_audit` audits locks, not templates.

  A file that does not pin a package is not an error (the headless template has no Phoenix); a file that pins a package the kernel
  pins to another version is.
  """
  use ExUnit.Case, async: true

  @pin ~r/\{:([a-z_0-9]+),\s*"== ([0-9][0-9A-Za-z.\-]*)"/

  defp pins(path) do
    @pin |> Regex.scan(File.read!(path)) |> Map.new(fn [_, name, version] -> {String.to_atom(name), version} end)
  end

  defp others do
    templates = Path.wildcard("priv/templates/mix_exs*.eex")
    goldens = Path.wildcard("test/fixtures/templates_golden/*/mix.exs.golden")
    hosts = for d <- ~w(samen_web demo driftwood pawchart samen_stripe samen_postmark samen_ses samen_resend samen_anthropic samen_kms_aws), do: "../#{d}/mix.exs"
    spikes = Path.wildcard("../spikes/*/mix.exs")
    {templates, goldens, hosts, spikes}
  end

  test "CONTROL: the sources of the pins are all found (the test cannot pass by finding nothing)" do
    {templates, goldens, hosts, spikes} = others()
    assert length(templates) == 3
    assert length(goldens) >= 5
    assert length(hosts) == 10 and Enum.all?(hosts, &File.regular?/1)
    assert length(spikes) == 7
    kernel = pins("mix.exs")
    for name <- [:ash, :ash_postgres, :spark, :ecto_sql, :postgrex, :stream_data, :oban], do: assert(Map.has_key?(kernel, name), "#{name}")

    # the templates and goldens that generate an app pin Ash and AshPostgres (every shape does)
    for file <- templates ++ goldens, name <- [:ash, :ash_postgres], do: assert(Map.has_key?(pins(file), name), "#{file} #{name}")
  end

  test "TEMPLATEPINS every exact pin of the kernel is the same version in samen_web, hosts, adapters, spikes, templates and golden files" do
    {templates, goldens, hosts, spikes} = others()
    kernel = pins("mix.exs")

    for file <- templates ++ goldens ++ hosts ++ spikes, {name, version} <- pins(file), Map.has_key?(kernel, name) do
      assert version == kernel[name], "#{file} pins #{name} #{inspect(version)}, the kernel pins #{kernel[name]}"
    end
  end
end
