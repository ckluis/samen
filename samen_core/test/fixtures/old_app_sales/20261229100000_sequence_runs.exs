defmodule Samen.WebTest.Repo.Migrations.SequenceRuns do
  @moduledoc "The columns an email of a workflow run needs, and the workflow a sequence has become (ADR-061 §9)."
  use Samen.Migration

  def up, do: Samen.Sequences.Migration.add_runs(__MODULE__, Samen.WebTest.Outreach)
  def down, do: Samen.Sequences.Migration.remove_runs(Samen.WebTest.Outreach)
end
