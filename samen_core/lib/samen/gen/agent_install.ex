defmodule Samen.Gen.AgentInstall do
  @moduledoc """
  The app-level half of `mix samen.gen.agent`: what the FIRST agent of an app needs outside its own module
  (`Samen.AI.Install` holds the list, `mix samen.verify.agent_install` checks it).

  `plan!/1` reads `config/config.exs` and `priv/repo/migrations` and returns every edit without writing; `apply!/1`
  writes them. An item that is already there is left as it is, so a second agent changes nothing. When the config was
  edited so far that an item has no place to go, `plan!/1` raises, names the line to add by hand, and nothing is written.

    * `Samen.AI.Domain` in the app's `ash_domains` and in `config :samen_core, :host_domains`;
    * the seven `:samen_ai_*_repo` keys;
    * the approval kind `ai_agent_write` in the `kinds:` map of `Samen.Approvals.Registry`;
    * `Samen.Identity.ActiveMember, membership:`, when the app has the `<App>.Operator` identity mount that a web app is generated with;
    * the migration that delegates to `Samen.AI.Migration`, when no migration of the app creates one of its tables.
  """

  alias Samen.AI.Install
  alias Samen.Gen.Post

  @kind "ai_agent_write"
  @kind_entry ~s("ai_agent_write" => {:tenant, Samen.AI.Agent.WriteProposal})

  @type plan :: %{writes: [{Path.t(), String.t()}], notes: [String.t()]}

  @doc "Every edit the installation needs, computed and checked but not written."
  @spec plan!(Samen.Gen.Agent.Spec.t()) :: plan()
  def plan!(spec) do
    path = Path.join(spec.app_dir, "config/config.exs")
    unless File.exists?(path), do: Mix.raise("mix samen.gen.agent: there is no #{path}. Nothing was written.")

    source = File.read!(path)
    {block, notes} = settings(spec, parse!(source, path))

    updated =
      source
      |> add_domain(:ash_domains, path)
      |> add_domain(:host_domains, path)
      |> add_approval_kind(path)
      |> add_settings(block)

    # A text edit that broke the file, or missed, is caught here and never written.
    verify!(updated, path)

    {migration, migration_notes} = migration(spec)
    config = if updated == source, do: [], else: [{path, updated}]
    %{writes: config ++ migration, notes: notes ++ migration_notes}
  end

  @doc "Write a plan. Returns the paths written."
  @spec apply!(plan()) :: [Path.t()]
  def apply!(%{writes: writes}) do
    for {path, content} <- writes do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      path
    end
  end

  # --- the two domain lists --------------------------------------------------------------

  defp add_domain(source, list, path) do
    if domain_listed?(parse!(source, path), list) do
      source
    else
      # The list body up to its closing bracket; a list that holds a bracket (in a comment, say) is not recognised.
      case Regex.run(~r/\b#{list}(?::|,)\s*\[([^\[\]]*)\]/, source, return: :index) do
        [_, {start, length}] ->
          body = binary_part(source, start, length)
          binary_part(source, 0, start) <> append(body) <> binary_part(source, start + length, byte_size(source) - start - length)

        nil ->
          refuse!(path, "a plain `#{list}` list", "Samen.AI.Domain,", "that list")
      end
    end
  end

  defp append(body) do
    trimmed = body |> String.trim_trailing() |> String.trim_trailing(",")

    cond do
      trimmed == "" ->
        "Samen.AI.Domain"

      String.contains?(trimmed, "\n") ->
        [_, indent] = Regex.run(~r/\n([ \t]*)[^\n]*\z/, trimmed)
        [_, closing] = Regex.run(~r/([ \t]*)\z/, body)
        "#{trimmed},\n#{indent}Samen.AI.Domain\n#{closing}"

      true ->
        trimmed <> ", Samen.AI.Domain"
    end
  end

  # --- the approval kind -----------------------------------------------------------------

  defp add_approval_kind(source, path) do
    settings = parse!(source, path)

    cond do
      kind_registered?(settings) ->
        source

      not Enum.any?(settings, &match?({Samen.Approvals.Registry, _}, &1)) ->
        add_settings(source, ["config :samen_core, Samen.Approvals.Registry, kinds: %{#{@kind_entry}}"])

      true ->
        re = ~r/(config\s*\(?\s*:samen_core,\s*Samen\.Approvals\.Registry,\s*\[?\s*kinds:\s*%\{)(\s*)(\}?)/

        case Regex.run(re, source) do
          [whole, open, _space, "}"] -> String.replace(source, whole, "#{open}#{@kind_entry}}", global: false)
          [whole, open, space, ""] -> String.replace(source, whole, "#{open}#{space}#{@kind_entry},#{space}", global: false)
          nil -> refuse!(path, "the `kinds: %{...}` map of `Samen.Approvals.Registry`", "#{@kind_entry},", "that map")
        end
    end
  end

  # --- the settings block ----------------------------------------------------------------

  defp settings(spec, existing) do
    repo_lines =
      for {_resource, key} <- Install.repo_keys(), not List.keymember?(existing, key, 0) do
        "config :samen_core, #{inspect(key)}, #{spec.app_module}.Repo"
      end

    {membership_lines, notes} = membership(spec, existing)
    {repo_lines ++ membership_lines, notes}
  end

  defp membership(spec, existing) do
    operator = Path.join(spec.app_dir, "lib/#{Macro.underscore(spec.app_module)}/operator.ex")

    cond do
      Enum.any?(existing, fn {key, value} ->
        is_list(value) and
          ((key == Samen.Identity.ActiveMember and List.keymember?(value, :membership, 0)) or
             (key == Samen.AI.Agent and List.keymember?(value, :approver_membership, 0)))
      end) ->
        {[], []}

      File.exists?(operator) and File.read!(operator) =~ "Samen.Scopes.Identity" ->
        {["config :samen_core, Samen.Identity.ActiveMember, membership: #{spec.app_module}.Operator.Membership"], []}

      true ->
        {[],
         [
           "This app has no #{spec.app_module}.Operator identity mount, so no `Samen.Identity.ActiveMember, membership:` was set. An agent with a " <>
             "write tool needs one: without it nobody can approve what the agent proposes."
         ]}
    end
  end

  defp add_settings(source, []), do: source

  # Before the last `import_config`, so an environment file can still override; at the end when there is none.
  defp add_settings(source, lines) do
    block =
      "# The AI plane an agent runs on (written by `mix samen.gen.agent`, checked by `mix samen.verify.agent_install`).\n" <>
        "# `samen_core` reads the repo keys when it compiles: after a change run `mix deps.compile samen_core --force`.\n" <>
        Enum.join(lines, "\n") <> "\n"

    case Regex.scan(~r/^import_config\b/m, source, return: :index) do
      [] ->
        String.trim_trailing(source) <> "\n\n" <> block

      found ->
        [{start, _}] = List.last(found)
        binary_part(source, 0, start) <> block <> "\n" <> binary_part(source, start, byte_size(source) - start)
    end
  end

  # --- the migration ---------------------------------------------------------------------

  defp migration(spec) do
    dir = Path.join(spec.app_dir, "priv/repo/migrations")
    sources = for file <- Enum.sort(Path.wildcard(Path.join(dir, "*.exs"))), do: {Path.basename(file), File.read!(file)}
    laid = for {file, source} <- sources, table <- Install.tables(), lays?(source, table), do: {table, file}
    missing = Install.tables() -- Enum.map(laid, &elem(&1, 0))

    cond do
      missing == [] ->
        {[], []}

      laid == [] ->
        {[{Path.join(dir, "#{Post.next_migration_ts(spec.app_dir)}_samen_ai.exs"), migration_source(spec)}], []}

      true ->
        {[],
         [
           "No migration was written: #{laid |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join(", ")} already creates some of the AI " <>
             "tables. Add migrations for #{Enum.join(missing, ", ")} (the columns are in `Samen.AI.Migration`)."
         ]}
    end
  end

  defp lays?(source, table) do
    source =~ "Samen.AI.Migration.up" or source =~ ~r/create(?:_if_not_exists)?[\s(]+table\(:#{table}\b/ or
      (table == "ai_model_call" and source =~ "Samen.AI.ModelCall.Migration.up")
  end

  defp migration_source(spec) do
    """
    defmodule #{spec.app_module}.Repo.Migrations.SamenAi do
      @moduledoc "The tables of `Samen.AI.Domain`; the DDL, the indexes and the catalog rows live in `Samen.AI.Migration`."
      use Samen.Migration

      def up, do: Samen.AI.Migration.up(__MODULE__)
      def down, do: Samen.AI.Migration.down()
    end
    """
  end

  # --- reading the config ----------------------------------------------------------------

  # The settings `config/config.exs` states itself, as `{key, value}` in order: every `config :samen_core, Key, value` and
  # `config :samen_core, key: value`, and the app's own `ash_domains`. Values are read as syntax; comments are not seen.
  defp parse!(source, path) do
    case Code.string_to_quoted(source, emit_warnings: false) do
      {:ok, ast} ->
        ast |> Macro.prewalker() |> Enum.flat_map(&setting/1)

      {:error, {meta, message, token}} ->
        Mix.raise("mix samen.gen.agent: #{path} does not parse (line #{meta[:line]}: #{inspect(message)} #{token}). Nothing was written.")
    end
  end

  defp setting({:config, _, [:samen_core, key, value]}), do: [{name(key), value}]
  defp setting({:config, _, [:samen_core, pairs]}) when is_list(pairs), do: Enum.filter(pairs, &match?({_, _}, &1))
  defp setting({:config, _, [_app, pairs]}) when is_list(pairs), do: Enum.filter(pairs, &match?({:ash_domains, _}, &1))
  defp setting(_node), do: []

  defp name({:__aliases__, _, parts}), do: Module.concat(parts)
  defp name(key), do: key

  defp domain_listed?(settings, list) do
    Enum.any?(settings, fn {key, value} ->
      key == list and is_list(value) and Enum.any?(value, &(name(&1) == Samen.AI.Domain))
    end)
  end

  defp kind_registered?(settings) do
    Enum.any?(settings, fn
      {Samen.Approvals.Registry, value} -> value |> Macro.prewalker() |> Enum.any?(&match?({@kind, _}, &1))
      _ -> false
    end)
  end

  defp verify!(source, path) do
    settings = parse!(source, path)

    for list <- [:ash_domains, :host_domains], not domain_listed?(settings, list) do
      refuse!(path, "a plain `#{list}` list", "Samen.AI.Domain,", "that list")
    end

    unless kind_registered?(settings) do
      refuse!(path, "the `kinds: %{...}` map of `Samen.Approvals.Registry`", "#{@kind_entry},", "that map")
    end

    :ok
  end

  @spec refuse!(Path.t(), String.t(), String.t(), String.t()) :: no_return()
  defp refuse!(path, what, line, where) do
    Mix.raise(
      "mix samen.gen.agent: #{path} has no #{what} this generator recognises. Add the line `#{line}` to #{where} by hand and " <>
        "run the command again. Nothing was written."
    )
  end
end
