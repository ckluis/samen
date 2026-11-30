defmodule Samen.Aggregate.QueryLedgerMigration do
  @moduledoc """
  The query-budget ledger table `aqb_query_ledger` (T4.5 clause (c)), defined ONCE (ADR-055). One row per aggregate
  read, keyed by the COHORT being queried (not the actor); backs `Samen.Aggregate.QueryLedgerRow`. Bounded columns
  only, no PII; plain Ecto DDL, not catalogued. Without the table the aggregate query budget FAILS OPEN
  (`Samen.Aggregate.QueryBudget`), so a database that lacks it has no per-cohort accounting at all.
  """
  import Ecto.Migration

  @doc "Create the table and its cohort-window index (inside a migration)."
  @spec up() :: :ok
  def up do
    create table(:aqb_query_ledger, primary_key: false) do
      add(:aqb_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:aqb_resource, :text, null: false)
      # The cohort being queried: the load-bearing accounting granularity.
      add(:aqb_cohort_key, :text, null: false)
      # "__aggregate__" for the cross-tenant plane.
      add(:aqb_tenant_scope, :text, null: false, default: "__aggregate__")
      add(:aqb_cell_count, :integer, null: false, default: 1)
      # Forensics only, never the accounting unit.
      add(:aqb_actor_id, :string)
      add(:aqb_read_at, :utc_datetime_usec, null: false)
      add(:aqb_inserted_at, :utc_datetime_usec, null: false)
    end

    # The per-cohort window-count query.
    create(index(:aqb_query_ledger, [:aqb_resource, :aqb_cohort_key, :aqb_tenant_scope, :aqb_read_at]))
    :ok
  end

  @doc "Drop the table."
  @spec down() :: :ok
  def down do
    drop(table(:aqb_query_ledger))
    :ok
  end
end
