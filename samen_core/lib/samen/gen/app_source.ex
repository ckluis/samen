defmodule Samen.Gen.AppSource do
  @moduledoc """
  Finds a resource of a generated app by reading its source: `mix samen.gen.field` runs before the app compiles with the new
  field, and `ref:Client` must name a resource that is there. It also says where the app's organisations and people are.
  """

  @type resource :: %{
          module: String.t(),
          scope: String.t(),
          resource: String.t(),
          table: String.t(),
          abbrev: String.t(),
          title: String.t() | nil,
          file: String.t()
        }

  @doc """
  The resource `name` (`Client`, or `Crm.Client`) of the app. Without a scope the one in `scope` wins; more than one
  elsewhere, or none, raises with what to write.
  """
  @spec resource!(String.t(), String.t(), String.t(), String.t() | nil) :: resource()
  def resource!(app_dir, app_module, name, scope \\ nil) do
    found =
      for %{} = r <- resources(app_dir, app_module), name in [r.resource, "#{r.scope}.#{r.resource}"], do: r

    case {found, Enum.filter(found, &(&1.scope == scope))} do
      {_, [one]} -> one
      {[one], _} -> one
      {[], _} -> raise ArgumentError, "there is no resource #{name} with its own file in this app. Make it first with `mix samen.gen.resource`."
      {many, _} -> raise ArgumentError, "more than one scope has a #{name}: write #{Enum.map_join(many, " or ", &"#{&1.scope}.#{&1.resource}")}"
    end
  end

  @doc """
  The module whose `Org`, `User` and `Membership` this app has: the framework's `Samen.Scopes.Identity` when the app lists it in
  `:host_domains`, `<App>.Operator` when that module mounts Identity itself, or `nil`.
  """
  @spec identity(String.t(), String.t()) :: String.t() | nil
  def identity(app_dir, app_module) do
    operator = Path.join(app_dir, "lib/#{Macro.underscore(app_module)}/operator.ex")

    cond do
      lists_identity?(Path.join(app_dir, "config/config.exs")) -> "Samen.Scopes.Identity"
      File.exists?(operator) and File.read!(operator) =~ "use Samen.Scopes.Identity" -> "#{app_module}.Operator"
      true -> nil
    end
  end

  # read as syntax: a comment that names the domain lists nothing
  defp lists_identity?(config) do
    with {:ok, source} <- File.read(config), {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false) do
      ast
      |> Macro.prewalker()
      |> Enum.any?(&match?({:config, _, [:samen_core, :host_domains, _]}, &1) and domain_in?(elem(&1, 2) |> List.last()))
    else
      _unreadable -> false
    end
  end

  defp domain_in?(list), do: is_list(list) and Enum.any?(list, &match?({:__aliases__, _, [:Samen, :Scopes, :Identity]}, &1))

  defp resources(app_dir, app_module) do
    pattern = ~r/\Adefmodule #{Regex.escape(app_module)}\.([A-Z]\w*)\.([A-Z]\w*) do\n/

    for file <- Path.wildcard(Path.join(app_dir, "lib/#{Macro.underscore(app_module)}/**/*.ex")),
        source = File.read!(file),
        [_, scope, resource] <- [Regex.run(pattern, source)],
        source =~ "use Samen.Resource",
        [_, abbrev] <- [Regex.run(~r/^\s*abbrev:\s*"([a-z]{3})"/m, source)],
        [_, table] <- [Regex.run(~r/^\s*table\(?\s*"([a-z0-9_]+)"/m, source)] do
      %{module: "#{app_module}.#{scope}.#{resource}", scope: scope, resource: resource, table: table, abbrev: abbrev, title: title(source), file: file}
    end
  end

  # What a person calls an entry: `name`, or else the first plain string. A vault field is a `pii_attribute` and never matches.
  defp title(source) do
    names = for [_, name] <- Regex.scan(~r/^\s*attribute[ (]:(\w+), :string\b/m, source), do: name
    if "name" in names, do: "name", else: List.first(names)
  end
end
