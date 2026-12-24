defmodule Demo.Repo.Migrations.MarketingCampaignRuns do
  @moduledoc "The columns and the indexes a campaign needs to be sent in the background (ADR-014 §7)."
  use Samen.Migration

  def up, do: Samen.Marketing.Migration.add_campaign_runs(__MODULE__, Demo.MarketingScope)
  def down, do: Samen.Marketing.Migration.remove_campaign_runs(Demo.MarketingScope)
end
