defmodule Samen.WebTest.Repo.Migrations.RevealGrantExpiryIndex do
  @moduledoc """
  The index the reveal sweep (`Samen.Reveal.ExpirySweepWorker`) reads to find the grants that are past `expires_at`
  and still unrevoked: only the unrevoked rows are indexed, so it stays small however many grants have been revoked.
  Built `CONCURRENTLY` (an INVALID leftover of the same name is dropped first); a re-run does nothing.
  """
  use Samen.Migration, phase: :expand
  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "rvg_reveal_grant_unrevoked_expiry_idx"

  def up do
    Samen.Migration.ExpandContract.drop_invalid_index("rvg_reveal_grant", @index)

    execute(
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index} ON rvg_reveal_grant (rvg_expires_at) WHERE rvg_revoked_at IS NULL"
    )
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@index}")
  end
end
