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

  describe "the test-only read without the help gate" do
    @entry :run_ash_alone_for_test
    @repo Path.expand("../../..", __DIR__)
    @apps ~w(samen_core samen_web demo driftwood pawchart samen_anthropic)

    # Does the source name the entry anywhere in its syntax tree (a call, a capture, an `apply` atom)? A syntax-tree node
    # that is the atom `:run_ash_alone_for_test` is spelled out in the text, so a file whose text lacks the name is not parsed:
    # parsing every lib file of six apps was this test's whole cost (~2,000 parses for the 2 files that name it).
    defp mentions?(source, file) do
      String.contains?(source, Atom.to_string(@entry)) and parses_to_a_mention?(source, file)
    end

    defp parses_to_a_mention?(source, file) do
      {:ok, ast} = Code.string_to_quoted(source, file: file, columns: false)
      {_ast, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or node == @entry or match?({@entry, _, _}, node)} end)
      found
    end

    test "RED: no file under any lib/ calls it, and only its own module names it; CONTROL: the scan sees the definition" do
      files = for app <- @apps, file <- Path.wildcard(Path.join([@repo, app, "lib", "**", "*.ex"])), do: file
      assert Enum.any?(files, &String.ends_with?(&1, "ai/mcp/call.ex"))

      named = for file <- files, mentions?(File.read!(file), file), do: Path.relative_to(file, @repo)
      assert named == ["samen_core/lib/samen/ai/mcp/call.ex"]
    end

    test "TWIN: the scan finds a call, a capture and an apply atom in a fixture" do
      for form <- [
            "Call.run_ash_alone_for_test(a, r, n, args)",
            "Enum.map(xs, &Call.run_ash_alone_for_test(&1, r, n, a))",
            "apply(Call, :run_ash_alone_for_test, [a, r, n, args])"
          ] do
        assert mentions?(form, "fixture.ex"), "not found: #{form}"
      end

      refute mentions?("Call.run(a, r, n, args)", "fixture.ex")
    end
  end
end
