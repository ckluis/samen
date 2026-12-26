defmodule Driftwood.Repo.Migrations.CentsTotalsBigint do
  @moduledoc """
  The totals in cents of the freight summaries become `BIGINT`: an `INTEGER` ends at 21.4 million dollars, and a lane, a plan tier or a
  brokerage may add up to more. The rows are rebuilt by `Driftwood.Aggregate.Rebuild` and `Driftwood.BrokerRollup`; the catalog type stays
  `Integer`, which has no size.
  """
  use Ecto.Migration

  @columns [
    {"dag_load_volume_by_lane", "dag_gross_cents"},
    {"dtq_mrr_by_tier", "dtq_mrr_cents"},
    {"dbs_broker_summary", "dbs_gross_cents"},
    {"dbs_broker_summary", "dbs_net_payable_cents"}
  ]

  def up, do: for({table, column} <- @columns, do: execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE BIGINT"))

  # fails, and changes nothing, when a total no longer fits
  def down, do: for({table, column} <- @columns, do: execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE INTEGER"))
end
