defmodule Samen.Schema.Version do
  @moduledoc false
  # The `samen_schema_version` table (abbrev `sch`, ADR-055): one row per framework schema component saying which
  # frozen step is applied. Kernel step V01 creates it, and every stamp is written in the SAME transaction as the DDL it
  # records (`Samen.Schema.Component.up/3`), so a database never says "version n" about a schema that is not at n.
  #
  # `sch_groups` is the per-group record (`%{"audit_chain" => "created" | "adopted"}`): which table groups the component
  # CREATED and which it ADOPTED from the host's own migrations. Rollback drops only what it created (ADR-055 §5). One row
  # per component stays the shape; the record is a column of that row, so it commits and rolls back with the stamp.
  #
  # `sch_names` is the names map of the framework's suites (`Samen.Suite.Names`, ADR-058). The step that first records one adds
  # the column, so a table without it has recorded nothing; `create_sql/0` stays as kernel step V01 released it. The column is not
  # in the Ecto schema below for the same reason. Another component in this table has its own row and leaves the column alone.
  #
  # `sch_merges` is what is needed to make a second table set of a suite again after its rows moved into the first
  # (`Samen.Schema.SuiteMerge`). It comes and goes like `sch_names`.
  #
  # Plain Ecto DDL and a plain `Ecto.Schema`, not an Ash resource: it must exist before any catalog row can.
  use Ecto.Schema

  @table "samen_schema_version"

  @primary_key {:component, :string, source: :sch_component, autogenerate: false}
  schema "samen_schema_version" do
    field(:version, :integer, source: :sch_version)
    field(:release, :string, source: :sch_release)
    field(:groups, :map, source: :sch_groups)
    field(:updated_at, :utc_datetime_usec, source: :sch_updated_at)
  end

  @doc "The table name."
  @spec table() :: String.t()
  def table, do: @table

  @doc "The `CREATE TABLE` statement (run by kernel step V01)."
  @spec create_sql() :: String.t()
  def create_sql do
    """
    CREATE TABLE #{@table} (
      sch_component  TEXT        NOT NULL,
      sch_version    INTEGER     NOT NULL CHECK (sch_version >= 0),
      sch_release    TEXT        NOT NULL,
      sch_groups     JSONB       NOT NULL DEFAULT '{}'::jsonb,
      sch_updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
      PRIMARY KEY (sch_component)
    )
    """
  end

  @doc """
  The statements that take `component` out of the version table: delete its row, then drop the table only when no other
  component's row remains (a DO block, so the check runs when the statement does).
  """
  @spec remove_sql(String.t()) :: [String.t()]
  def remove_sql(component) when is_binary(component) do
    [
      "DELETE FROM #{@table} WHERE sch_component = #{literal(component)}",
      "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM #{@table}) THEN DROP TABLE #{@table}; END IF; END $$"
    ]
  end

  @doc "The statement that records `component` at `version` (an upsert; `component` and `release` are quoted literals)."
  @spec stamp_sql(String.t(), non_neg_integer(), String.t()) :: String.t()
  def stamp_sql(component, version, release)
      when is_binary(component) and is_integer(version) and version >= 0 and is_binary(release) do
    """
    INSERT INTO #{@table} (sch_component, sch_version, sch_release, sch_updated_at)
    VALUES (#{literal(component)}, #{version}, #{literal(release)}, now())
    ON CONFLICT (sch_component) DO UPDATE
      SET sch_version = EXCLUDED.sch_version, sch_release = EXCLUDED.sch_release, sch_updated_at = now()
    """
  end

  @doc """
  The statement that merges `groups` (`%{group => "created" | "adopted"}`) into `component`'s record. An upsert: the row
  may not exist yet (the stamp is written after the steps); a pending row says version 0 until the stamp.
  """
  @spec record_groups_sql(String.t(), %{String.t() => String.t()}, String.t()) :: String.t()
  def record_groups_sql(component, groups, release) when is_map(groups) do
    json =
      groups
      |> Enum.sort()
      |> Enum.map_join(",", fn {group, origin} when origin in ["created", "adopted"] ->
        "\"" <> plain!(group) <> "\":\"" <> origin <> "\""
      end)

    """
    INSERT INTO #{@table} (sch_component, sch_version, sch_release, sch_groups, sch_updated_at)
    VALUES (#{literal(component)}, 0, #{literal(release)}, #{literal("{" <> json <> "}")}::jsonb, now())
    ON CONFLICT (sch_component) DO UPDATE SET sch_groups = #{@table}.sch_groups || EXCLUDED.sch_groups
    """
  end

  @doc "The statement that removes `groups` from `component`'s record."
  @spec forget_groups_sql(String.t(), [String.t()]) :: String.t()
  def forget_groups_sql(component, groups) when is_list(groups) do
    "UPDATE #{@table} SET sch_groups = sch_groups - ARRAY[#{Enum.map_join(groups, ", ", &literal(plain!(&1)))}]::text[] WHERE sch_component = #{literal(component)}"
  end

  @doc "The statement that adds the names column; it changes nothing when the column is there."
  @spec names_column_sql() :: String.t()
  def names_column_sql, do: "ALTER TABLE #{@table} ADD COLUMN IF NOT EXISTS sch_names JSONB NOT NULL DEFAULT '{}'::jsonb"

  @doc "The statement that writes `names` (`%{suite => entry}`) into `component`'s row; other suites' entries stay."
  @spec record_names_sql(String.t(), %{String.t() => map()}, String.t()) :: String.t()
  def record_names_sql(component, names, release) when is_map(names) do
    """
    INSERT INTO #{@table} (sch_component, sch_version, sch_release, sch_names, sch_updated_at)
    VALUES (#{literal(component)}, 0, #{literal(release)}, #{literal(Jason.encode!(names))}::jsonb, now())
    ON CONFLICT (sch_component) DO UPDATE SET sch_names = #{@table}.sch_names || EXCLUDED.sch_names
    """
  end

  @doc "The statements that remove `suites` from `component`'s names, then the column once no component has a name in it."
  @spec forget_names_sql(String.t(), [String.t()]) :: [String.t()]
  def forget_names_sql(component, suites) when is_list(suites) do
    [
      "UPDATE #{@table} SET sch_names = sch_names - ARRAY[#{Enum.map_join(suites, ", ", &literal/1)}]::text[] WHERE sch_component = #{literal(component)}",
      "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM #{@table} WHERE sch_names <> '{}'::jsonb) THEN ALTER TABLE #{@table} DROP COLUMN sch_names; END IF; END $$"
    ]
  end

  @doc "The statement that adds the merges column; it changes nothing when the column is there."
  @spec merges_column_sql() :: String.t()
  def merges_column_sql, do: "ALTER TABLE #{@table} ADD COLUMN IF NOT EXISTS sch_merges JSONB NOT NULL DEFAULT '{}'::jsonb"

  @doc "Write how to undo the merge of `suite` into `component`'s row, at once; other suites' entries stay. The record holds SQL, so it is a parameter."
  @spec record_merge(module(), String.t(), String.t(), map(), String.t()) :: :ok
  def record_merge(repo, component, suite, record, release) when is_map(record) do
    repo.query!(
      """
      INSERT INTO #{@table} (sch_component, sch_version, sch_release, sch_merges, sch_updated_at) VALUES ($1, 0, $2, $3, now())
      ON CONFLICT (sch_component) DO UPDATE SET sch_merges = #{@table}.sch_merges || EXCLUDED.sch_merges
      """,
      [component, release, %{suite => record}]
    )

    :ok
  end

  @doc "The statements that remove `suite` from `component`'s merges, then the column once no component has one in it."
  @spec forget_merge_sql(String.t(), String.t()) :: [String.t()]
  def forget_merge_sql(component, suite) do
    [
      "UPDATE #{@table} SET sch_merges = sch_merges - #{literal(suite)} WHERE sch_component = #{literal(component)}",
      "DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM #{@table} WHERE sch_merges <> '{}'::jsonb) THEN ALTER TABLE #{@table} DROP COLUMN sch_merges; END IF; END $$"
    ]
  end

  @doc "The recorded `%{suite => entry}` of `component` (empty when the table, the column or the row is not there)."
  @spec names(module(), String.t()) :: %{String.t() => map()}
  def names(repo, component), do: recorded(repo, component, "sch_names")

  @doc "The recorded merges of `component`, by suite; empty like `names/2`."
  @spec merges(module(), String.t()) :: %{String.t() => map()}
  def merges(repo, component), do: recorded(repo, component, "sch_merges")

  defp recorded(repo, component, column) do
    there = "SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass(current_schema() || '.#{@table}') AND attname = '#{column}' AND NOT attisdropped"

    with [_] <- repo.query!(there).rows,
         [[found]] <- repo.query!("SELECT #{column} FROM #{@table} WHERE sch_component = $1", [component]).rows do
      found
    else
      [] -> %{}
    end
  end

  @doc "The recorded `%{group => \"created\" | \"adopted\"}` of `component` (empty when there is no record)."
  @spec groups(module(), String.t()) :: %{String.t() => String.t()}
  def groups(repo, component) do
    %{rows: [[reg]]} = repo.query!("SELECT to_regclass(current_schema() || '.#{@table}')::text")

    if reg == nil do
      %{}
    else
      case repo.query!("SELECT sch_groups FROM #{@table} WHERE sch_component = $1", [component]).rows do
        [[groups]] -> groups
        [] -> %{}
      end
    end
  end

  @doc "The version `component` is stamped at in `repo`, or `0` when it has no row or the table does not exist."
  @spec installed(module(), String.t()) :: non_neg_integer()
  def installed(repo, component) do
    %{rows: [[reg]]} = repo.query!("SELECT to_regclass(current_schema() || '.#{@table}')::text")

    if reg == nil do
      0
    else
      case repo.query!("SELECT sch_version FROM #{@table} WHERE sch_component = $1", [component]).rows do
        [[version]] -> version
        [] -> 0
      end
    end
  end

  defp plain!(name) do
    unless name =~ ~r/\A[a-z_0-9]+\z/, do: raise(ArgumentError, "a schema group name is lower_snake: #{inspect(name)}")
    name
  end

  defp literal(value) do
    if String.contains?(value, "'"), do: raise(ArgumentError, "refusing a quote in a schema stamp value: #{inspect(value)}")
    "'" <> value <> "'"
  end
end
