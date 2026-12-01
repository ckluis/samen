defmodule Samen.Schema.Version do
  @moduledoc """
  The `samen_schema_version` table (abbrev `sch`, ADR-055): one row per framework schema component saying which
  frozen step is applied. Kernel step V01 creates it, and every stamp is written in the SAME transaction as the DDL it
  records (`Samen.Schema.Component.up/3`), so a database never says "version n" about a schema that is not at n.

  `sch_groups` is the per-group record (`%{"audit_chain" => "created" | "adopted"}`): which table groups the component
  CREATED and which it ADOPTED from the host's own migrations. Rollback drops only what it created (ADR-055 §5). One row
  per component stays the shape; the record is a column of that row, so it commits and rolls back with the stamp.

  Plain Ecto DDL and a plain `Ecto.Schema`, not an Ash resource: it must exist before any catalog row can.
  """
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
