defmodule Samen.Gen.ResourceDefaultOutputTest do
  @moduledoc """
  `mix samen.gen.resource` without field specs writes the scaffold (`name`, `label`, `status` and one vault field), byte for
  byte what `test/fixtures/gen_resource_default.sha256` records for each combination of its flags. After an intended change
  of the scaffold: `SAMEN_UPDATE_GOLDEN=1 mix test test/gen_resource_default_output_test.exs`, and read the diff of the
  templates, not of the hashes.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.Post

  @fixture Path.join([__DIR__, "fixtures", "gen_resource_default.sha256"])

  @variants [
    {"plain", []},
    {"live", [live: true]},
    {"archivable", [archivable: true]},
    {"live_archivable", [live: true, archivable: true]},
    {"live_email", [live: true, field_type: "email"]},
    {"address", [field_type: "address"]}
  ]

  defp written(opts) do
    dir = Path.join(System.tmp_dir!(), "gen_default_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    files = %{
      "mix.exs" => "defmodule Widgetco.MixProject do\n  def project, do: [app: :widgetco]\n  def application, do: [mod: {Widgetco.Application, []}]\nend\n",
      "lib/widgetco/crm.ex" => "defmodule Widgetco.Crm do\n  use Ash.Domain\n\n  resources do\n  end\nend\n",
      "lib/widgetco_web/router.ex" =>
        "defmodule WidgetcoWeb.Router do\n  scope \"/\", WidgetcoWeb do\n    pipe_through(:browser)\n  end\nend\n",
      "priv/repo/migrations/20260705010000_first.exs" => ""
    }

    for {rel, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, rel)))
      File.write!(Path.join(dir, rel), content)
    end

    [app_dir: dir, scope: "Crm", resource: "Widget", abbrev: "wdg", description: "A configurable widget a team offers, with a status."]
    |> Keyword.merge(opts)
    |> Post.build_resource_spec()
    |> Post.write_resource!()

    for path <- Path.wildcard(Path.join(dir, "**/*")), File.regular?(path), into: %{} do
      {Path.relative_to(path, dir), :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)}
    end
  end

  # with the second lock on (ADR-066) the migration has one call more
  @tag skip: System.get_env("SAMEN_ROW_SECURITY") == "1"
  test "without field specs every flag combination writes the recorded bytes" do
    lines = for {name, opts} <- @variants, {rel, sha} <- Enum.sort(written(opts)), do: "#{name}\t#{rel}\t#{sha}\n"
    assert length(lines) > 60

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1", do: File.write!(@fixture, lines)
    assert lines == @fixture |> File.stream!() |> Enum.to_list()
  end
end
