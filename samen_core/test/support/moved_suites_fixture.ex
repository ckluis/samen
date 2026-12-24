defmodule SamenCore.Support.MovedSuites do
  @moduledoc """
  Kernel test fixture: Approvals and Primitives in an app that was deployed with its own mounts of them (ADR-058).

  The framework's domains are compiled here with a new app's names, and a second map would need a second build. So these two
  suites stand in for them: the same blueprints, compiled under the map in `config/config.exs`, on the table names a deployed app
  has. `Samen.SchemaScratch` builds those tables from `test/fixtures/old_app_migrations`, the migrations the generator wrote
  at the time of ADR-048.
  """

  @doc "List `domains` in this app, beside its own, until the test ends. A second call in one test replaces the first."
  def run!(domains) do
    before = Process.get(__MODULE__) || Application.fetch_env!(:samen_core, :host_domains)
    Process.put(__MODULE__, before)
    Application.put_env(:samen_core, :host_domains, before ++ domains)
    ExUnit.Callbacks.on_exit({__MODULE__, :run}, fn -> Application.put_env(:samen_core, :host_domains, before) end)
  end
end

defmodule SamenCore.Support.MovedSuites.Approvals do
  @moduledoc "Stands in for `Samen.Scopes.Approvals` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, blueprint: Samen.Approvals.Blueprint, resources: [approval: "daa"]
end

defmodule SamenCore.Support.MovedSuites.Primitives do
  @moduledoc "Stands in for `Samen.Scopes.Primitives` in a deployed app (`SamenCore.Support.MovedSuites`)."
  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Primitives.Blueprint,
    resources: [notification: "pnt", notification_preference: "npr", file: "pfl", search_index: "psh", webhook: "pwh", feature_flag: "pff"]
end
