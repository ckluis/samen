defmodule Samen.Suite do
  @moduledoc false
  # A **suite**: an Ash domain of the framework whose tables are named by the app (ADR-058).
  #
  #     defmodule Samen.Scopes.Example do
  #       use Ash.Domain
  #       use Samen.Suite, resources: [org: "ido", api_key: "key"]
  #       # ... the resources: Samen.Scopes.Example.Org, Samen.Scopes.Example.ApiKey
  #     end
  #
  # `resources:` lists every resource of the suite by role, with the abbrev a new app gets. The role `:api_key` is the module
  # `<suite>.ApiKey`. An app that already has these tables says which module of its own they came from and which abbrevs they
  # use, in `config/config.exs`:
  #
  #     config :samen_core, Samen.Scopes.Example, adopted_from: MyApp.Operator, prefixes: [org: "doo", api_key: "dok"]
  #
  # The names are compiled in. `Samen.Suite.Names` reads them, compares them with the config and with what the database
  # recorded, and answers which module a stored name means now. A suite does nothing until the app lists it in
  # `config :samen_core, :host_domains`.
  #
  # ## `blueprint:`
  #
  # A suite whose resources a blueprint defines names the blueprint and writes no resource of its own:
  #
  #     use Samen.Suite, blueprint: Samen.Scopes.Example.Blueprint, resources: [org: "ido", api_key: "key"]
  #
  # Each role becomes a resource of the domain: `define_org/5` of the blueprint defines `<suite>.Org`, on the app's repo
  # (`Samen.Repo.compiled!/1`) and with the abbrev the map gives it.
  #
  # A definition that needs other resources of the suite gets their modules after those five: the blueprint's `links/0` says which,
  # `[membership: [:user, :org]]`. `signals/0` names the roles whose definition takes, after its links, the module of the resource's
  # archival signals; the suite defines it as `<suite>.<Resource>.Archival` (`Samen.Archival.Signals`). A blueprint with an API says in
  # `json_api_roles/0` which definitions take, last, whether the app publishes them. The app asks for it, and needs `ash_json_api` in its
  # build:
  #
  #     config :samen_core, Samen.Scopes.Example, json_api: true
  #
  # `suite_roles/0` of a blueprint names the definitions that take, last, whether they are made for a suite: that argument is `true` here,
  # and a mount in an app's own domain leaves it out.
  #
  # `versions/0` names the roles no definition is written for, because the versioning of another resource generates them (`versioned:` of
  # `Samen.Resource`): `[:page_version]` is `<suite>.Page.Version`. They are resources of the suite, with an abbrev and a table each.
  #
  # ## `linked:`
  #
  # A resource may refer to one of another suite: a converted lead to its contact. The suite says which suite that is, and the blueprint's
  # `links/0` names the role in it, `[lead: [{:crm, :person}]]`:
  #
  #     use Samen.Suite, blueprint: Samen.Scopes.SalesOps.Blueprint, resources: [vendor: "qah", lead: "qai"], linked: [crm: Samen.Scopes.Crm]
  #
  # An app that lists the first has to list the second too: `Samen.Suite.Names.check/2` and the schema step refuse it otherwise.
  #
  # ## `added:`
  #
  # A role a later schema step brings to a suite that apps have already:
  #
  #     use Samen.Suite, blueprint: Samen.Scopes.Example.Blueprint, resources: [ticket: "msp"], added: [account_note: "qar"]
  #
  # It is a resource of the suite like the others. The step that made or took over the suite does not know it, and no module of the app had
  # its rows, so a map with `adopted_from:` may leave it out: the resource then has its declared abbrev. The step that makes its table
  # records its name on its own (`Samen.Suite.Names.record_added_sql/3`), and the record of the suite stays as the release before wrote it.
  #
  # ## `mount/0` of a blueprint
  #
  # A job or a link carries the name of a domain and finds the resources by it (`Samen.Marketing.Mount`, `Samen.Sequences.Mount`). A
  # blueprint of such a scope says which function answers and what is in it, `{:__outreach__, [sequence: :sequence, contact: {:crm, :person}]}`.
  #
  # ## API key scopes
  #
  # A key names the resources it may use by the last segment of their domain (`Samen.Scope.ApiKey.family/1`). A suite the app adopted
  # keeps the segment of the former module, so a key made before the move opens the same resources after it.

  defmacro __using__(opts) do
    defaults = Keyword.fetch!(opts, :resources)
    added = Keyword.get(opts, :added, [])
    entry = Samen.Suite.Names.compile!(__CALLER__, __CALLER__.module, defaults, added)
    entry = if added == [], do: entry, else: Map.put(entry, :added_defaults, added)
    blueprint = Macro.expand(opts[:blueprint], __CALLER__)
    # names only: the suite does not depend on the other one at compile time
    linked = for {name, suite} <- opts[:linked] || [], do: {name, Macro.expand(suite, %{__CALLER__ | function: {:__samen_suite__, 0}})}
    json_api? = json_api!(__CALLER__, blueprint)

    quote do
      unquote(define(blueprint, __CALLER__.module, Keyword.keys(defaults ++ added), Map.merge(entry.prefixes, Map.get(entry, :added, %{})), linked, json_api?))
      unquote(mount(blueprint, __CALLER__.module, linked))
      unquote(family(entry.adopted_from))
      unquote(if json_api?, do: no_domain_routes())

      @doc false
      def __samen_suite__, do: unquote(Macro.escape(Map.merge(entry, %{defaults: defaults, linked: Keyword.values(linked)})))
    end
  end

  # whether the app publishes the suite's API; the blueprint raises when `ash_json_api` is not in the build
  defp json_api!(env, blueprint) do
    case Keyword.get(Application.compile_env(env, :samen_core, env.module, []), :json_api, false) do
      false -> false
      true -> of(blueprint, :json_api_roles) != [] or raise(ArgumentError, "#{inspect(env.module)} has no API: remove `json_api:` from its config")
      other -> raise ArgumentError, "config :samen_core, #{inspect(env.module)}: `json_api:` is true or false, got: #{inspect(other)}"
    end
  end

  defp of(nil, _function), do: []

  defp of(blueprint, function) do
    Code.ensure_compiled!(blueprint)
    if function_exported?(blueprint, function, 0), do: apply(blueprint, function, []), else: []
  end

  defp family(nil), do: nil

  defp family(from) do
    quote do
      @doc false
      def samen_api_family, do: unquote(from |> Module.split() |> List.last() |> Macro.underscore())
    end
  end

  # The router asks the domain for a route first, then each resource. The `AshJsonApi.Domain` extension, which answers `:error` here,
  # cannot be on a domain that defines its resources in its own body: its `json_api/1` and theirs would collide.
  defp no_domain_routes do
    quote do
      @doc false
      def json_api_match_route(_method, _path_info), do: :error
    end
  end

  # what a job or a link that carries only the domain's name finds the resources by
  defp mount(blueprint, suite, linked) do
    with {function, resources} <- of(blueprint, :mount) do
      pairs = for {key, link} <- resources, do: {key, module(suite, linked, link)}

      quote do
        @doc false
        def unquote(function)(), do: Map.new([{:repo, Samen.Repo.compiled!(:repo)} | unquote(pairs)])
      end
    else
      [] -> nil
    end
  end

  # a role of the suite, or `{name, role}` of a suite in `linked:`
  defp module(_suite, linked, {name, role}), do: linked |> Keyword.fetch!(name) |> Samen.Suite.Names.resource_module(role)
  defp module(suite, _linked, role), do: Samen.Suite.Names.resource_module(suite, role)

  defp define(nil, _suite, _roles, _prefixes, _linked, _json_api?), do: nil

  defp define(blueprint, suite, roles, prefixes, linked, json_api?) do
    links = of(blueprint, :links)
    signalling = of(blueprint, :signals)
    published = of(blueprint, :json_api_roles)
    told = of(blueprint, :suite_roles)
    generated = of(blueprint, :versions)
    modules = Map.new(roles, &{&1, Samen.Suite.Names.resource_module(suite, &1)})

    definitions =
      for role <- roles, role not in generated do
        signals = if role in signalling, do: Module.concat(modules[role], Archival)

        quote do
          unquote(signals && define_signals(signals))

          unquote(blueprint).unquote(:"define_#{role}")(
            unquote(modules[role]),
            :samen_core,
            unquote(suite),
            Samen.Repo.compiled!(:repo),
            unquote(prefixes[role]),
            unquote_splicing(for link <- Keyword.get(links, role, []), do: module(suite, linked, link)),
            unquote_splicing(List.wrap(signals)),
            unquote_splicing(if role in published, do: [json_api?], else: []),
            unquote_splicing(if role in told, do: [true], else: [])
          )
        end
      end

    quote do
      require unquote(blueprint)
      require Samen.Repo

      resources do
        (unquote_splicing(for role <- roles, do: quote(do: resource(unquote(modules[role])))))
      end

      unquote_splicing(definitions)
    end
  end

  defp define_signals(module) do
    quote do
      defmodule unquote(module) do
        @moduledoc "The `:archived` and `:restored` signals of the resource (`Samen.Archival.Signals`)."
        use Samen.Archival.Signals
      end
    end
  end
end
