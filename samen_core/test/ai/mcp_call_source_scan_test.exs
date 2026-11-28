defmodule Samen.AI.McpCallSourceScanTest do
  @moduledoc """
  The generated MCP call path never reads with `authorize?: false`: every read it makes runs the resource's policies
  and the key-scope policy for the key's own actor. The scan walks the AST of every file under `lib/samen/ai/mcp/`, and
  is proven refutable by a fixture that does read with authorization off.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("../../lib/samen/ai/mcp", __DIR__)

  # the file of every `authorize?: false` keyword in `source`
  defp unauthorized_reads(source, file) do
    {:ok, ast} = Code.string_to_quoted(source, file: file, columns: false)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:authorize?, false} = node, acc -> {node, [file | acc]}
        node, acc -> {node, acc}
      end)

    found
  end

  test "RED: no file of the MCP call path reads with authorize?: false; CONTROL: the tree has call-path files to scan" do
    files = Path.wildcard(Path.join(@dir, "**/*.ex"))
    assert Enum.any?(files, &String.ends_with?(&1, "call.ex"))

    offenders = Enum.flat_map(files, &unauthorized_reads(File.read!(&1), &1))
    assert offenders == [], "reads with authorization off: #{inspect(offenders)}"
  end

  test "TWIN: the scan finds a read with authorize?: false in a fixture, in either keyword form" do
    assert unauthorized_reads("Ash.read(query, authorize?: false)", "fixture.ex") != []
    assert unauthorized_reads("Ash.read(query, [actor: a, authorize?: false])", "fixture.ex") != []
    assert unauthorized_reads("Ash.read(query, authorize?: true)", "fixture.ex") == []
  end
end
