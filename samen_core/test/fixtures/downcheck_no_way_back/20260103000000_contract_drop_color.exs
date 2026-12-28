defmodule Samen.DownCheckNoWayBack.ContractDropColor do
  # A contract without a way back: nothing below it is reached from above it.
  use Samen.Migration, phase: :contract

  def up, do: execute("ALTER TABLE dcn_widget DROP COLUMN dcn_color")
end
