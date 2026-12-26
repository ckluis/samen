defmodule Demo.Repo.Migrations.MrrByTierBigint do
  @moduledoc """
  The monthly revenue of a plan tier becomes `BIGINT`: an `INTEGER` ends at 21.4 million dollars, and a tier adds up all its customers. The
  catalog type stays `Integer`, which has no size.
  """
  use Ecto.Migration

  def up, do: execute("ALTER TABLE amr_mrr_by_tier ALTER COLUMN amr_mrr_cents TYPE BIGINT")

  # fails, and changes nothing, when a total no longer fits
  def down, do: execute("ALTER TABLE amr_mrr_by_tier ALTER COLUMN amr_mrr_cents TYPE INTEGER")
end
