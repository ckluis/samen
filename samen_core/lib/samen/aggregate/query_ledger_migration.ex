defmodule Samen.Aggregate.QueryLedgerMigration do
  @moduledoc """
  The query-budget ledger table `aqb_query_ledger` (T4.5 clause (c)), defined ONCE (ADR-055). One row per aggregate
  read, keyed by the COHORT being queried (not the actor); backs `Samen.Aggregate.QueryLedgerRow`. Bounded columns
  only, no PII. Without the table the aggregate query budget FAILS OPEN (`Samen.Aggregate.QueryBudget`), so a database
  that lacks it has no per-cohort accounting at all.

  The shape is the one the demo and driftwood verticals deployed (raw SQL, `TIMESTAMPTZ` with `now()` defaults, the
  cohort index `aqb_query_ledger_cohort_idx`, catalog rows in the same transaction), because a database built from
  those migrations must be adoptable without changes. (The samen_core test host's own copy is an Ecto-DSL variant with
  `timestamp` columns; the delegate converges it, `Samen.Schema.V01.variants/1`, `Samen.Schema.VariantsTest`.)
  """

  @table "aqb_query_ledger"
  @resource "Samen.Aggregate.QueryLedgerRow"
  @fields [
    {"aqb_id", "id", "UUID"},
    {"aqb_resource", "resource", "String"},
    {"aqb_cohort_key", "cohort_key", "String"},
    {"aqb_tenant_scope", "tenant_scope", "String"},
    {"aqb_cell_count", "cell_count", "Integer"},
    {"aqb_actor_id", "actor_id", "String"},
    {"aqb_read_at", "read_at", "UTCDatetimeUsec"},
    {"aqb_inserted_at", "inserted_at", "UTCDatetimeUsec"}
  ]

  @doc "Create the table, its cohort-window index and its catalog rows (inside a migration)."
  @spec up() :: :ok
  def up do
    exec(
      """
      CREATE TABLE #{@table} (
        aqb_id           UUID          NOT NULL DEFAULT gen_random_uuid(),
        aqb_resource     TEXT          NOT NULL,
        aqb_cohort_key   TEXT          NOT NULL,
        aqb_tenant_scope TEXT          NOT NULL DEFAULT '__aggregate__',
        aqb_cell_count   INTEGER       NOT NULL DEFAULT 1,
        aqb_actor_id     TEXT,
        aqb_read_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
        aqb_inserted_at  TIMESTAMPTZ   NOT NULL DEFAULT now(),
        PRIMARY KEY (aqb_id)
      )
      """,
      "DROP TABLE IF EXISTS #{@table}"
    )

    exec(
      "CREATE INDEX aqb_query_ledger_cohort_idx ON #{@table} (aqb_resource, aqb_cohort_key, aqb_tenant_scope, aqb_read_at)",
      "DROP INDEX IF EXISTS aqb_query_ledger_cohort_idx"
    )

    exec(
      "INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ('#{@table}', '#{@resource}') ON CONFLICT (tam_table_name) DO NOTHING",
      "DELETE FROM tam_table WHERE tam_table_name = '#{@table}'"
    )

    for {col, logical, type} <- @fields do
      exec(
        """
        INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type)
        VALUES ('#{@table}', '#{col}', '#{logical}', '#{type}')
        ON CONFLICT (fld_table_name, fld_column_name) DO NOTHING
        """,
        "DELETE FROM fld_field WHERE fld_table_name = '#{@table}' AND fld_column_name = '#{col}'"
      )
    end

    :ok
  end

  @doc "Drop the catalog rows, the index and the table."
  @spec down() :: :ok
  def down do
    for {col, _logical, _type} <- Enum.reverse(@fields) do
      exec1("DELETE FROM fld_field WHERE fld_table_name = '#{@table}' AND fld_column_name = '#{col}'")
    end

    exec1("DELETE FROM tam_table WHERE tam_table_name = '#{@table}'")
    exec1("DROP INDEX IF EXISTS aqb_query_ledger_cohort_idx")
    exec1("DROP TABLE IF EXISTS #{@table}")
    :ok
  end

  defp exec(up, down), do: apply(Ecto.Migration, :execute, [up, down])
  defp exec1(sql), do: apply(Ecto.Migration, :execute, [sql])
end
