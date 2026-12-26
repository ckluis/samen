defmodule Driftwood.Repo.Migrations.CentsTotalsBigint do
  @moduledoc """
  Every amount in cents becomes `BIGINT`: an `INTEGER` ends at 21.4 million dollars, and a lane, a plan tier or a brokerage may add up to more.
  A settlement gets the same type, so that a sum of its parts cannot outgrow it. The rows are rebuilt by `Driftwood.Aggregate.Rebuild` and `Driftwood.BrokerRollup`; the catalog type stays
  `Integer`, which has no size.
  """
  use Ecto.Migration

  @columns [
    {"dag_load_volume_by_lane", "dag_gross_cents"},
    {"dtq_mrr_by_tier", "dtq_mrr_cents"},
    {"dbs_broker_summary", "dbs_gross_cents"},
    {"dbs_broker_summary", "dbs_net_payable_cents"},
    {"stl_settlement", "stl_linehaul_cents"},
    {"stl_settlement", "stl_advances_cents"},
    {"stl_settlement", "stl_fuel_surcharge_cents"},
    {"stl_settlement", "stl_accessorial_cents"},
    {"stl_settlement", "stl_claim_deduction_cents"}
  ]

  def up, do: for({table, column} <- @columns, do: execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE BIGINT"))

  # fails, and changes nothing, when a total no longer fits
  def down, do: for({table, column} <- @columns, do: execute("ALTER TABLE #{table} ALTER COLUMN #{column} TYPE INTEGER"))
end
