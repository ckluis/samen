defmodule Samen.DownCheckNoWayBack.ExpandAddSize do
  # An expand from after the contract.
  use Samen.Migration, phase: :expand

  def up do
    expand_setup()
    add_nullable_column(:dcn_widget, :dcn_size, :text)
  end

  def down, do: alter(table(:dcn_widget), do: remove(:dcn_size))
end
