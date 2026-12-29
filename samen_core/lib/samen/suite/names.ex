defmodule Samen.Suite.Names do
  @moduledoc false
  # The names of the framework's suites in this app (ADR-058): which tables they use, which module of the app they came from,
  # and what a module name stored in a row means now.
  #
  # ## The map
  #
  # A new app configures nothing and gets the suite's declared abbrevs. An app that already has the tables keeps their names:
  #
  #     config :samen_core, Samen.Scopes.Identity,
  #       adopted_from: MyApp.Operator,
  #       prefixes: [org: "doo", user: "dou", ...]
  #
  # `prefixes` names every resource of the suite. A missing one stops the build, and the error prints the whole block with the
  # abbrevs the registry holds for the app's own modules. A default is never assumed for it: the schema step would find no table
  # under that name and create an empty one beside the app's rows.
  #
  # A role that a later step brings to the suite (`added:` of `Samen.Suite`) may be left out: no app has rows of it yet, so it gets its
  # declared abbrev. The entry keeps such roles apart (`added`), and what is asked about the app's former tables never sees them.
  #
  # ## A suite the app had twice
  #
  # An app that mounted a scope for its organisations and again for its operator has two sets of tables. The second one is named too:
  #
  #     config :samen_core, Samen.Scopes.Billing,
  #       adopted_from: MyApp.Billing,
  #       prefixes: [customer: "abc", ...],
  #       merged_from: MyApp.Operator,
  #       merged_prefixes: [customer: "opc", ...]
  #
  # The tables of `adopted_from` stay, and the schema step moves the rows of `merged_from` into them (`Samen.Schema.SuiteMerge`). Both
  # modules are former names of the suite.
  #
  # ## Three places, one answer
  #
  # The map is compiled into the resources, written in the config, and recorded in the database by the schema step that moves
  # the suite (`sch_names`, `Samen.Schema.Version`). `check/2` compares the three for every suite the app lists in
  # `:host_domains`; `Samen.Schema.Status.check/2` runs it, so an app whose names disagree does not start. Neither does one that lists the
  # suite and still mounts the scope under its former name, or one that lists a suite without the suite its rows refer to.
  #
  # ## Former names
  #
  # Rows and old migrations keep the name of the module that wrote them. `current/1` and `resolve/1` answer the module that
  # name means now, and `names_of/1` answers every name a reader has to match. All of them leave a name alone that belongs to
  # no adopted suite. Append-only history is not rewritten.
  #
  # What the app writes for later carries the former name as long as the suite is adopted (`stored/1`): a job in the queue, the link in an
  # email. The release before reads it then, and a link sent years ago stays the link it was.

  alias Samen.Schema.Version

  @type entry :: %{
          required(:adopted_from) => module() | nil,
          required(:prefixes) => %{atom() => String.t()},
          optional(:added) => %{atom() => String.t()},
          optional(:added_defaults) => keyword(String.t()),
          optional(:linked) => [module()],
          optional(:merged_from) => module(),
          optional(:merged_prefixes) => %{atom() => String.t()}
        }

  @guide "docs/upgrade/from-v0.1.0.md step D31"

  # ---------------------------------------------------------------------------
  # The map: config -> entry

  @doc "The names `suite` compiles with (called while the suite's domain compiles, see `Samen.Suite`)."
  @spec compile!(Macro.Env.t(), module(), keyword(String.t()), keyword(String.t())) :: entry()
  def compile!(%Macro.Env{} = env, suite, defaults, added \\ []) do
    entry!(suite, defaults, Application.compile_env(env, :samen_core, suite, []), added)
  end

  @doc """
  The entry a config means for `suite`; raises `ArgumentError` with what to write when it is incomplete or wrong. `added` are the roles a
  later step brought, with their declared abbrevs.
  """
  @spec entry!(module(), keyword(String.t()), keyword(), keyword(String.t())) :: entry()
  def entry!(suite, defaults, config, added \\ [])
  def entry!(suite, defaults, config, []), do: entry_of!(suite, defaults, config)

  def entry!(suite, defaults, config, added) do
    prefixes = if Keyword.keyword?(config), do: config[:prefixes] || [], else: []
    {named, own} = if Keyword.keyword?(prefixes), do: Keyword.split(prefixes, Keyword.keys(added)), else: {[], prefixes}
    entry = entry_of!(suite, defaults, if(named == [], do: config, else: Keyword.put(config, :prefixes, own)))
    added = Keyword.merge(added, named)
    well_formed!(suite, defaults ++ added, Map.to_list(entry.prefixes) ++ added)
    Map.put(entry, :added, Map.new(added))
  end

  defp entry_of!(suite, defaults, config) do
    unless Keyword.keyword?(config) and Keyword.keys(config) -- [:adopted_from, :prefixes, :merged_from, :merged_prefixes, :json_api] == [] do
      raise ArgumentError,
            "config :samen_core, #{inspect(suite)} takes `adopted_from:`, `prefixes:` and `json_api:` only, and `merged_from:` with " <>
              "`merged_prefixes:` for a suite the app had twice, got: #{inspect(config)}"
    end

    from = config[:adopted_from]
    prefixes = config[:prefixes] || []
    unless Keyword.keyword?(prefixes), do: raise(ArgumentError, "#{inspect(suite)}: `prefixes:` is a keyword list, got: #{inspect(prefixes)}")
    merged? = config[:merged_from] != nil or config[:merged_prefixes] != nil
    unknown = Keyword.keys(prefixes) -- Keyword.keys(defaults)
    missing = Keyword.keys(defaults) -- Keyword.keys(prefixes)

    cond do
      unknown != [] ->
        raise ArgumentError, "#{inspect(suite)} has no resource #{list(unknown)}; it has #{list(Keyword.keys(defaults))}"

      merged? and from == nil ->
        raise ArgumentError, "#{inspect(suite)}: `merged_from:` needs `adopted_from:`, the app's own module whose tables stay"

      from == nil ->
        well_formed!(suite, defaults, Keyword.merge(defaults, prefixes))
        %{adopted_from: nil, prefixes: Map.merge(Map.new(defaults), Map.new(prefixes))}

      not is_atom(from) ->
        raise ArgumentError, "#{inspect(suite)}: `adopted_from:` is the app's own module these tables came from, got: #{inspect(from)}"

      missing != [] ->
        raise ArgumentError, """
        #{inspect(suite)} is adopted from #{inspect(from)}, and `prefixes:` does not name #{list(missing)}. It names every resource \
        of the suite. The abbrev registry holds these for #{inspect(from)}; write in config/config.exs:

        #{proposal(suite, from, Keyword.keys(defaults))}
        """

      true ->
        well_formed!(suite, defaults, prefixes)
        merge_entry!(%{adopted_from: from, prefixes: Map.new(prefixes)}, suite, defaults, config, merged?)
    end
  end

  defp well_formed!(suite, defaults, prefixes) do
    if Enum.any?(prefixes, fn {_role, prefix} -> not Samen.AbbrevRegistry.valid_shape?(prefix) end) or
         length(Enum.uniq_by(prefixes, &elem(&1, 1))) != length(defaults) do
      raise ArgumentError, "#{inspect(suite)}: each prefix is 3 lowercase letters and is used once, got: #{inspect(prefixes)}"
    end
  end

  defp merge_entry!(entry, _suite, _defaults, _config, false), do: entry

  # the second set is named like the first, and shares no abbrev and no module with it
  defp merge_entry!(entry, suite, defaults, config, true) do
    if config[:merged_from] == nil, do: raise(ArgumentError, "#{inspect(suite)}: `merged_prefixes:` needs `merged_from:`, the module of the second set")
    %{adopted_from: from, prefixes: prefixes} = entry_of!(suite, defaults, adopted_from: config[:merged_from], prefixes: config[:merged_prefixes] || [])
    shared = for {_role, prefix} <- prefixes, prefix in Map.values(entry.prefixes), do: prefix

    if from == entry.adopted_from or shared != [] do
      raise ArgumentError,
            "#{inspect(suite)}: `merged_from:` and `merged_prefixes:` name a second set of tables, and share nothing with the first; " <>
              "both have: #{if shared == [], do: inspect(from), else: Enum.join(Enum.sort(shared), ", ")}"
    end

    Map.merge(entry, %{merged_from: from, merged_prefixes: prefixes})
  end

  @doc "The config block that adopts `suite` from `from`, with the abbrevs the registry holds for the app's own modules."
  @spec proposal(module(), module(), [atom()]) :: String.t()
  def proposal(suite, from, roles) do
    # a release has no registry file of the app; there is no refusal of a build to word there
    rows = if File.exists?(Samen.AbbrevRegistry.path()), do: Samen.AbbrevRegistry.load(), else: %{}
    by_owner = Map.new(rows, fn {abbrev, owner} -> {owner, abbrev} end)

    lines =
      Enum.map_join(roles, ",\n", fn role ->
        owner = inspect(resource_module(from, role))

        case by_owner do
          %{^owner => abbrev} -> ~s(    #{role}: "#{abbrev}")
          _ -> ~s(    #{role}: "???" # the registry has no abbrev for #{owner})
        end
      end)

    "config :samen_core, #{inspect(suite)},\n  adopted_from: #{inspect(from)},\n  prefixes: [\n#{lines}\n  ]"
  end

  @doc """
  The module of `role` under `namespace`: `:api_key` is `<namespace>.ApiKey`. The history of a resource stands under it, so
  `:page_version` is `<namespace>.Page.Version`.
  """
  @spec resource_module(module(), atom()) :: module()
  def resource_module(namespace, role), do: Module.concat(namespace, role |> Atom.to_string() |> path() |> Macro.camelize())

  defp path(role), do: if(String.ends_with?(role, "_version"), do: String.replace_suffix(role, "_version", "/version"), else: role)

  @doc """
  The abbrev the map gives the framework resource `module`: the one in the app's config, or the suite's own default. `nil` for a
  module of no suite. It reads the config, so a resource the versioning generates may ask while the suite compiles.
  """
  @spec abbrev_of(module()) :: String.t() | nil
  def abbrev_of(module) do
    with {suite, last} <- split(module) do
      config = Application.get_env(:samen_core, suite, [])
      given = if Keyword.keyword?(config), do: Enum.find_value(config[:prefixes] || [], fn {role, prefix} -> if resource_module(suite, role) == module, do: prefix end)
      given || Enum.find_value(Samen.Suite.Reserved.load(), fn {prefix, owner} -> if owner == inspect(Module.concat(suite, last)), do: prefix end)
    else
      _no_suite -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Who may use an abbrev

  @doc """
  Whether the framework resource `module` may use `abbrev`, which the registry gives to somebody else. In an app that adopts
  its tables: when the map gives this resource the abbrev and the registry's owner is the matching module under
  `adopted_from`. In a new app: when it is the resource's reserved abbrev, and so for a resource the map of an adopted suite does not name
  (`entry!/4` refuses such a map unless a later step brought the resource). `:not_a_suite` for every other module.
  """
  @spec ownership(map(), map(), String.t(), module()) :: :ok | {:error, String.t()} | :not_a_suite
  def ownership(registry, reserved, abbrev, module) do
    with {suite, last} <- split(module),
         config = Application.get_env(:samen_core, suite, []),
         true <- Keyword.keyword?(config),
         from when from != nil <- config[:adopted_from],
         true <- named?(config, suite, module) or reserved[abbrev] != inspect(module) do
      former = inspect(Module.concat(from, last))
      mapped? = Enum.any?(config[:prefixes] || [], fn {role, prefix} -> prefix == abbrev and resource_module(suite, role) == module end)

      if mapped? and registry[abbrev] == former do
        :ok
      else
        {:error,
         "abbrev #{inspect(abbrev)} for #{inspect(module)} is registered to #{registry[abbrev] || "nobody"}. #{inspect(suite)} is " <>
           "adopted from #{inspect(from)}, so this resource uses the abbrev registered to #{former} and no other."}
      end
    else
      _ -> if reserved[abbrev] == inspect(module), do: :ok, else: :not_a_suite
    end
  end

  @doc """
  Why the resource `module` of a suite may not use its reserved `abbrev` in an app whose `registry` gives that abbrev to another
  module, or `nil`: the app lists the suite and did not adopt this resource, so both tables would be there under one abbrev. A table is
  never renamed, so the framework's resource, which has no table yet, gets another name in the suite's config.
  """
  @spec clash(map(), String.t(), module()) :: String.t() | nil
  def clash(registry, abbrev, module) do
    with owner when is_binary(owner) <- registry[abbrev],
         true <- owner != inspect(module),
         {suite, last} <- split(module),
         true <- suite in Samen.HostDomains.registry(),
         config = Application.get_env(:samen_core, suite, []),
         true <- Keyword.keyword?(config) and (config[:adopted_from] == nil or not named?(config, suite, module)) do
      role = last |> Macro.underscore() |> String.replace("/", "_")

      "abbrev #{inspect(abbrev)} is reserved for #{inspect(module)}, and #{owner} of this app has it. The app keeps it. Give the " <>
        "framework's resource another one before its table exists: `mix samen.abbrev.reserve --owner #{inspect(module)} --propose`, " <>
        "then in config/config.exs: config :samen_core, #{inspect(suite)}, prefixes: [#{role}: \"<the abbrev>\"]"
    else
      _ -> nil
    end
  end

  defp named?(config, suite, module), do: Enum.any?(config[:prefixes] || [], fn {role, _prefix} -> resource_module(suite, role) == module end)

  # a framework module only: an app's own module never takes another module's abbrev through a map
  defp split(module) do
    with ["Samen" <> rest | _] = parts when rest in ["", "Core"] <- Module.split(module), do: parted(parts)
  end

  # the domain, and the resource in it: `Page`, or `Page.Version`, its history
  defp parted(parts) do
    {parents, last} = Enum.split(parts, if(List.last(parts) == "Version", do: -2, else: -1))
    {Module.concat(parents), Enum.join(last, ".")}
  end

  # ---------------------------------------------------------------------------
  # Which module a name means now

  @doc "The suites this app runs: the domains it lists that are suites."
  @spec suites() :: [module()]
  def suites do
    Enum.filter(Samen.HostDomains.registry(), &suite?/1)
  end

  @doc "Whether this app runs `suite`."
  @spec runs?(module()) :: boolean()
  def runs?(suite), do: suite in suites()

  @doc "The current name of a resource, given its current or its former name (with or without `Elixir.`)."
  @spec current_name(String.t()) :: String.t()
  def current_name(name) when is_binary(name) do
    name = String.replace_prefix(name, "Elixir.", "")
    Enum.find_value(renames(), name, fn {former, current} -> if former == name, do: current end)
  end

  @doc """
  The module that `module`, a resource or a domain, is now. A module of no adopted suite is itself, and so is a domain the app still
  lists because it holds other scopes as well (`domains/1`).
  """
  @spec current(module()) :: module()
  def current(module) when is_atom(module) do
    # a domain that held several scopes is the suite its own tables stayed with, before one that merged its second set
    suites() |> Enum.sort_by(&(&1.__samen_suite__().adopted_from != module)) |> Enum.find_value(module, fn suite ->
      case suite.__samen_suite__() do
        %{adopted_from: nil} -> nil
        entry -> if module in former(entry), do: domain_now(module, suite), else: resource_now(module, suite, entry)
      end
    end)
  end

  defp domain_now(module, suite), do: if(module in Samen.HostDomains.registry(), do: module, else: suite)

  defp resource_now(module, suite, entry) do
    Enum.find_value(entry.prefixes, fn {role, _} -> if Enum.any?(former(entry), &(resource_module(&1, role) == module)), do: resource_module(suite, role) end)
  end

  @doc """
  The name `module`, a suite or a resource of one, goes by in what the app writes for later: the app's own module it was adopted from, or
  itself. A resource that a later step brought was never the app's. It reads the config, so the blueprint of a suite may ask while the suite
  compiles.
  """
  @spec stored(module()) :: module()
  def stored(module) when is_atom(module) do
    with nil <- adopted_from(module) do
      case Module.split(module) do
        [_, _ | _] = parts ->
          {suite, last} = parted(parts)
          if (from = adopted_from(suite)) && not added?(suite, module), do: Module.concat(from, last), else: module

        _ ->
          module
      end
    end
  end

  defp added?(suite, module) do
    suite?(suite) and Enum.any?(suite.__samen_suite__()[:added] || %{}, fn {role, _prefix} -> resource_module(suite, role) == module end)
  end

  defp adopted_from(suite) do
    config = Application.get_env(:samen_core, suite, [])
    if Keyword.keyword?(config), do: config[:adopted_from]
  end

  @doc """
  The domain that `name`, a module or the text of a job's argument, means for a scope whose domains export `function`
  (`:__marketing__`): the listed suite it moved into, or the named one. `:error` for every other name, and no atom is created.
  """
  @spec mounted(term(), atom()) :: {:ok, module()} | :error
  def mounted(name, function) when is_binary(name) do
    mounted(String.to_existing_atom(name), function)
  rescue
    ArgumentError -> :error
  end

  def mounted(domain, function) when is_atom(domain) do
    domains = if domain, do: domain |> domains() |> Enum.reverse(), else: []
    Enum.find_value(domains, :error, &if(Code.ensure_loaded?(&1) and function_exported?(&1, function, 0), do: {:ok, &1}))
  end

  def mounted(_other, _function), do: :error

  @doc "The app's own modules the tables of a suite came from: none for a new app, two for a suite the app had twice."
  @spec former(entry()) :: [module()]
  def former(entry), do: Enum.reject([entry.adopted_from, entry[:merged_from]], &is_nil/1)

  @doc "The domains whose resources `domain`, a domain of the app or a suite, had before the app moved some of them: itself and the listed suites whose tables came from it."
  @spec domains(module()) :: [module()]
  def domains(domain) when is_atom(domain), do: [domain | Enum.filter(suites(), &(domain in former(&1.__samen_suite__())))]

  @doc """
  The resource `name` of the app's `namespace`: what a router, a plug or a command that names a namespace means. It is
  `<namespace>.<name>`, or the suite's resource when the app moved that scope into a suite it lists. No other place builds such a
  module name.

  A new app has no former namespace. There a domain it lists stands for the app: a name the domain has no resource for is the resource
  of the listed suite that has one, so a workspace mounted on `Samen.Scopes.Identity` finds `Samen.Scopes.Billing.Plan`. A
  resource of the domain itself always comes first, and a namespace that is no listed domain answers for itself only.
  """
  @spec resource(module(), module()) :: module()
  def resource(namespace, name) when is_atom(namespace) and is_atom(name) do
    module = Module.concat(namespace, name)

    case current(module) do
      ^module -> if own?(namespace, module), do: module, else: of_new_app(name) || module
      moved -> moved
    end
  end

  # whether `module` is for the app to answer: a resource of its domain, or anything under a namespace that is no domain it lists
  defp own?(namespace, module), do: namespace not in Samen.HostDomains.registry() or module in Ash.Domain.Info.resources(namespace)

  defp of_new_app(name) do
    found =
      for suite <- suites(), %{adopted_from: nil} = entry <- [suite.__samen_suite__()], {role, _prefix} <- all(entry),
          resource_module(suite, role) == Module.concat(suite, name),
          do: resource_module(suite, role)

    List.first(found)
  end

  @doc "Every name rows of this resource may carry: the current one first, then the former ones."
  @spec names_of(module() | String.t()) :: [String.t()]
  def names_of(resource) do
    current = current_name(if is_binary(resource), do: resource, else: inspect(resource))
    [current | for({former, ^current} <- renames(), do: former)]
  end

  @doc "The loaded module a stored name means now, or `:error`. Never creates an atom from the stored text."
  @spec resolve(term()) :: {:ok, module()} | :error
  def resolve(name) when is_binary(name) do
    module = String.to_existing_atom("Elixir." <> current_name(name))
    if Code.ensure_loaded?(module), do: {:ok, module}, else: :error
  rescue
    ArgumentError -> :error
  end

  def resolve(_name), do: :error

  @doc """
  The resource `<domain>.<resource>` of the listed domain whose last segment is `scope`, or `:error`: what an object key means where
  the app's namespace is not known, or has no such module. A domain of the app comes before a suite. Never creates an atom from the
  given text.
  """
  @spec resolve_key(String.t(), String.t()) :: {:ok, module()} | :error
  def resolve_key(scope, resource) do
    suites = suites()

    (Samen.HostDomains.registry() -- suites)
    |> Enum.concat(suites)
    |> Enum.filter(&(List.last(Module.split(&1)) == scope))
    |> Enum.find_value(:error, fn domain ->
      with :error <- resolve("#{inspect(domain)}.#{resource}"), do: nil
    end)
  end

  @doc """
  The namespaces of the app that `namespace`, a domain or a namespace of one, stands beside, as lists of segments:
  `MyApp.Crm` stands under `["MyApp"]`. A suite stands beside the modules its tables came from, and in a new app beside none: what
  the app has is then found by `resolve_key/2`.
  """
  @spec roots(module()) :: [[String.t()]]
  def roots(namespace) when is_atom(namespace) do
    beside = if suite?(namespace), do: former(namespace.__samen_suite__()), else: [namespace]
    for module <- beside, {[_ | _] = root, [_]} <- [module |> Module.split() |> Enum.split(-1)], uniq: true, do: root
  end

  @doc "The namespace `resource` stands in: its module without the last segment."
  @spec namespace_of(module()) :: module()
  def namespace_of(resource) do
    case resource |> Module.split() |> Enum.drop(-1) do
      [] -> resource
      segments -> Module.concat(segments)
    end
  end

  @doc """
  The resource `name` of the scope beside `namespace`, or `nil` when the app has none: the tasks that belong to a CRM page. `scopes`
  are the names an app may have given that scope, the framework's first (`["Work", "WorkScope"]`). It is the app's own module, or
  the suite's resource when the app moved the scope, or listed the suite from the start. A suite that is switched off (`Samen.Suites`)
  is not there for its neighbours, those of the operator organisation too: the page has no such section.
  """
  @spec sibling(module(), [String.t()], String.t()) :: module() | nil
  def sibling(namespace, scopes, name) when is_atom(namespace) and is_binary(name) do
    own = for root <- roots(namespace), scope <- scopes, do: current(Module.concat(root ++ [scope, name]))

    Enum.find(own, &in_use?/1) ||
      Enum.find_value(scopes, fn scope ->
        with {:ok, module} <- resolve_key(scope, name), true <- in_use?(module), do: module, else: (_ -> nil)
      end)
  end

  defp in_use?(module), do: resource?(module) and Samen.Suites.on?(module)
  defp suite?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__samen_suite__, 0)
  defp resource?(module), do: Code.ensure_loaded?(module) and Spark.Dsl.is?(module, Ash.Resource)

  defp renames do
    for suite <- suites(), entry = suite.__samen_suite__(), from <- former(entry), {role, _prefix} <- entry.prefixes do
      {inspect(resource_module(from, role)), inspect(resource_module(suite, role))}
    end
  end

  # ---------------------------------------------------------------------------
  # Recording and checking

  @doc "The statements a schema step runs when it moves `suite`: the column, the entry in `component`'s row, `tam_resource`."
  @spec record_sql(String.t(), module()) :: [String.t()]
  def record_sql(component, suite) do
    entry = suite.__samen_suite__()
    release = to_string(Application.spec(:samen_core, :vsn))

    [Version.names_column_sql(), Version.record_names_sql(component, %{inspect(suite) => encode(entry)}, release)] ++
      catalog_sql(suite, entry, fn former, current -> {former, current} end)
  end

  @doc "The reverse of `record_sql/2`: `tam_resource` names the app's module again, and the entry goes."
  @spec forget_sql(String.t(), module()) :: [String.t()]
  def forget_sql(component, suite) do
    catalog_sql(suite, suite.__samen_suite__(), fn former, current -> {current, former} end) ++
      Version.forget_names_sql(component, [inspect(suite)])
  end

  @doc """
  The statements a step runs when it has made the tables of `roles`, which are `added:` to `suite`: one record per resource, under its name. The
  release before reads the suite's own record only, and that one does not change.
  """
  @spec record_added_sql(String.t(), module(), [atom()]) :: [String.t()]
  def record_added_sql(component, suite, roles) do
    release = to_string(Application.spec(:samen_core, :vsn))
    names = for role <- roles, into: %{}, do: {inspect(resource_module(suite, role)), %{"prefixes" => %{Atom.to_string(role) => suite.__samen_suite__().added[role]}}}
    [Version.names_column_sql(), Version.record_names_sql(component, names, release)]
  end

  @doc "The reverse of `record_added_sql/3`."
  @spec forget_added_sql(String.t(), module(), [atom()]) :: [String.t()]
  def forget_added_sql(component, suite, roles), do: Version.forget_names_sql(component, for(role <- roles, do: inspect(resource_module(suite, role))))

  defp catalog_sql(_suite, %{adopted_from: nil}, _direction), do: []

  defp catalog_sql(suite, entry, direction) do
    for role <- Enum.sort(Map.keys(entry.prefixes)) do
      module = resource_module(suite, role)
      {old, new} = direction.(inspect(resource_module(entry.adopted_from, role)), inspect(module))

      "UPDATE tam_table SET tam_resource = '#{new}' " <>
        "WHERE tam_table_name = '#{Samen.Catalog.table_name(module)}' AND tam_resource = '#{old}'"
    end
  end

  defp encode(%{adopted_from: from, prefixes: prefixes} = entry) do
    second = entry[:merged_from]
    merged = if second, do: %{"merged_from" => inspect(second), "merged_prefixes" => by_name(entry.merged_prefixes)}, else: %{}
    Map.merge(merged, %{"adopted_from" => from && inspect(from), "prefixes" => by_name(prefixes)})
  end

  defp by_name(prefixes), do: Map.new(prefixes, fn {role, prefix} -> {Atom.to_string(role), prefix} end)

  @type state :: %{suite: module(), adopted_from: module() | nil, problems: [String.t()]}

  @doc "Each suite of this app with what disagrees between the build, the config and the row of `component` in `repo`."
  @spec states(module(), String.t()) :: [state()]
  def states(repo, component) do
    case suites() do
      [] ->
        []

      suites ->
        recorded = Version.names(repo, component)

        for suite <- suites do
          compiled = suite.__samen_suite__()
          %{suite: suite, adopted_from: compiled.adopted_from, problems: problems(suite, compiled, recorded)}
        end
    end
  end

  @doc "`:ok`, or every disagreement of `states/2` as one refusal (`Samen.Schema.Status.describe/1` words it)."
  @spec check(module(), String.t()) :: :ok | {:error, {:names, %{component: String.t(), problems: [String.t()]}}}
  def check(repo, component) do
    case Enum.flat_map(states(repo, component), & &1.problems) do
      [] -> :ok
      problems -> {:error, {:names, %{component: component, problems: problems}}}
    end
  end

  @doc "The guide step for a refusal."
  @spec guide() :: String.t()
  def guide, do: @guide

  defp problems(suite, compiled, recorded) do
    build = encode(compiled)
    stale = for {role, prefix} <- all(compiled), used = used_abbrev(suite, role), used != prefix, do: {role, prefix, used}

    resources =
      for {role, prefix, used} <- Enum.sort(stale) do
        "#{inspect(suite)}: #{role} is compiled with #{inspect(used)} and its domain with #{inspect(prefix)}. Compile samen_core again."
      end

    resources ++ unlisted(suite) ++ twice(suite, compiled) ++ config_problems(suite, compiled, build) ++ recorded_problems(suite, build, recorded[inspect(suite)]) ++ added_problems(suite, compiled, recorded)
  end

  defp all(entry), do: Map.merge(entry.prefixes, Map.get(entry, :added, %{}))

  # a table that is not made yet has no record; the step that makes it is then pending, and `Samen.Schema.Status` says so
  defp added_problems(suite, compiled, recorded) do
    for {role, prefix} <- Enum.sort(compiled[:added] || %{}),
        was = recorded[inspect(resource_module(suite, role))]["prefixes"][Atom.to_string(role)],
        was != nil and was != prefix do
      "#{inspect(suite)}: #{role}: the build has #{inspect(prefix)}, the database recorded #{inspect(was)}. The recorded names are the tables that hold the rows: correct the config, then compile again."
    end
  end

  defp unlisted(suite) do
    for linked <- missing(suite) do
      "#{inspect(suite)}: its rows refer to rows of #{inspect(linked)}, which the app does not list. Add #{inspect(linked)} to `:host_domains` too."
    end
  end

  @doc "The suites that `suite` refers to and this app does not list (`linked:` of `Samen.Suite`)."
  @spec missing(module()) :: [module()]
  def missing(suite), do: Map.get(suite.__samen_suite__(), :linked, []) -- suites()

  @doc "The abbrevs by role in the statements about `suite`'s tables: its own, and those of the suites it refers to."
  @spec prefixes(module()) :: %{atom() => String.t()}
  def prefixes(suite) do
    entry = suite.__samen_suite__()
    entry |> Map.get(:linked, []) |> Enum.reduce(%{}, &Map.merge(&2, all(&1.__samen_suite__()))) |> Map.merge(all(entry))
  end

  # A former module the app still lists: two resources of one table, and each scope of the app would find the one it names.
  defp twice(suite, compiled) do
    listed = for domain <- Samen.HostDomains.registry(), not suite?(domain), Code.ensure_loaded?(domain), Spark.Dsl.is?(domain, Ash.Domain), module <- Ash.Domain.Info.resources(domain), do: module

    for from <- former(compiled), {role, _} <- Enum.sort(compiled.prefixes), module = resource_module(from, role), module in listed do
      "#{inspect(suite)}: the app also has its own #{inspect(module)} for these rows. Take the scope's `use` out of the app and use the framework's."
    end
  end

  defp used_abbrev(suite, role) do
    module = resource_module(suite, role)
    if Code.ensure_loaded?(module), do: Samen.Info.abbrev(module), else: :no_module
  end

  defp config_problems(suite, compiled, build) do
    config = entry!(suite, compiled.defaults, Application.get_env(:samen_core, suite, []), Map.get(compiled, :added_defaults, []))
    configured = encode(config)

    changed =
      for difference <- differences(build, configured, "the build has", "the config says") do
        "#{inspect(suite)}: #{difference}. Compile samen_core again with this config (`mix deps.compile samen_core --force`)."
      end

    added =
      for {role, prefix} <- Enum.sort(compiled[:added] || %{}), config.added[role] != prefix do
        "#{inspect(suite)}: #{role}: the build has #{inspect(prefix)}, the config says #{inspect(config.added[role])}. Compile samen_core again with this config (`mix deps.compile samen_core --force`)."
      end

    changed ++ added ++ clashes(suite, compiled)
  rescue
    e in ArgumentError -> [Exception.message(e)]
  end

  # The suite may be listed after samen_core was compiled. The registry of the app is in its source tree, not in a release.
  defp clashes(suite, compiled) do
    path = Samen.AbbrevRegistry.app_path()

    if path != nil and File.exists?(path) do
      registry = Samen.AbbrevRegistry.load(path)
      for {role, prefix} <- Enum.sort(all(compiled)), reason = clash(registry, prefix, resource_module(suite, role)), do: reason
    else
      []
    end
  end

  defp recorded_problems(suite, _build, nil) do
    ["#{inspect(suite)}: the database has no record of its names. Run the migration that moves this suite."]
  end

  defp recorded_problems(suite, build, recorded) do
    for difference <- differences(build, recorded, "the build has", "the database recorded") do
      "#{inspect(suite)}: #{difference}. The recorded names are the tables that hold the rows: correct the config, then compile again."
    end
  end

  defp differences(one, other, one_says, other_says) do
    one = flat(one)
    other = flat(other)

    for key <- Enum.sort(Enum.uniq(Map.keys(one) ++ Map.keys(other))), one[key] != other[key] do
      "#{key}: #{one_says} #{inspect(one[key])}, #{other_says} #{inspect(other[key])}"
    end
  end

  defp flat(%{"prefixes" => prefixes} = entry) do
    merged = for {role, prefix} <- entry["merged_prefixes"] || %{}, into: %{}, do: {"merged " <> role, prefix}
    prefixes |> Map.merge(merged) |> Map.merge(Map.take(entry, ["adopted_from", "merged_from"]))
  end

  defp list(roles), do: Enum.map_join(roles, ", ", &inspect/1)
end
