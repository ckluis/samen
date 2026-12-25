defmodule Samen.Lint.ModuleSource do
  @moduledoc false
  # The source of a compiled module, for checks that must see what a person wrote rather than what `use` generated: its
  # `def` clauses, its file's comment lines and its aliases. Used by `Samen.Lint.StubbedAdapters` and
  # `Samen.Lint.RouteGovernance`.

  @type clause :: %{name: atom(), args: [Macro.t()], body: Macro.t(), line: pos_integer()}
  @type t :: %{file: String.t(), lines: [String.t()], ast: Macro.t(), aliases: %{atom() => module()}}

  @doc "The modules of `otp_app`, without those compiled from its `test/` directory (fixtures no deployment carries)."
  @spec app_modules(atom()) :: [module()]
  def app_modules(otp_app) do
    Application.load(otp_app)

    case :application.get_key(otp_app, :modules) do
      {:ok, modules} -> modules |> Enum.sort() |> Enum.reject(&fixture?/1)
      _ -> []
    end
  end

  @doc "Was `module` compiled from the `test/` directory of the project the task runs in?"
  @spec fixture?(module()) :: boolean()
  def fixture?(module) do
    case path(module) do
      nil -> false
      file -> file |> Path.relative_to(File.cwd!()) |> String.starts_with?("test/")
    end
  end

  @doc "The body of `module` in its source file, or why it cannot be read."
  @spec read(module()) :: {:ok, t()} | {:error, String.t()}
  def read(module) do
    with file when is_binary(file) <- path(module) || {:error, "it was compiled without a source file"},
         {:ok, text} <- file_text(file),
         {:ok, ast} <- parse(text, file),
         body when body != nil <- find(ast, [], module) || {:error, "#{file} does not define it literally"} do
      {:ok, %{file: file, lines: String.split(text, "\n"), ast: body, aliases: aliases(ast)}}
    end
  end

  @doc "The public function clauses written in the module, in order."
  @spec clauses(t()) :: [clause()]
  def clauses(%{ast: ast}) do
    for {:def, meta, [head, [{:do, body} | _]]} <- top_level(ast), {name, args} <- [name_args(head)] do
      %{name: name, args: args, body: body, line: meta[:line]}
    end
  end

  @doc "The expressions at the top level of a module or block."
  @spec top_level(Macro.t()) :: [Macro.t()]
  def top_level({:__block__, _, exprs}), do: exprs
  def top_level(expr), do: [expr]

  @doc "The module an `{:__aliases__, _, _}` node names, with the file's aliases applied."
  @spec resolve(Macro.t(), %{atom() => module()}) :: module() | nil
  def resolve({:__aliases__, _, [first | rest] = segments}, aliases) do
    cond do
      not Enum.all?(segments, &is_atom/1) -> nil
      base = aliases[first] -> Module.concat([base | rest])
      true -> Module.concat(segments)
    end
  end

  def resolve(module, _aliases) when is_atom(module), do: module
  def resolve(_, _), do: nil

  defp path(module) do
    if Code.ensure_loaded?(module) do
      case module.module_info(:compile)[:source] do
        nil -> nil
        source -> to_string(source)
      end
    end
  end

  defp file_text(file) do
    with {:error, reason} <- File.read(file), do: {:error, "#{file}: #{:file.format_error(reason)}"}
  end

  defp parse(text, file) do
    with {:error, _} <- Code.string_to_quoted(text, file: file), do: {:error, "#{file} does not parse"}
  end

  defp find(ast, parents, target) do
    Enum.find_value(top_level(ast), fn
      {:defmodule, _, [{:__aliases__, _, segments}, [{:do, body} | _]]} ->
        if Enum.all?(segments, &is_atom/1) do
          name = parents ++ segments
          if Module.concat(name) == target, do: body, else: find(body, name, target)
        end

      _ ->
        nil
    end)
  end

  defp aliases(ast) do
    {_, found} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, names}]} = node, acc ->
          {node, for({:__aliases__, _, segs} <- names, into: acc, do: {List.last(segs), Module.concat(base ++ segs)})}

        {:alias, _, [{:__aliases__, _, segs}]} = node, acc ->
          {node, put_alias(acc, List.last(segs), segs)}

        {:alias, _, [{:__aliases__, _, segs}, [as: {:__aliases__, _, [as]}]]} = node, acc ->
          {node, put_alias(acc, as, segs)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp put_alias(acc, as, segs), do: if(Enum.all?(segs, &is_atom/1), do: Map.put(acc, as, Module.concat(segs)), else: acc)

  defp name_args({:when, _, [head | _]}), do: name_args(head)
  defp name_args({name, _, args}) when is_atom(name), do: {name, if(is_list(args), do: args, else: [])}
  defp name_args(_), do: nil
end
