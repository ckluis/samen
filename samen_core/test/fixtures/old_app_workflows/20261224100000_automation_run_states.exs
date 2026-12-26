defmodule Driftwood.Repo.Migrations.AutomationRunStates do
  @moduledoc "The steps of a run (ADR-061 §6): the columns of `dru_run`, empty or with a default, and its history `dtr_transition`."
  use Samen.Migration

  alias Driftwood.Automation.{Run, Transition}

  def up, do: Samen.Automation.Migration.add_run_states(__MODULE__, Run, Transition)
  def down, do: Samen.Automation.Migration.remove_run_states(Run, Transition)
end
