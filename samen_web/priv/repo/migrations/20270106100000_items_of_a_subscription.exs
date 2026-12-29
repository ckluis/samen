defmodule Samen.WebTest.Repo.Migrations.ItemsOfASubscription do
  @moduledoc """
  The items of a subscription at the payment provider, on the tables of the two modules of this host that have a Billing of their own. For the
  framework's own Billing version 15 adds the column.
  """
  use Samen.Migration

  def change do
    alter table(:wbs_subscription), do: add(:wbs_subscription_items, :map)
    alter table(:wps_subscription), do: add(:wps_subscription_items, :map)
  end
end
