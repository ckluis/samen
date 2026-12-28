defmodule Samen.DownCheckNoWayBack.ExpandAddColor do
  # An expand from before the contract: it can only be rolled back at the schema of its own day.
  use Samen.Migration, phase: :expand

  def up do
    expand_setup()
    add_nullable_column(:dcn_widget, :dcn_color, :text)
  end

  def down, do: alter(table(:dcn_widget), do: remove(:dcn_color))
end
