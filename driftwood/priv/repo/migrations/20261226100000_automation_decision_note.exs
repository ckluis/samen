defmodule Driftwood.Repo.Migrations.AutomationDecisionNote do
  @moduledoc "The note of a person's decision (ADR-061 §6): one empty column of `dtr_transition` that holds a vault token."
  use Samen.Migration

  alias Driftwood.Automation.Transition

  def up, do: Samen.Automation.Migration.add_decision_note(__MODULE__, Transition)
  def down, do: Samen.Automation.Migration.remove_decision_note(Transition)
end
