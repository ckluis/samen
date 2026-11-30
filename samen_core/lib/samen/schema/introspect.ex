defmodule Samen.Schema.Introspect do
  @moduledoc """
  Reads a table's shape out of Postgres so two databases (or a database and a committed snapshot) can be compared
  (ADR-055). Everything is plain data (string keys, strings, booleans, integers, `nil`, sorted lists), so a snapshot
  survives a JSON round trip unchanged.

  Sources: `information_schema.columns` (type, precision, nullability, default), `pg_indexes` (the index definition),
  `pg_constraint` (primary key, unique, check, foreign key, exclusion; the NOT NULL rows Postgres 18 adds are skipped,
  the columns already carry nullability), `pg_trigger` plus the trigger function's definition hash, and
  `information_schema.role_table_grants` (who holds which privilege).

  Normalization, so a snapshot taken in one database matches another's: the current schema's qualifier is removed
  from index, constraint and trigger definitions, and the app's Postgres role (`:app_role`) is written `$app_role`.
  Reads use the repo's CURRENT connection, so inside a migration they see the migration's own transaction.
  """

  @type table :: %{String.t() => term()}

  @doc "Names of the base tables (including partitioned parents, not partitions) in the current schema."
  @spec table_names(module()) :: MapSet.t(String.t())
  def table_names(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT c.relname
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p') AND NOT c.relispartition
      """)

    rows |> Enum.map(&hd/1) |> MapSet.new()
  end

  @doc "`%{table => shape}` for each of `names` that exists (an absent table is simply not a key)."
  @spec snapshot(module(), [String.t()], keyword()) :: %{String.t() => table()}
  def snapshot(repo, names, opts \\ []) do
    present = table_names(repo)

    names
    |> Enum.filter(&MapSet.member?(present, &1))
    |> Map.new(&{&1, table(repo, &1, opts)})
  end

  @doc "The shape of one table: `columns`, `indexes`, `constraints`, `triggers`, `grants`."
  @spec table(module(), String.t(), keyword()) :: table()
  def table(repo, name, opts \\ []) when is_binary(name) do
    role = Keyword.get(opts, :app_role)

    %{
      "columns" => columns(repo, name),
      "indexes" => indexes(repo, name),
      "constraints" => constraints(repo, name),
      "triggers" => triggers(repo, name),
      "grants" => grants(repo, name, role)
    }
  end

  defp columns(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT column_name, data_type, is_nullable, column_default, datetime_precision, character_maximum_length
        FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = $1
        ORDER BY column_name
        """,
        [name]
      )

    Map.new(rows, fn [col, type, nullable, default, precision, max_length] ->
      {col,
       %{"type" => type, "null" => nullable == "YES", "default" => default, "precision" => precision, "max_length" => max_length}}
    end)
  end

  defp indexes(repo, name) do
    %{rows: rows} =
      repo.query!(
        "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = current_schema() AND tablename = $1 ORDER BY indexname",
        [name]
      )

    Map.new(rows, fn [index, definition] -> {index, strip_schema(repo, definition)} end)
  end

  defp constraints(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT con.conname, con.contype::text, pg_get_constraintdef(con.oid)
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = $1 AND con.contype <> 'n'
        ORDER BY con.conname
        """,
        [name]
      )

    Map.new(rows, fn [constraint, type, definition] ->
      {constraint, %{"type" => type, "definition" => strip_schema(repo, definition)}}
    end)
  end

  defp triggers(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT t.tgname, pg_get_triggerdef(t.oid), md5(pg_get_functiondef(t.tgfoid))
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = $1 AND NOT t.tgisinternal
        ORDER BY t.tgname
        """,
        [name]
      )

    Map.new(rows, fn [trigger, definition, function_md5] ->
      {trigger, %{"definition" => strip_schema(repo, definition), "function_md5" => function_md5}}
    end)
  end

  defp grants(repo, name, role) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT DISTINCT grantee, privilege_type
        FROM information_schema.role_table_grants
        WHERE table_schema = current_schema() AND table_name = $1
        ORDER BY grantee, privilege_type
        """,
        [name]
      )

    Enum.map(rows, fn [grantee, privilege] -> [if(grantee == role, do: "$app_role", else: grantee), privilege] end)
    |> Enum.sort()
  end

  defp strip_schema(repo, definition) do
    %{rows: [[schema]]} = repo.query!("SELECT current_schema()")
    String.replace(definition, schema <> ".", "")
  end
end
