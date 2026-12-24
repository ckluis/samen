defmodule SamenCore.TestRepo.Migrations.MarketingCampaignRuns do
  @moduledoc "The columns and the indexes a campaign needs to be sent in the background (ADR-014 §7), on the `sx*` mount."
  use Samen.Migration

  alias SamenCore.Support.SuppressionFixture

  def up, do: Samen.Marketing.Migration.add_campaign_runs(__MODULE__, SuppressionFixture)
  def down, do: Samen.Marketing.Migration.remove_campaign_runs(SuppressionFixture)
end
