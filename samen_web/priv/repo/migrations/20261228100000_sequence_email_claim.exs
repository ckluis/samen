defmodule Samen.WebTest.Repo.Migrations.SequenceEmailClaim do
  @moduledoc "The columns an email of a sequence needs to be taken by one worker (ADR-014 §8)."
  use Samen.Migration

  def up, do: Samen.Sequences.Migration.add_claim(__MODULE__, Samen.WebTest.Outreach)
  def down, do: Samen.Sequences.Migration.remove_claim(Samen.WebTest.Outreach)
end
