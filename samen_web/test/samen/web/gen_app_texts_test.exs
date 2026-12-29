defmodule Samen.Web.GenAppTextsTest do
  @moduledoc """
  A generated app has every text for people in Gettext, so `mix samen.verify.text` passes with an empty baseline: the app itself, and the screens
  `mix samen.gen.resource --live` and `mix samen.gen.field` write.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.{App, FieldEdit, FieldSpec, Post, Templates}
  alias Samen.Lint.Text

  @fields ~w[number:string:required note:text amount:money due_on:date starts_at:datetime done:boolean kind:enum:small,large weight:priority
    took:duration share:percent contact:email:vault]

  defp found(files), do: for({path, source} <- files, String.ends_with?(path, ".ex"), %{text: text} <- Text.scan_source(source, path, ["Acme"]), do: {path, text})

  test "the app itself, with every surface" do
    for opts <- [[], [modules: "files,search,csv,settings,billing", billing: "stripe", deploy: true]] do
      spec = App.build_spec([module: "Acme", prefix: "ac", abbrev: "acm", target: App.default_target()] ++ opts)
      bindings = App.bindings(spec)
      files = Templates.files(true, true, spec.deploy?) ++ [{"lib/acme_web/home_live.ex", Templates.home_live_ex()}] ++ Templates.payment_files(spec.billing)
      files = for {path, template} <- files, do: {App.render(path, bindings), App.render(template, bindings)}

      assert length(files) > 40
      assert found(files) == []
      assert {:ok, %{}} = files |> List.keyfind("priv/text_baseline.tsv", 0) |> elem(1) |> Text.Baseline.parse()
    end
  end

  # An app with a scope and a router, and the screens of one resource in it.
  defp screens(opts, extra \\ %{}) do
    dir = Path.join(System.tmp_dir!(), "gen_texts_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    files = %{
      "mix.exs" => "defmodule Acme.MixProject do\n  def project, do: [app: :acme]\n  def application, do: [mod: {Acme.Application, []}]\nend\n",
      "lib/acme/crm.ex" => "defmodule Acme.Crm do\n  use Ash.Domain\n\n  resources do\n  end\nend\n",
      "lib/acme_web/router.ex" => "defmodule AcmeWeb.Router do\n  scope \"/\", AcmeWeb do\n    pipe_through(:browser)\n  end\nend\n",
      "priv/repo/migrations/20260705010000_first.exs" => ""
    }

    for {path, content} <- Map.merge(files, extra) do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), content)
    end

    [app_dir: dir, scope: "Crm", resource: "Widget", abbrev: "wdg", description: "A configurable widget a team offers, with a status.", live: true]
    |> Keyword.merge(opts)
    |> Post.build_resource_spec()
    |> Post.write_resource!()

    for path <- Path.wildcard(Path.join(dir, "lib/**/*.ex")), into: %{}, do: {Path.relative_to(path, dir), File.read!(path)}
  end

  defp fields, do: Enum.map(@fields, &FieldSpec.parse!/1)

  test "the screens of a resource, with the scaffold's fields and with stated ones" do
    for opts <- [[], [archivable: true], [fields: fields()]] do
      files = screens(opts)
      pages = for {path, source} <- files, path =~ "_live.ex", do: {path, source}
      assert length(pages) == 3
      assert found(pages) == []
      for {_path, source} <- pages, do: assert(source =~ "  use Gettext, backend: Acme.Gettext\n")
    end
  end

  test "an app without a backend gets one with its first screens; one that has it, wherever it stands, keeps it" do
    assert screens([])["lib/acme/gettext.ex"] =~ "defmodule Acme.Gettext do"

    own = "defmodule Acme.Gettext do\n  use Gettext.Backend, otp_app: :acme\nend\n"
    files = screens([], %{"lib/acme_web/gettext.ex" => own})
    assert files["lib/acme_web/gettext.ex"] == own
    refute Map.has_key?(files, "lib/acme/gettext.ex")
  end

  test "a field that is added speaks as its screen does: through Gettext, or plainly on a screen of an older scaffold" do
    files = screens(fields: fields())
    index = files["lib/acme_web/crm/widget_index_live.ex"]
    form = files["lib/acme_web/crm/widget_form_live.ex"]
    colour = FieldSpec.parse!("colour:enum:red,blue")

    assert found([{"a.ex", FieldEdit.index(index, colour)}, {"b.ex", FieldEdit.form(form, colour)}]) == []
    assert FieldEdit.index(index, colour) =~ ~s[<th>{gettext("Colour")}</th>]

    older = fn source ->
      source |> String.replace("  use Gettext, backend: Acme.Gettext\n", "") |> String.replace(~r/\{gettext\("([^"]*)"\)\}/, "\\1")
    end

    assert FieldEdit.index(older.(index), colour) =~ "<th>Colour</th>"
    assert FieldEdit.form(older.(form), colour) =~ ~s|label="Colour" type="select" prompt="Choose" options={[{"Red", "red"}, {"Blue", "blue"}]}|
  end
end
