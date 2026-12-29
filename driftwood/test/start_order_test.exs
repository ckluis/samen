defmodule Driftwood.StartOrderTest do
  @moduledoc "The checks of the start are the child right after the repo, so a refused start runs no job and answers no request."
  use ExUnit.Case, async: true

  test "the checks of the start come before the jobs and the endpoint" do
    source = File.read!(Path.expand("../lib/driftwood/application.ex", __DIR__))
    {:ok, ast} = Code.string_to_quoted(source)

    {_, lists} = Macro.prewalk(ast, [], fn node, seen -> {node, if(is_list(node), do: [Enum.map(node, &name/1) | seen], else: seen)} end)

    assert [[Driftwood.Repo, Samen.Schema.Status, Oban]] = Enum.filter(lists, &(Driftwood.Repo in &1 and Oban in &1))
  end

  defp name({:__aliases__, _, parts}), do: Module.concat(parts)
  defp name({{:__aliases__, _, parts}, _}), do: Module.concat(parts)
  defp name(_), do: nil
end
