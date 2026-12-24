defmodule Samen.WebTest.Repo.Migrations.MarketingCampaignRuns do
  @moduledoc "The columns and the indexes a campaign needs to be sent in the background (ADR-014 §7)."
  use Samen.Migration

  def up, do: Samen.Marketing.Migration.add_campaign_runs(__MODULE__, Samen.WebTest.Marketing)
  def down, do: Samen.Marketing.Migration.remove_campaign_runs(Samen.WebTest.Marketing)
end
