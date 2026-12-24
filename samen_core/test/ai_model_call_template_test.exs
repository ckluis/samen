defmodule Samen.AI.ModelCallTemplateTest do
  @moduledoc """
  The model-call trace table's generator template (`m_samen_ai_model_call.eex`) is emitted ONLY for a generated app that
  mounts `Samen.AI.Domain` (`Samen.Gen.Templates.domain_files/1`). No generated app mounts it today, so none of the
  default file sets carries the migration; an app that does mount it gets the same two-line delegate every committed
  host has (driftwood, the samen_web test host, the samen_core test repo).
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.App, as: Gen
  alias Samen.Gen.Templates

  @repo_root Path.expand("../..", __DIR__)

  defp bindings, do: Gen.bindings(Gen.build_spec(module: "Acme", prefix: "ac", abbrev: "acm", target: Gen.default_target(), web: true, api: true))

  test "an app that mounts Samen.AI.Domain gets the delegate migration" do
    assert [{path, template}] = Templates.domain_files([Samen.AI.Domain])
    b = bindings()
    assert Gen.render(path, b) =~ ~r/^priv\/repo\/migrations\/\d{14}_samen_ai_model_call\.exs$/

    rendered = Gen.render(template, b)
    assert rendered =~ "defmodule Acme.Repo.Migrations.SamenAiModelCall do"
    assert rendered =~ "def up, do: Samen.AI.ModelCall.Migration.up(__MODULE__)"
    assert rendered =~ "def down, do: Samen.AI.ModelCall.Migration.down()"
  end

  test "RED: no migration is emitted for an app that does not mount Samen.AI.Domain" do
    assert Templates.domain_files([]) == []
    assert Templates.domain_files([Samen.Replay.Domain]) == []

    # Today's generated sets do not mount the AI domain: none carries the table.
    for {web?, api?, deploy?} <- [{false, false, false}, {true, false, false}, {true, true, false}, {true, true, true}] do
      paths = Templates.files(web?, api?, deploy?) |> Enum.map(&elem(&1, 0))
      refute Enum.any?(paths, &String.contains?(&1, "ai_model_call")), "#{inspect({web?, api?, deploy?})} emits the table"
    end
  end

  test "the framework domains the generator treats as mounted are the ones its config template lists" do
    config = File.read!(Path.join(@repo_root, "samen_core/priv/templates/config_exs_web.eex"))

    named =
      ~r/^ +(Samen\.[A-Za-z.]+),?$/m |> Regex.scan(config, capture: :all_but_first) |> List.flatten() |> Enum.uniq() |> Enum.sort()

    assert named == Templates.mounted_domains() |> Enum.map(&inspect/1) |> Enum.sort()
    # CONTROL: the matcher sees the domains the template really lists.
    assert "Samen.Replay.Domain" in named and "Samen.Scopes.Identity" in named
  end

  test "the template is the migration every committed host carries, up to the repo module's name" do
    [{_path, template}] = Templates.domain_files([Samen.AI.Domain])
    rendered = Gen.render(template, bindings())

    for {host, repo} <- [
          {"driftwood", "Driftwood.Repo"},
          {"samen_web", "Samen.WebTest.Repo"},
          {"samen_core/priv/test_repo", "SamenCore.TestRepo"}
        ] do
      dir = if host == "samen_core/priv/test_repo", do: Path.join(host, "migrations"), else: Path.join(host, "priv/repo/migrations")
      file = Path.join([@repo_root, dir, "20261114090000_samen_ai_model_call.exs"])

      assert File.read!(file) == String.replace(rendered, "Acme.Repo", repo), "#{file} drifted from the generator template"
    end
  end
end
