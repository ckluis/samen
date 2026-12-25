defmodule SamenCore.TestRepo.Migrations.SequenceEmailClaim do
  @moduledoc "The columns an email of a sequence needs to be taken by one worker (ADR-014 §8)."
  use Samen.Migration

  alias SamenCore.Support.OutreachFixture

  def up, do: Samen.Sequences.Migration.add_claim(__MODULE__, OutreachFixture)
  def down, do: Samen.Sequences.Migration.remove_claim(OutreachFixture)
end
