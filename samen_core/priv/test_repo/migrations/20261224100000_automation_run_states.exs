defmodule SamenCore.TestRepo.Migrations.AutomationRunStates do
  @moduledoc "The steps of a run (ADR-061 §6): the columns of `sar_run`, empty or with a default, and its history `atr_transition`."
  use Samen.Migration

  alias SamenCore.Support.AutomationFixture.{Run, Transition}

  def up, do: Samen.Automation.Migration.add_run_states(__MODULE__, Run, Transition)
  def down, do: Samen.Automation.Migration.remove_run_states(Run, Transition)
end
