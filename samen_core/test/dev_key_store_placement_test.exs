defmodule Samen.DevKeyStorePlacementTest do
  @moduledoc """
  In development a generated app and the demo keep their file-backed key store in the project (`priv/dev_keystore`), the way
  driftwood and pawchart do, and the project's ignore file keeps the keys out of version control.

  Checked on the generator templates of every shape (headless, web, web+api, web+api+deploy), their golden files, and the demo.
  The control assertions keep the checks from passing on an empty file set.
  """
  use ExUnit.Case, async: true

  alias Samen.Gen.Templates

  @line ~s|config :samen_core, :kms_key_dir, Path.expand("../priv/dev_keystore", __DIR__)|
  @ignore "/priv/dev_keystore/"
  @shapes [{false, false, false}, {true, false, false}, {true, true, false}, {true, true, true}]

  defp lines(text), do: String.split(text, "\n")

  defp template(shape, path) do
    {web?, api?, deploy?} = shape
    {^path, body} = Enum.find(Templates.files(web?, api?, deploy?), fn {p, _} -> p == path end)
    body
  end

  test "CONTROL: the shapes and the demo config are found" do
    for shape <- @shapes, path <- ["config/dev.exs", ".gitignore"], do: assert(template(shape, path) != "")
    assert File.regular?("../demo/config/dev.exs")
    assert File.regular?("../.gitignore")
  end

  test "DEVKEYSTORE every generated shape sets the per-project development key directory" do
    for shape <- @shapes do
      assert @line in lines(template(shape, "config/dev.exs")), "#{inspect(shape)} dev.exs must set the key directory"
    end
  end

  test "DEVKEYSTORE every generated shape ignores the development key directory" do
    for shape <- @shapes do
      assert @ignore in lines(template(shape, ".gitignore")), "#{inspect(shape)} .gitignore must ignore #{@ignore}"
    end
  end

  test "DEVKEYSTORE the golden files carry the directory line and the ignore entry" do
    goldens = Path.wildcard("test/fixtures/templates_golden/*/config/dev.exs.golden")
    assert length(goldens) == 5

    for file <- goldens do
      assert @line in lines(File.read!(file)), "#{file} must set the key directory"
      ignore = file |> Path.dirname() |> Path.dirname() |> Path.join(".gitignore.golden")
      assert @ignore in lines(File.read!(ignore)), "#{ignore} must ignore the key directory"
    end
  end

  test "DEVKEYSTORE the demo sets the per-project development key directory and the repository ignores it" do
    assert @line in lines(File.read!("../demo/config/dev.exs"))
    assert "demo/priv/dev_keystore/" in lines(File.read!("../.gitignore"))
  end
end
