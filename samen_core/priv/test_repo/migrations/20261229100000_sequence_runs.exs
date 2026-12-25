defmodule SamenCore.TestRepo.Migrations.SequenceRuns do
  @moduledoc "The columns an email of a workflow run needs, and the workflow a sequence has become (ADR-061 §9)."
  use Samen.Migration

  alias SamenCore.Support.OutreachFixture

  def up, do: Samen.Sequences.Migration.add_runs(__MODULE__, OutreachFixture)
  def down, do: Samen.Sequences.Migration.remove_runs(OutreachFixture)
end
