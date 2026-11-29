defmodule Samen.AI.McpCallSourceScanTest do
  @moduledoc """
  The generated MCP call path never reads with authorization off: every read it makes runs the resource's policies
  and the key-scope policy for the key's own actor. The scan walks the AST of every file under `lib/samen/ai/mcp/`, and
  is proven refutable by fixtures that switch authorization off literally, through a variable or expression, and
  through `Keyword.put`/`Map.put`/a merge written in the same file. What it cannot see (options built in another
  module) is stated by a test, not claimed.
  """
  use ExUnit.Case, async: true

  @dir Path.expand("../../lib/samen/ai/mcp", __DIR__)

  # The file of every place authorization is not left literally on: a keyword `authorize?: <anything but true>` (a
  # literal false, a variable, an expression), and the atom `:authorize?` followed by anything but `true` in a list or
  # an argument list (`Keyword.put(opts, :authorize?, x)`, `Map.put/3`, `[:authorize?, x]`). A merge of options that
  # arrive from elsewhere (another function, another module) is out of reach of a scan of this directory.
  defp unauthorized_reads(source, file) do
    {:ok, ast} = Code.string_to_quoted(source, file: file, columns: false)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:authorize?, value} = node, acc when value != true -> {node, [file | acc]}
        list = node, acc when is_list(list) -> {node, if(switched_off_in?(list), do: [file | acc], else: acc)}
        {_, _, args} = node, acc when is_list(args) -> {node, if(switched_off_in?(args), do: [file | acc], else: acc)}
        node, acc -> {node, acc}
      end)

    found
  end

  defp switched_off_in?(list) do
    list |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(&match?([:authorize?, v] when v != true, &1))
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

  describe "what the scan covers beyond the literal keyword" do
    test "TWIN: it finds authorization switched off through a variable, an expression, a put or a merge" do
      forms = [
        "flag = false\nAsh.read(query, authorize?: flag)",
        "Ash.read(query, authorize?: Keyword.get(opts, :auth, false))",
        "Ash.read(query, Keyword.put(opts, :authorize?, false))",
        "Ash.read(query, Map.put(opts, :authorize?, flag))",
        "Ash.read(query, Keyword.merge(opts, authorize?: false))",
        "Ash.read(query, [actor: a] ++ [authorize?: off])",
        "opts = [:authorize?, false]\nAsh.read(query, opts)",
        "opts = %{authorize?: false}\nAsh.read(query, Map.to_list(opts))"
      ]

      for form <- forms, do: assert(unauthorized_reads(form, "fixture.ex") != [], "not found: #{form}")
    end

    test "CONTROL: authorization left on, in every one of those forms, is not found" do
      forms = [
        "Ash.read(query, authorize?: true)",
        "Ash.read(query, Keyword.put(opts, :authorize?, true))",
        "Ash.read(query, Keyword.merge(opts, authorize?: true))",
        "Ash.read(query, actor: actor)"
      ]

      for form <- forms, do: assert(unauthorized_reads(form, "fixture.ex") == [], "found: #{form}")
    end

    test "NOT COVERED (stated): options that arrive from another function or module are out of reach of a source scan" do
      assert unauthorized_reads("opts = Elsewhere.read_options()\nAsh.read(query, opts)", "fixture.ex") == []
    end
  end
end
