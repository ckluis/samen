defmodule Samen.WebTest.Repo.Migrations.AutomationWorkflowSteps do
  @moduledoc "The step form of a workflow (ADR-061): `wwa_steps` and `wwa_steps_from_digest`, both empty."
  use Samen.Migration

  alias Samen.WebTest.Automation.Workflow

  def up, do: Samen.Automation.Migration.add_steps(__MODULE__, Workflow)
  def down, do: Samen.Automation.Migration.remove_steps(Workflow)
end
