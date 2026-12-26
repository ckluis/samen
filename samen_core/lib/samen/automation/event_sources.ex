defmodule Samen.Automation.EventSources do
  @moduledoc """
  Which resources send events to the workflows (ADR-061 §6): the ones that start a workflow when a record is created, changed
  or deleted, and end a step that waits for that. An app chooses them, and none is chosen for it:

      config :samen_core, Samen.Automation,
        event_resources: [MyApp.CRM.Company, MyApp.Support.Ticket]

  `use Samen.Resource` reads the list while a resource compiles and gives a listed one the change
  `Samen.Automation.EventCapture`. A resource that is not listed has no such change, so its writes cost nothing. A resource
  may also name the change itself; it then sends the events of the actions in `on:`, which are creations and changes when
  `on:` is not given.

  The list holds the modules as they are now. When it changes, the resources compile again; for a resource of the framework
  that is `mix deps.compile samen_core --force`.
  """

  alias Samen.Automation.EventCapture
  alias Samen.Suite.Names

  @doc "Whether the app lists the resource that is compiling in `env`."
  @spec compile!(Macro.Env.t()) :: boolean()
  def compile!(%Macro.Env{} = env), do: listed?(env.module, Application.compile_env(env, :samen_core, [Samen.Automation, :event_resources], []))

  @doc """
  Whether `resource` is in the configured list, by its own name or by the one it had in the app before the framework took it (ADR-058); raises when
  that is no list of modules.
  """
  @spec listed?(module(), term()) :: boolean()
  def listed?(resource, list) do
    unless is_list(list) and Enum.all?(list, &is_atom/1),
      do: raise(ArgumentError, "config :samen_core, Samen.Automation, event_resources: takes a list of resource modules, got: #{inspect(list)}")

    resource in list or Names.stored(resource) in list
  end

  @type_of %{"created" => :create, "updated" => :update, "destroyed" => :destroy}

  @doc "Whether `resource`, as it is compiled, sends `event` (`created`, `updated` or `destroyed`)."
  @spec sends?(module(), String.t()) :: boolean()
  def sends?(resource, event) do
    type = Map.fetch!(@type_of, event)
    Ash.Resource.Info.resource?(resource) and Enum.any?(Ash.Resource.Info.changes(resource, type), &match?(%{change: {EventCapture, _opts}}, &1))
  end
end
