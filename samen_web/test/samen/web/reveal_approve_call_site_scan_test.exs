defmodule Samen.Web.RevealApproveCallSiteScanTest do
  @moduledoc """
  ADR-056 D4: one framework web module decides a reveal request (`Samen.Web.Settings.RevealDecision`). The scan reads
  every source file of `samen_web/lib` as syntax (aliases resolved, captures included), so a new caller of the engine's
  decision functions fails here until it goes through that module.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../../lib", __DIR__)
  @deciders %{
    Samen.Reveal.Grants => [:approve, :deny, :do_approve, :close_request],
    Samen.Approvals => [:approve, :reject]
  }

  @known %{
    "samen/web/settings/reveal_decision.ex" => [{Samen.Reveal.Grants, :approve}, {Samen.Reveal.Grants, :deny}],
    "samen/web/ai/agent_reads.ex" => [{Samen.Approvals, :approve}, {Samen.Approvals, :reject}]
  }

  # Every `{module, function}` of `@deciders` the source calls, captures or imports.
  defp sites(source, deciders \\ @deciders) do
    ast = Code.string_to_quoted!(source)
    aliases = aliases(ast)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, parts}, fun]}, _, _} = node, acc when is_atom(fun) ->
          module = resolve(parts, aliases)
          if fun in Map.get(deciders, module, []), do: {node, [{module, fun} | acc]}, else: {node, acc}

        {name, _, [{:__aliases__, _, parts} | _]} = node, acc when name in [:import, :defdelegate, :apply] ->
          module = resolve(parts, aliases)
          if Map.has_key?(deciders, module), do: {node, [{module, name} | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    found |> Enum.uniq() |> Enum.sort()
  end

  defp aliases(ast) do
    {_ast, map} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), parts)}

        {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [as]}]]} = node, acc ->
          {node, Map.put(acc, as, parts)}

        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, many}]} = node, acc ->
          {node, Enum.reduce(many, acc, fn {:__aliases__, _, parts}, acc -> Map.put(acc, List.last(parts), base ++ parts) end)}

        node, acc ->
          {node, acc}
      end)

    map
  end

  defp resolve([head | rest] = parts, aliases) when is_atom(head) do
    if Enum.all?(parts, &is_atom/1), do: Module.concat(Map.get(aliases, head, [head]) ++ rest)
  end

  defp resolve(_parts, _aliases), do: nil

  test "only RevealDecision approves a pii_reveal in samen_web" do
    found =
      for path <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          sites = sites(File.read!(path)),
          sites != [],
          into: %{},
          do: {Path.relative_to(path, @lib), sites}

    assert found == @known
  end

  test "only RecordReveal files a reveal request in samen_web" do
    filing = %{Samen.Reveal.Grants => [:request]}

    found =
      for path <- Path.wildcard(Path.join(@lib, "**/*.ex")),
          sites(File.read!(path), filing) != [],
          do: Path.relative_to(path, @lib)

    assert found == ["samen/web/operator/record_reveal.ex"]
    assert sites("alias Samen.Reveal.Grants\nGrants.request(%{})", filing) == [{Samen.Reveal.Grants, :request}]
  end

  test "the scan sees every way to name a decision function (it can fail)" do
    for source <- [
          "Samen.Reveal.Grants.approve(id, %{})",
          "alias Samen.Reveal.Grants\nGrants.approve(id, %{})",
          "alias Samen.Reveal.Grants, as: G\nG.approve(id, %{})",
          "alias Samen.Reveal.{Grants, RevealGrant}\n&Grants.approve/2",
          "alias Samen.Reveal\nReveal.Grants.approve(id, %{})"
        ],
        do: assert(sites(source) == [{Samen.Reveal.Grants, :approve}], source)

    assert sites("import Samen.Reveal.Grants") == [{Samen.Reveal.Grants, :import}]
    assert sites("apply(Samen.Approvals, :approve, [id, by])") == [{Samen.Approvals, :apply}]
    assert sites("alias Samen.Reveal.Grants\nGrants.pending_for_org_result(id, [])") == []
  end
end
