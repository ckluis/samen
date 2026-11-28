defmodule Samen.AI.ProviderCallScan do
  @moduledoc """
  The provider-callback invocation scan (plan O1; ADR-043 §3.2 layer 3): the source scanner
  `Samen.AI.ProviderCallbackBypassProbeTest` proves against the whole tree. Lives in test
  support, like `Samen.AI.MaskedPayloadScan`, so a suite that calls it does not depend on
  another test file having been loaded first.

  A remote call named `complete/2` or `embed/2` (the arities `Samen.AI.Provider` declares for its two
  dispatch callbacks; `simulated?/0` and `native_tools?/0` dispatch nothing and are not scanned) is an
  OFFENDER unless its receiver is a LITERAL module that does not implement the behaviour. So the scan flags
  a receiver that is

    * a variable of ANY name (`:provider_var`: `provider`, `embedder`, `adapter`, `mod`, `impl`, ...),
    * a module attribute or an expression (`@provider`, `config.provider`, `hd(list)`: `:non_literal_receiver`),
    * a literal module that declares `@behaviour Samen.AI.Provider` (`:provider_module`), matched by the full
      name after the file's own `alias` lines are resolved (`alias Samen.AI.Provider.Fake, as: F`) and, as
      before, by the last segment of the name as written,
    * the same function captured (`&provider.complete/2`: `:capture`), or
    * handed to `apply/3`, `Kernel.apply/3` or `:erlang.apply/3` (`:apply_provider`): with the function name
      `:complete` or `:embed` and a receiver that would be flagged, or with a function name that is not a
      literal atom on a provider-like receiver (a name containing `provider`, `embedder`, `adapter`, `impl`, or
      an implementing module).

  A pipe is expanded first (`payload |> provider.complete(config)` is `provider.complete(payload, config)`).
  The one legitimate site is `Samen.AI.Chokepoint`; a `complete`/`embed` that is not a provider's is allowed only
  by the explicit, justified allowlist in the probe test, never by a name check here.

  `implementers_in_source/1` finds the behaviour's implementers (full names) so the caller can hand them to
  `offenders_in_source/3`; `offenders_with_receivers/3` also returns the receiver's source text (what the
  allowlist is keyed on).
  """

  @callbacks [:complete, :embed]
  @provider_like ~r/provider|embedder|adapter|impl/i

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
  Offenders in `content`: `[{label, line, kind}]`, kind `:provider_var | :provider_module | :non_literal_receiver |
  :capture | :apply_provider`. `provider_names` are the full names `implementers_in_source/1` found. A source that does
  not parse yields `[]` (a lib `.ex` file always parses; this is a fixture convenience, not a hole: the tree test
  would fail to compile the file first).
  """
  @spec offenders_in_source(String.t(), String.t(), [String.t()]) :: [{String.t(), non_neg_integer(), atom()}]
  def offenders_in_source(content, label, provider_names) do
    content
    |> offenders_with_receivers(label, provider_names)
    |> Enum.map(fn {l, line, kind, _receiver} -> {l, line, kind} end)
  end

  @doc "`offenders_in_source/3` with the receiver's source text as a fourth element."
  @spec offenders_with_receivers(String.t(), String.t(), [String.t()]) ::
          [{String.t(), non_neg_integer(), atom(), String.t()}]
  def offenders_with_receivers(content, label, provider_names) do
    case Code.string_to_quoted(content, emit_warnings: false) do
      {:ok, ast} ->
        ctx = %{
          full: MapSet.new(provider_names),
          last: MapSet.new(provider_names, &(&1 |> String.split(".") |> List.last())),
          aliases: collect_aliases(ast)
        }

        ast = Macro.prewalk(ast, &expand_pipe/1)

        {_ast, acc} =
          Macro.prewalk(ast, [], fn node, acc ->
            case classify(node, ctx) do
              nil -> {node, acc}
              {kind, receiver} -> {node, [{label, line_of(node), kind, Macro.to_string(receiver)} | acc]}
            end
          end)

        Enum.reverse(acc)

      {:error, _} ->
        []
    end
  end

  # `l |> f(args)` is `f(l, args)` (remote or local), so the arity a call has is the arity it is dispatched with.
  defp expand_pipe({:|>, _, [lhs, {fun, meta, args}]}) when is_list(args), do: {fun, meta, [lhs | args]}
  defp expand_pipe(node), do: node

  # --- aliases ------------------------------------------------------------------------------

  defp collect_aliases(ast) do
    {_ast, acc} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), parts)}

        {:alias, _, [{:__aliases__, _, parts}, opts]} = node, acc when is_list(opts) ->
          case Keyword.get(opts, :as) do
            {:__aliases__, _, [as]} -> {node, Map.put(acc, as, parts)}
            _ -> {node, acc}
          end

        {:alias, _, [{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, children}]} = node, acc ->
          acc =
            Enum.reduce(children, acc, fn
              {:__aliases__, _, parts}, a -> Map.put(a, List.last(parts), prefix ++ parts)
              _other, a -> a
            end)

          {node, acc}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  # --- classification -----------------------------------------------------------------------

  # `recv.complete(a, b)` / `Fake.embed(a, b)`
  defp classify({{:., _, [recv, fun]}, _, [_, _]}, ctx) when fun in @callbacks do
    with kind when not is_nil(kind) <- receiver_kind(recv, ctx), do: {kind, recv}
  end

  # `&recv.complete/2`
  defp classify({:&, _, [{:/, _, [{{:., _, [recv, fun]}, _, []}, 2]}]}, ctx) when fun in @callbacks do
    if receiver_kind(recv, ctx), do: {:capture, recv}
  end

  # `apply(recv, fun, args)`, `Kernel.apply(recv, fun, args)`, `:erlang.apply(recv, fun, args)`
  defp classify({:apply, _, [recv, fun, args]}, ctx), do: classify_apply(recv, fun, args, ctx)

  defp classify({{:., _, [{:__aliases__, _, [:Kernel]}, :apply]}, _, [recv, fun, args]}, ctx),
    do: classify_apply(recv, fun, args, ctx)

  defp classify({{:., _, [:erlang, :apply]}, _, [recv, fun, args]}, ctx), do: classify_apply(recv, fun, args, ctx)

  defp classify(_other, _ctx), do: nil

  # A literal function name is judged by name and receiver; any other function name only on a provider-like
  # receiver (so `apply(Enum, name, args)` is left alone and `apply(embedder, name, args)` is not).
  defp classify_apply(recv, fun, args, ctx) do
    cond do
      fun in @callbacks and arity_two?(args) -> if receiver_kind(recv, ctx), do: {:apply_provider, recv}
      is_atom(fun) -> nil
      provider_like?(recv, ctx) -> {:apply_provider, recv}
      true -> nil
    end
  end

  defp arity_two?(args) when is_list(args), do: length(args) == 2
  defp arity_two?(_non_literal_args), do: true

  # nil = a literal module that does not implement the behaviour (fine); anything else is flagged.
  defp receiver_kind({:__aliases__, _, [{:__MODULE__, _, _} | _]}, _ctx), do: nil

  defp receiver_kind({:__aliases__, _, parts}, ctx) when is_list(parts) do
    if implementer?(resolve(parts, ctx), ctx) or List.last(parts) in last_atoms(ctx), do: :provider_module
  end

  defp receiver_kind({:__MODULE__, _, c}, _ctx) when is_atom(c), do: nil

  defp receiver_kind(mod, ctx) when is_atom(mod) do
    name = Atom.to_string(mod)

    case String.split(name, "Elixir.", parts: 2) do
      ["", rest] -> if implementer?(String.split(rest, "."), ctx), do: :provider_module
      _erlang_module -> nil
    end
  end

  defp receiver_kind({name, _, c}, _ctx) when is_atom(name) and is_atom(c), do: :provider_var
  defp receiver_kind(_expression, _ctx), do: :non_literal_receiver

  defp resolve([first | rest] = parts, ctx) when is_atom(first) do
    case Map.fetch(ctx.aliases, first) do
      {:ok, expanded} -> expanded ++ rest
      :error -> parts
    end
  end

  defp resolve(parts, _ctx), do: parts

  defp implementer?(parts, ctx) do
    parts = Enum.map(parts, &to_string/1)
    Enum.join(parts, ".") in ctx.full
  end

  defp last_atoms(ctx), do: Enum.map(ctx.last, &String.to_atom/1)

  defp provider_like?(recv, ctx) do
    receiver_kind(recv, ctx) == :provider_module or Regex.match?(@provider_like, Macro.to_string(recv))
  end

  defp line_of({_, meta, _}) when is_list(meta), do: Keyword.get(meta, :line, 0)
  defp line_of(_), do: 0
end
