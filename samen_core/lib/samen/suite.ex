defmodule Samen.Suite do
  @moduledoc """
  A **suite**: an Ash domain of the framework whose tables are named by the app (ADR-058).

      defmodule Samen.Scopes.Example do
        use Ash.Domain
        use Samen.Suite, resources: [org: "ido", api_key: "key"]
        # ... the resources: Samen.Scopes.Example.Org, Samen.Scopes.Example.ApiKey
      end

  `resources:` lists every resource of the suite by role, with the abbrev a new app gets. The role `:api_key` is the module
  `<suite>.ApiKey`. An app that already has these tables says which module of its own they came from and which abbrevs they
  use, in `config/config.exs`:

      config :samen_core, Samen.Scopes.Example, adopted_from: MyApp.Operator, prefixes: [org: "doo", api_key: "dok"]

  The names are compiled in. `Samen.Suite.Names` reads them, compares them with the config and with what the database
  recorded, and answers which module a stored name means now. A suite does nothing until the app lists it in
  `config :samen_core, :host_domains`.

  ## `blueprint:`

  A suite whose resources a blueprint defines names the blueprint and writes no resource of its own:

      use Samen.Suite, blueprint: Samen.Scopes.Example.Blueprint, resources: [org: "ido", api_key: "key"]

  Each role becomes a resource of the domain: `define_org/5` of the blueprint defines `<suite>.Org`, on the app's repo
  (`Samen.Repo.compiled!/1`) and with the abbrev the map gives it.
  """

  defmacro __using__(opts) do
    defaults = Keyword.fetch!(opts, :resources)
    entry = Samen.Suite.Names.compile!(__CALLER__, __CALLER__.module, defaults)

    quote do
      unquote(define(opts[:blueprint], __CALLER__.module, Keyword.keys(defaults), entry.prefixes))

      @doc false
      def __samen_suite__, do: unquote(Macro.escape(Map.put(entry, :defaults, defaults)))
    end
  end

  defp define(nil, _suite, _roles, _prefixes), do: nil

  defp define(blueprint, suite, roles, prefixes) do
    modules = Map.new(roles, &{&1, Samen.Suite.Names.resource_module(suite, &1)})

    definitions =
      for role <- roles do
        quote do
          unquote(blueprint).unquote(:"define_#{role}")(
            unquote(modules[role]),
            :samen_core,
            unquote(suite),
            Samen.Repo.compiled!(:repo),
            unquote(prefixes[role])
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
end
