defmodule Samen.AI.ProviderCallScan do
  @moduledoc """
  The provider-callback invocation scan (plan O1; ADR-043 §3.2 layer 3): the source scanner
  `Samen.AI.ProviderCallbackBypassProbeTest` proves against the whole tree. Lives in test
  support, like `Samen.AI.MaskedPayloadScan`, so a suite that calls it does not depend on
  another test file having been loaded first.

  A `complete`/`embed` call is an OFFENDER when its receiver is

    * a variable named `provider` or `*_provider` (`:provider_var`),
    * a module that declares `@behaviour Samen.AI.Provider` — matched by the last segment of the
      name as written, so an alias is caught (`:provider_module`), or
    * either of those handed to `apply/3` (`:apply_provider`).

  `implementers_in_source/1` finds the behaviour's implementers (full names) so the caller can
  hand them to `offenders_in_source/3`. Honest residual: a provider module bound to a variable
  under another name, or computed at runtime, is beyond static detection.
  """

  @callbacks [:complete, :embed]

  @doc "Full names of the modules in `content` that declare `@behaviour Samen.AI.Provider`."
  @spec implementers_in_source(String.t()) :: [String.t()]
  def implementers_in_source(content) do
    case Code.string_to_quoted(content, emit_warnings: false) do
      {:ok, ast} -> ast |> collect_implementers([]) |> Enum.reverse() |> Enum.uniq()
      {:error, _} -> []
    end
  end

  defp collect_implementers({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, prefix) do
    name = prefix ++ parts

    own =
      if declares_behaviour?(body), do: [Enum.map_join(name, ".", &Atom.to_string/1)], else: []

    nested = collect_implementers(body, name)
    own ++ nested
  end

  defp collect_implementers({:__block__, _, exprs}, prefix),
    do: Enum.flat_map(exprs, &collect_implementers(&1, prefix))

  defp collect_implementers(_other, _prefix), do: []

  # Only the module's OWN statements: a nested defmodule's behaviour is its own.
  defp declares_behaviour?({:__block__, _, exprs}), do: Enum.any?(exprs, &behaviour_node?/1)
  defp declares_behaviour?(expr), do: behaviour_node?(expr)

  defp behaviour_node?({:@, _, [{:behaviour, _, [{:__aliases__, _, parts}]}]}) do
    parts in [[:Samen, :AI, :Provider], [:Provider]]
  end

  defp behaviour_node?(_), do: false

  @doc """
  Offenders in `content`: `[{label, line, kind}]`, kind `:provider_var | :provider_module |
  :apply_provider`. `provider_names` are the full names `implementers_in_source/1` found. A
  source that does not parse yields `[]` (a lib `.ex` file always parses; this is a fixture
  convenience, not a hole: the tree test would fail to compile the file first).
  """
  @spec offenders_in_source(String.t(), String.t(), [String.t()]) :: [{String.t(), non_neg_integer(), atom()}]
  def offenders_in_source(content, label, provider_names) do
    last_segments = MapSet.new(provider_names, &(&1 |> String.split(".") |> List.last()))

    case Code.string_to_quoted(content, emit_warnings: false) do
      {:ok, ast} ->
        {_ast, acc} =
          Macro.prewalk(ast, [], fn node, acc ->
            case kind(node, last_segments) do
              nil -> {node, acc}
              kind -> {node, [{label, line_of(node), kind} | acc]}
            end
          end)

        Enum.reverse(acc)

      {:error, _} ->
        []
    end
  end

  # `provider.complete(...)` / `Fake.embed(...)`
  defp kind({{:., _, [recv, fun]}, _, args}, last) when fun in @callbacks and is_list(args),
    do: receiver_kind(recv, last, :provider_var, :provider_module)

  # `apply(provider, :complete, [...])`
  defp kind({:apply, _, [recv, fun | _]}, last) when fun in @callbacks do
    if receiver_kind(recv, last, :provider_var, :provider_module), do: :apply_provider
  end

  defp kind(_other, _last), do: nil

  defp receiver_kind({name, _, ctx}, _last, var_kind, _mod_kind) when is_atom(name) and is_atom(ctx) do
    if provider_var?(name), do: var_kind
  end

  defp receiver_kind({:__aliases__, _, parts}, last, _var_kind, mod_kind) when is_list(parts) do
    if List.last(parts) in last_atoms(last), do: mod_kind
  end

  defp receiver_kind(_other, _last, _var_kind, _mod_kind), do: nil

  defp last_atoms(last), do: Enum.map(last, &String.to_atom/1)

  defp provider_var?(name) do
    s = Atom.to_string(name)
    s == "provider" or String.ends_with?(s, "_provider")
  end

  defp line_of({_, meta, _}) when is_list(meta), do: Keyword.get(meta, :line, 0)
  defp line_of(_), do: 0
end
