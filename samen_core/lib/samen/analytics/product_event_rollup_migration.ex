defmodule Samen.Analytics.ProductEventRollupMigration do
  @moduledoc """
  The funnel/retention rollup `paf_product_event_rollup` (ADR-021), defined ONCE (ADR-055). The operator analytics pane
  (`Samen.Web.Operator.Analytics.Reads`) and the tenant analytics reads read it bounded, and a generated app mounts both by
  default, so the table is part of the kernel schema: without it they render their failed-read state.

  A RAW rollup table (no Ash resource; `paf` is its column prefix, not an abbrev-registry row), two arms in one table:
  `funnel` rows `(org_id, stage)` and `retention` rows `(org_id, cohort_week, week_offset 0..4)` with a distinct-actor
  count. Token-blind (bounded ids, enum labels, a week, counts, a flag, a timestamp). It starts empty in a generated app: the
  host's product-event ledger fills it, and an empty rollup is the pane's honest "no data" state. The shape is the one
  demo, driftwood, pawchart and the samen_web test host already carry, so those databases are adopted unchanged.
  Catalogued in the same transaction.
  """

  @table "paf_product_event_rollup"
  @resource "Samen.Analytics.ProductEventRollup"
  @fields [
    {"paf_id", "id", "UUID"},
    {"paf_org_id", "org_id", "UUID"},
    {"paf_kind", "kind", "Text"},
    {"paf_stage", "stage", "Text"},
    {"paf_cohort_week", "cohort_week", "Date"},
    {"paf_week_offset", "week_offset", "Integer"},
    {"paf_actor_count", "actor_count", "Integer"},
    {"paf_suppressed", "suppressed", "Boolean"},
    {"paf_refreshed_at", "refreshed_at", "UTCDatetime"}
  ]

  @doc "Create the table, its read index and its catalog rows (inside a migration)."
  @spec up() :: :ok
  def up do
    exec(
      """
      CREATE TABLE #{@table} (
        paf_id           UUID        NOT NULL DEFAULT gen_random_uuid(),
        paf_org_id       UUID        NOT NULL,
        paf_kind         TEXT        NOT NULL,
        paf_stage        TEXT,
        paf_cohort_week  DATE,
        paf_week_offset  INTEGER,
        paf_actor_count  INTEGER     NOT NULL DEFAULT 0,
        paf_suppressed   BOOLEAN     NOT NULL DEFAULT FALSE,
        paf_refreshed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
        PRIMARY KEY (paf_id)
      )
      """,
      "DROP TABLE IF EXISTS #{@table}"
    )

    exec(
      "CREATE INDEX paf_product_event_rollup_read_idx ON #{@table} (paf_org_id, paf_kind)",
      "DROP INDEX IF EXISTS paf_product_event_rollup_read_idx"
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
    exec1("DROP INDEX IF EXISTS paf_product_event_rollup_read_idx")
    exec1("DROP TABLE IF EXISTS #{@table}")
    :ok
  end

  defp exec(up, down), do: apply(Ecto.Migration, :execute, [up, down])
  defp exec1(sql), do: apply(Ecto.Migration, :execute, [sql])
end
