defmodule Samen.TemplateDepPinsTest do
  @moduledoc """
  The versions of Samen and of what it stands on (ADR-062 section 5): one number for all packages, and ranges for the dependencies.

  The requirement of the kernel (`samen_core/mix.exs`) for ash, ash_postgres, spark, ecto_sql, postgrex, stream_data, oban and dialyxir is the SAME wherever
  else the package is named: `samen_web`, the three verticals, the six adapters, the three generated-app `mix.exs` templates and their golden files. A generated
  app that named an older Ash than the kernel would resolve (or fail to resolve) differently from every host, and `scripts/dep_audit` audits locks, not templates.
  The seven spikes are frozen: an exact version there is the one the kernel's lock file has.

  A file that does not name a package is not an error (the headless template has no Phoenix).
  """
  use ExUnit.Case, async: true

  @names [:ash, :ash_postgres, :spark, :ecto_sql, :postgrex, :stream_data, :oban, :dialyxir]
  @packages ~w(samen_core samen_web samen_stripe samen_postmark samen_ses samen_resend samen_anthropic samen_kms_aws)
  @requirement ~r/\{:([a-z_0-9]+),\s*"([^"]+)"/

  defp requirements(path) do
    @requirement |> Regex.scan(File.read!(path)) |> Map.new(fn [_, name, requirement] -> {String.to_atom(name), requirement} end) |> Map.take(@names)
  end

  defp locked(path) do
    ~r/^  "([a-z_0-9]+)": \{:hex, :[a-z_0-9]+, "([^"]+)"/m |> Regex.scan(File.read!(path)) |> Map.new(fn [_, name, version] -> {String.to_atom(name), version} end)
  end

  defp version(package), do: ~r/(?:@version |\bversion: )"([^"]+)"/ |> Regex.run(File.read!("../#{package}/mix.exs")) |> List.last()

  defp others do
    templates = Path.wildcard("priv/templates/mix_exs*.eex")
    goldens = Path.wildcard("test/fixtures/templates_golden/*/mix.exs.golden") ++ Path.wildcard("test/fixtures/templates_golden_tag/*/mix.exs.golden")
    hosts = for d <- ~w(demo driftwood pawchart) ++ (@packages -- ["samen_core"]), do: "../#{d}/mix.exs"
    spikes = Path.wildcard("../spikes/*/mix.exs")
    {templates, goldens, hosts, spikes}
  end

  test "CONTROL: the sources of the requirements are all found (the test cannot pass by finding nothing)" do
    {templates, goldens, hosts, spikes} = others()
    assert length(templates) == 3
    assert length(goldens) >= 6
    assert length(hosts) == 10 and Enum.all?(hosts, &File.regular?/1)
    assert length(spikes) == 7
    assert Enum.sort(Map.keys(requirements("mix.exs"))) == Enum.sort(@names)
    assert Enum.sort(for d <- Path.wildcard("../samen_*/mix.exs"), do: d |> Path.dirname() |> Path.basename()) == Enum.sort(@packages)

    # the templates and goldens that generate an app name Ash and AshPostgres (every shape does)
    for file <- templates ++ goldens, name <- [:ash, :ash_postgres], do: assert(Map.has_key?(requirements(file), name), "#{file} #{name}")
  end

  test "TEMPLATEPINS every requirement of the kernel is the same in samen_web, hosts, adapters, templates and golden files, and an exact version of a spike is the locked one" do
    {templates, goldens, hosts, spikes} = others()
    kernel = requirements("mix.exs")
    lock = locked("mix.lock")

    for file <- templates ++ goldens ++ hosts, {name, requirement} <- requirements(file) do
      assert requirement == kernel[name], "#{file} takes #{name} #{inspect(requirement)}, the kernel #{kernel[name]}"
    end

    for file <- spikes, {name, "== " <> _ = requirement} <- requirements(file), do: assert(requirement == "== #{lock[name]}", "#{file} takes #{name} #{inspect(requirement)}, the kernel locks #{lock[name]}")
  end

  test "every package of Samen has the same version" do
    assert Map.new(@packages, &{&1, version(&1)}) |> Map.values() |> Enum.uniq() == [version("samen_core")]
    assert version("samen_core") == to_string(Application.spec(:samen_core, :vsn))
  end

  test "an app can take a fix of a dependency without a release of Samen, and not a version with another promise" do
    kernel = requirements("mix.exs")

    for package <- @packages, {name, requirement} <- requirements("../#{package}/mix.exs"), name != :dialyxir do
      tested = locked("mix.lock")[name]
      %{major: major, minor: minor, patch: patch} = Version.parse!(tested)
      assert Version.match?(tested, requirement), "#{package} #{name}"
      assert Version.match?("#{major}.#{minor}.#{patch + 1}", requirement), "#{package} takes #{name} in one exact version"
      refute Version.match?("#{major + 1}.0.0", requirement), "#{package} #{name}"
      # below the tested one nothing was tried, and Ash has releases there with an advisory
      below = if patch > 0, do: "#{major}.#{minor}.#{patch - 1}", else: "#{major}.#{minor - 1}.99"
      if name in [:ash, :ash_postgres, :spark], do: refute(Version.match?(below, requirement), "#{package} #{name}")
    end

    # dialyxir stays exact: no app gets it
    assert kernel[:dialyxir] =~ ~r/^== /
  end

  test "every lock file of the packages and hosts has the versions Samen is tested with" do
    tested = Map.take(locked("mix.lock"), @names)
    for file <- Path.wildcard("../{samen_*,demo,driftwood,pawchart}/mix.lock"), {name, version} <- Map.take(locked(file), @names), do: assert(version == tested[name], "#{file} has #{name} #{version}")
  end
end
