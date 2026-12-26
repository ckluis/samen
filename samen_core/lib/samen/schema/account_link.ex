defmodule Samen.Schema.AccountLink do
  @moduledoc false
  # The column of Billing's customer that says which organisation an operator's customer stands for (`account_org_id`, ADR-058). Step 4 of
  # the framework schema gives it to the customer table of the suite (`Samen.Schema.V04`); `Samen.Billing.Platform` reads and writes it.
  #
  # A customer of an app's own mount carries that organisation in a custom field, `Samen.Billing.Platform.tenant_field/0`. `up/2` moves it:
  # the rows of the operator organisation get the column, the custom value goes, and so does the definition of the custom field. A value
  # that is no organisation id stays in the custom field, with its definition. `down/2` puts the values and the definitions back and drops
  # the column.

  alias Samen.Billing.Platform
  alias Samen.Schema.{Ctx, Introspect, SuiteMerge}
  alias Samen.Suite.Names

  @uuid "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"

  @doc "The customer table of `suite` in this app."
  @spec table(module()) :: String.t()
  def table(suite), do: suite |> Names.resource_module(:customer) |> Samen.Catalog.table_name()

  @doc "Whether the customer table of `suite` is there and has the column; `nil` when there is no table."
  @spec linked?(module(), module()) :: boolean() | nil
  def linked?(repo, suite) do
    table = table(suite)
    if MapSet.member?(Introspect.table_names(repo), table), do: Map.has_key?(Introspect.table(repo, table)["columns"], column(suite))
  end

  @doc "The column, as a difference `mix samen.schema.status` prints."
  @spec difference(module()) :: Samen.Schema.Diff.difference()
  def difference(suite), do: %{table: table(suite), kind: :column, name: column(suite), expected: %{"type" => "uuid", "null" => true}, actual: :absent}

  @doc "Add the column and its index, and move what the operator's customers have in the custom field into it."
  @spec up(Ctx.t(), module()) :: :ok
  def up(%Ctx{} = ctx, suite) do
    {table, prefix, field} = {table(suite), prefix(suite), Platform.tenant_field()}
    q(ctx, "ALTER TABLE #{table} ADD COLUMN #{column(suite)} UUID")

    with {:ok, operator} <- SuiteMerge.operator_org(ctx.repo) do
      q(
        ctx,
        "UPDATE #{table} SET #{column(suite)} = (#{prefix}_custom->>$2)::uuid, #{prefix}_custom = #{prefix}_custom - $2 WHERE #{prefix}_org_id = $1::text::uuid AND #{prefix}_custom->>$2 ~* $3",
        [operator, field, @uuid]
      )

      if custom_fields?(ctx) and q(ctx, "SELECT 1 FROM #{table} WHERE #{prefix}_org_id = $1::text::uuid AND #{prefix}_custom->>$2 IS NOT NULL LIMIT 1", [operator, field]) == [] do
        q(ctx, "DELETE FROM tnt_field WHERE tnt_table_name = $1 AND tnt_field_name = $2 AND tnt_org_id = $3::text::uuid", [table, field, operator])
      end
    end

    q(ctx, "CREATE INDEX #{table}_account_org_id_idx ON #{table} (#{prefix}_org_id, #{column(suite)}) WHERE #{column(suite)} IS NOT NULL")
    Samen.Migration.__catalog_sync__(ctx.caller, Names.resource_module(suite, :customer), only: [:account_org_id])
    :ok
  end

  @doc "Move the column's values back into the custom field, and drop it."
  @spec down(Ctx.t(), module()) :: :ok
  def down(%Ctx{} = ctx, suite) do
    {table, prefix, field} = {table(suite), prefix(suite), Platform.tenant_field()}

    if custom_fields?(ctx) do
      q(
        ctx,
        """
        INSERT INTO tnt_field (tnt_org_id, tnt_table_name, tnt_field_name, tnt_type, inserted_at, updated_at)
        SELECT DISTINCT #{prefix}_org_id, $1::text, $2::text, 'string', now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc' FROM #{table}
        WHERE #{column(suite)} IS NOT NULL ON CONFLICT (tnt_org_id, tnt_table_name, tnt_field_name) DO NOTHING
        """,
        [table, field]
      )
    end

    q(
      ctx,
      "UPDATE #{table} SET #{prefix}_custom = coalesce(#{prefix}_custom, '{}'::jsonb) || jsonb_build_object($1::text, #{column(suite)}::text) WHERE #{column(suite)} IS NOT NULL",
      [field]
    )

    q(ctx, "ALTER TABLE #{table} DROP COLUMN #{column(suite)}")
    Samen.Migration.__catalog_sync_down__(Names.resource_module(suite, :customer), only: [:account_org_id])
    :ok
  end

  defp prefix(suite), do: suite.__samen_suite__().prefixes.customer
  defp column(suite), do: prefix(suite) <> "_account_org_id"
  defp custom_fields?(ctx), do: q(ctx, "SELECT to_regclass(current_schema() || '.tnt_field') IS NOT NULL") == [[true]]

  # at once, on the migration's own connection and in its transaction
  defp q(ctx, sql, params \\ []), do: ctx.repo.query!(sql, params, timeout: :infinity, log: false).rows
end
