defmodule Samen.Schema.Widen do
  @moduledoc false
  # Whole-number columns that a large installation outgrows. An `INTEGER` ends at 2,147,483,647: 21.4 million dollars in cents, or 24 days in
  # milliseconds. `Samen.Schema.V10` makes the framework's own such columns `BIGINT`; `money/1` finds every column in cents that is not.
  #
  # Postgres writes a table anew when an `INTEGER` column becomes `BIGINT`, and nobody reads or writes the table meanwhile. A table over the
  # row limit of `Samen.Schema.SuiteMove` is therefore refused, with the statement for a quiet hour. So is one a view reads the column of:
  # Postgres does not change it under a view.

  alias Samen.Schema.{Ctx, Diff, SuiteMove}

  @type columns :: [{table :: String.t(), [column :: String.t()]}]

  @doc "The columns of `wanted` that are there and are `INTEGER` or `SMALLINT`."
  @spec narrow(module(), columns()) :: columns()
  def narrow(repo, wanted) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT c.relname::text, a.attname::text FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
        WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p') AND a.attnum > 0 AND NOT a.attisdropped
          AND a.atttypid IN ('int2'::regtype, 'int4'::regtype) AND c.relname = ANY($1)
        """,
        [Enum.map(wanted, &elem(&1, 0))]
      )

    for {table, columns} <- wanted, found = Enum.filter(columns, &([table, &1] in rows)), found != [], do: {table, found}
  end

  @doc "The columns whose name says cents and that are `INTEGER` or `SMALLINT`, in every table of `repo` but the partitions of another."
  @spec money(module()) :: columns()
  def money(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT c.relname::text, a.attname::text FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
      WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition AND a.attnum > 0 AND NOT a.attisdropped
        AND a.atttypid IN ('int2'::regtype, 'int4'::regtype) AND a.attname LIKE '%\\_cents'
      ORDER BY 1, 2
      """)

    rows |> Enum.group_by(&hd/1, &List.last/1) |> Enum.sort()
  end

  @doc "The statement that widens `columns` of `table`, in one writing of the table."
  @spec sql(String.t(), [String.t()]) :: String.t()
  def sql(table, columns), do: "ALTER TABLE #{table} " <> Enum.map_join(columns, ", ", &"ALTER COLUMN #{&1} TYPE BIGINT")

  @doc "What a step says it does with these columns."
  @spec changes(columns()) :: [Diff.difference()]
  def changes(narrow), do: for({table, columns} <- narrow, do: %{table: table, kind: :narrow, name: Enum.join(columns, ", "), expected: "bigint", actual: "integer"})

  @doc "What stops a step from widening these columns in its transaction."
  @spec blockers(Ctx.t(), columns()) :: [Diff.difference()]
  def blockers(ctx, narrow) do
    for {table, columns} <- narrow, blocker <- large(ctx, table, columns) ++ views(ctx, table, columns), do: blocker
  end

  defp large(ctx, table, columns) do
    limit = SuiteMove.row_limit()

    if SuiteMove.more_rows?(ctx.repo, table, limit),
      do: [%{table: table, kind: :too_large_to_widen, name: Enum.join(columns, ", "), expected: limit, actual: sql(table, columns)}],
      else: []
  end

  defp views(ctx, table, columns) do
    %{rows: rows} =
      ctx.repo.query!(
        """
        SELECT DISTINCT v.relname::text FROM pg_depend d JOIN pg_rewrite r ON r.oid = d.objid JOIN pg_class v ON v.oid = r.ev_class
          JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
        WHERE d.classid = 'pg_rewrite'::regclass AND d.refclassid = 'pg_class'::regclass
          AND d.refobjid = (SELECT oid FROM pg_class WHERE relname = $1 AND relnamespace = current_schema()::regnamespace) AND a.attname = ANY($2) ORDER BY 1
        """,
        [table, columns]
      )

    for [view] <- rows, do: %{table: table, kind: :widen_under_view, name: view, expected: Enum.join(columns, ", "), actual: :present}
  end
end
