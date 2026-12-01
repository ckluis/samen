defmodule Samen.Revenue.RollupMigration do
  @moduledoc """
  The revenue-movement rollup `mrr_revenue_rollup` (ADR-018), defined ONCE (ADR-055). The operator revenue pane
  (`Samen.Web.Operator.Revenue.Reads`) reads it bounded, never a live movement scan, and a generated app mounts that pane
  by default, so the table is part of the kernel schema: without it the pane renders its failed-read state.

  A RAW rollup table on the `rol_daily_event_count` precedent (no Ash resource fronts it; `mrr` is its column prefix, not an
  abbrev-registry row): grain `(org_id, period_month, kind) -> sum(delta_cents), count`, token-blind (bounded ids, a
  period, an enum label, integers, a flag, a timestamp). It starts empty in a generated app: the host's movement ledger
  fills it, and an empty rollup is the pane's honest "no data" state. The shape is the one demo, driftwood, pawchart and
  the samen_web test host already carry, so those databases are adopted unchanged. Catalogued in the same transaction.
  """

  @table "mrr_revenue_rollup"
  @resource "Samen.Revenue.RevenueRollup"
  @fields [
    {"mrr_id", "id", "UUID"},
    {"mrr_org_id", "org_id", "UUID"},
    {"mrr_period_month", "period_month", "Date"},
    {"mrr_kind", "kind", "Text"},
    {"mrr_delta_cents", "delta_cents", "Integer"},
    {"mrr_count", "count", "Integer"},
    {"mrr_suppressed", "suppressed", "Boolean"},
    {"mrr_refreshed_at", "refreshed_at", "UTCDatetime"}
  ]

  @doc "Create the table, its unique grain index and its catalog rows (inside a migration)."
  @spec up() :: :ok
  def up do
    exec(
      """
      CREATE TABLE #{@table} (
        mrr_id           UUID        NOT NULL DEFAULT gen_random_uuid(),
        mrr_org_id       UUID        NOT NULL,
        mrr_period_month DATE        NOT NULL,
        mrr_kind         TEXT        NOT NULL,
        mrr_delta_cents  INTEGER     NOT NULL DEFAULT 0,
        mrr_count        INTEGER     NOT NULL DEFAULT 0,
        mrr_suppressed   BOOLEAN     NOT NULL DEFAULT FALSE,
        mrr_refreshed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
        PRIMARY KEY (mrr_id)
      )
      """,
      "DROP TABLE IF EXISTS #{@table}"
    )

    exec(
      "CREATE UNIQUE INDEX mrr_revenue_rollup_dim_uidx ON #{@table} (mrr_org_id, mrr_period_month, mrr_kind)",
      "DROP INDEX IF EXISTS mrr_revenue_rollup_dim_uidx"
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
    exec1("DROP INDEX IF EXISTS mrr_revenue_rollup_dim_uidx")
    exec1("DROP TABLE IF EXISTS #{@table}")
    :ok
  end

  defp exec(up, down), do: apply(Ecto.Migration, :execute, [up, down])
  defp exec1(sql), do: apply(Ecto.Migration, :execute, [sql])
end
