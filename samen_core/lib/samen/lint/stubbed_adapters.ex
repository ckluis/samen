defmodule Samen.Lint.StubbedAdapters do
  @moduledoc false
  # An adapter that says ok for work it did not do (`mix samen.verify.adapters`; the fail-honest contract, ADR-014).
  #
  # For each module of the app that implements a behaviour of the framework (`Samen.Delivery.Provider`,
  # `Samen.Files.Storage`, `Samen.AI.Provider` and the others), it reads the callbacks as written. A clause whose whole body is
  # a literal ok, `:ok` or `{:ok, <literal>}`, did nothing and reports success: it fails. The honest answer of an adapter that
  # is not ready is `{:error, :not_configured}` or `{:error, :not_implemented}`.
  #
  # It catches a stub, not a dishonest implementation: a body that computes, logs or calls anything is not judged. Callbacks
  # whose ok means "nothing to do" are left out: `on_reject/2` and `on_cancel/2` of `Samen.Approvals.Handler`, and `validate/2`
  # of `Samen.Automation.Action` (an action without settings).
  #
  # ## Exceptions
  #
  # A comment directly above the clause: `# adapter-ok: <why>`. The gate prints it; one that stands above no such clause fails.

  alias Samen.Lint.ModuleSource

  @nothing_to_do %{
    Samen.Approvals.Handler => [on_reject: 2, on_cancel: 2],
    Samen.Automation.Action => [validate: 2]
  }

  @marker ~r/^\s*#\s*adapter-ok:(.*)$/

  @type report :: %{checked: non_neg_integer(), violations: [String.t()], exceptions: [String.t()]}

  @doc "Judge the adapters among `modules`."
  @spec report([module()]) :: report()
  def report(modules) do
    adapters = for m <- modules, Code.ensure_loaded?(m), callbacks = callbacks(m), callbacks != [], do: {m, callbacks}
    judged = Enum.map(adapters, fn {module, callbacks} -> judge(module, callbacks) end)

    %{
      checked: length(adapters),
      violations: Enum.flat_map(judged, & &1.violations),
      exceptions: Enum.flat_map(judged, & &1.exceptions)
    }
  end

  @doc "The callbacks of the framework's behaviours that `module` declares, as `{name, arity}`."
  @spec callbacks(module()) :: [{atom(), arity()}]
  def callbacks(module) do
    for {:behaviour, behaviours} <- module.module_info(:attributes),
        behaviour <- behaviours,
        String.starts_with?(Atom.to_string(behaviour), "Elixir.Samen."),
        Code.ensure_loaded?(behaviour) and function_exported?(behaviour, :behaviour_info, 1),
        callback <- behaviour.behaviour_info(:callbacks) -- Map.get(@nothing_to_do, behaviour, []),
        uniq: true,
        do: callback
  end

  defp judge(module, callbacks) do
    case ModuleSource.read(module) do
      {:ok, source} ->
        stubs = for c <- ModuleSource.clauses(source), {c.name, length(c.args)} in callbacks, literal_ok?(c.body), do: c
        markers = markers(source)

        {excused, open} = Enum.split_with(stubs, &(markers[&1.line - 1] not in [nil, ""]))
        used = MapSet.new(excused, &(&1.line - 1))

        %{
          violations:
            Enum.map(open, &violation(module, source, &1)) ++
              for({line, _} <- Enum.sort(markers), line not in used, own?(line, source), do: stale(source, line)),
          exceptions: Enum.map(excused, &"#{where(source, &1.line)} — #{name(module, &1)}: #{markers[&1.line - 1]}")
        }

      {:error, why} ->
        %{violations: ["#{inspect(module)} implements a framework behaviour, but could not be read (#{why}) — it was not checked"], exceptions: []}
    end
  end

  defp violation(module, source, clause) do
    "#{where(source, clause.line)} — #{name(module, clause)} answers a literal ok, so the caller believes work was done that " <>
      "was not. Do the work, or answer `{:error, :not_implemented}` (`{:error, :not_configured}` when settings are missing). " <>
      "If ok is the truth here, say why in a comment above it: `# adapter-ok: <why>`"
  end

  defp stale(source, line) do
    "#{where(source, line)} — `# adapter-ok:` stands above no callback that answers a literal ok, or gives no reason. Remove it or write the reason"
  end

  defp where(source, line), do: "#{Path.relative_to_cwd(source.file)}:#{line}"
  defp name(module, clause), do: "#{inspect(module)}.#{clause.name}/#{length(clause.args)}"

  defp markers(source) do
    for {text, line} <- Enum.with_index(source.lines, 1), [_, why] <- [Regex.run(@marker, text)], into: %{}, do: {line, String.trim(why)}
  end

  # A file may hold several modules; a marker belongs to the one whose body spans it.
  defp own?(line, source) do
    {_, lines} =
      Macro.prewalk(source.ast, [], fn
        {_, meta, _} = node, lines when is_list(meta) -> {node, List.wrap(meta[:line]) ++ lines}
        node, lines -> {node, lines}
      end)

    lines != [] and line >= Enum.min(lines) - 1 and line <= Enum.max(lines)
  end

  # `_ = config` only silences a warning about an unused argument.
  defp literal_ok?({:__block__, _, exprs}) do
    case Enum.reject(exprs, &match?({:=, _, [{:_, _, _}, {_, _, ctx}]} when is_atom(ctx), &1)) do
      [last] -> literal_ok?(last)
      _ -> false
    end
  end

  defp literal_ok?(:ok), do: true
  defp literal_ok?({:ok, value}), do: literal?(value)
  defp literal_ok?(_), do: false

  defp literal?(value) when is_atom(value) or is_number(value) or is_binary(value), do: true
  defp literal?(values) when is_list(values), do: Enum.all?(values, &literal?/1)
  defp literal?({a, b}), do: literal?(a) and literal?(b)
  defp literal?({:{}, _, values}), do: literal?(values)
  defp literal?({:%{}, _, pairs}), do: literal?(pairs)
  defp literal?({:%, _, [{:__aliases__, _, _}, map]}), do: literal?(map)
  defp literal?({:-, _, [number]}) when is_number(number), do: true
  defp literal?(_), do: false
end
