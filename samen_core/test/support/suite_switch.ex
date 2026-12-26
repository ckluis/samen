defmodule SamenCore.Support.SuiteSwitch do
  @moduledoc "Switches suites off for the rest of a test (`Samen.Suites`). The config is the app's, so such a test is not async."

  @doc "`off: ids`, until the test ends or `on!/0`."
  def off!(ids), do: put([off: ids])

  @doc "The config as an app writes it, a wrong one included."
  def put(config) do
    ExUnit.Callbacks.on_exit(__MODULE__, &on!/0)
    Application.put_env(:samen_core, Samen.Suites, config)
  end

  @doc "Nothing is off."
  def on!, do: Application.delete_env(:samen_core, Samen.Suites)
end
