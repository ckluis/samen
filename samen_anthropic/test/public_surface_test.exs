defmodule SamenAnthropic.PublicSurfaceTest do
  @moduledoc "The committed list of this package's public surface allows the code of now (docs/compatibility.md)."
  use ExUnit.Case, async: true

  test "nothing that a release promised is gone" do
    root = Path.expand("..", __DIR__)
    now = Samen.Surface.entries(:samen_anthropic, root)
    assert Enum.any?(now, &String.starts_with?(&1, "module "))
    assert {:ok, _} = Samen.Surface.check(Samen.Surface.read!(root), now, Mix.Project.config()[:version])
  end
end
