defmodule Samen.DownCheckNoWayBack.CreateBase do
  # The table the expands touch. It has no phase, so the check does not exercise it.
  use Ecto.Migration

  def up, do: create(table(:dcn_widget, primary_key: false), do: add(:dcn_name, :text, null: false))
  def down, do: drop(table(:dcn_widget))
end
