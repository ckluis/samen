defmodule SamenCore.TestRepo.Migrations.AutomationWorkflowSteps do
  @moduledoc "The step form of a workflow (ADR-061): `awf_steps` and `awf_steps_from_digest`, both empty."
  use Samen.Migration

  alias SamenCore.Support.AutomationFixture.Workflow

  def up, do: Samen.Automation.Migration.add_steps(__MODULE__, Workflow)
  def down, do: Samen.Automation.Migration.remove_steps(Workflow)
end
