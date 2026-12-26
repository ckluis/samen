defmodule Samen.Schema.V10 do
  @moduledoc false
  # Version 10 of the `samen` schema changes nothing, and no app needs it.
  @behaviour Samen.Schema.Step

  @impl true
  def tables, do: []

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["changes nothing"]}

  @impl true
  def needed?, do: false

  @impl true
  def up(_ctx), do: :ok

  @impl true
  def down(_ctx), do: :ok
end
