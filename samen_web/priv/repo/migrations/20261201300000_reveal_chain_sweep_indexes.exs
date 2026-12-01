defmodule Samen.WebTest.Repo.Migrations.RevealChainSweepIndexes do
  @moduledoc """
  The two indexes the reveal sweep (`Samen.Reveal.ExpirySweepWorker`) and the chaining of a revoke read:
  `rvl_reveal_audit (rvl_grant_id)` (the revoke's audit row of a grant) and a partial `rvg_reveal_grant (rvg_revoked_at)`
  over the revoked grants only (the sweep's walk, newest window first). Each is built `CONCURRENTLY` (an INVALID leftover
  of the same name is dropped first); a re-run does nothing.
  """
  use Samen.Migration, phase: :expand
  @disable_ddl_transaction true
  @disable_migration_lock true

  @audit_index "rvl_reveal_audit_grant_idx"
  @revoked_index "rvg_reveal_grant_revoked_idx"

  def up do
    Samen.Migration.ExpandContract.drop_invalid_index("rvl_reveal_audit", @audit_index)
    Samen.Migration.ExpandContract.drop_invalid_index("rvg_reveal_grant", @revoked_index)

    execute("CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@audit_index} ON rvl_reveal_audit (rvl_grant_id)")

    execute(
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@revoked_index} ON rvg_reveal_grant (rvg_revoked_at) WHERE rvg_revoked_at IS NOT NULL"
    )
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@revoked_index}")
    execute("DROP INDEX CONCURRENTLY IF EXISTS #{@audit_index}")
  end
end
