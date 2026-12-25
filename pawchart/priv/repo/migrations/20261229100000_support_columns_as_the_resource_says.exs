defmodule PawChart.Repo.Migrations.SupportColumnsAsTheResourceSays do
  @moduledoc """
  The Support tables of the operator mount (`20260807120000_mount_operator_scopes.exs`) were created without some of the NOT NULLs and
  the defaults that the resources declare, and that the tables of `PawChart.Support` have. Version 5 of the framework's schema moves the
  rows of the one set into the other, and does that between tables of the same definition only (`Samen.Schema.V05`, ADR-058), so this
  migration brings the columns to it. It is before `20261229110000_support_suite.exs` for that reason.

  As in `20261228100000_billing_columns_as_the_resource_says.exs`, there is no backfill: the resources never wrote a NULL here. A NULL stops
  the migration, naming the column and the count. Reversible: `down` drops the NOT NULLs and the defaults.
  """
  use Samen.Migration, phase: :expand
  @disable_ddl_transaction true

  @defaults [
    {"pql_sla", "pql_first_response_minutes", "60"},
    {"pql_sla", "pql_resolve_minutes", "480"},
    {"pql_sla", "pql_priority", "'normal'"},
    {"pql_sla", "pql_enabled", "true"},
    {"pqk_ticket", "pqk_status", "'open'"},
    {"pqk_ticket", "pqk_priority", "'normal'"},
    {"pqk_ticket", "pqk_custom", "'{}'::jsonb"},
    {"pqc_conversation", "pqc_channel", "'email'"},
    {"pqc_conversation", "pqc_status", "'open'"},
    {"pqg_agent", "pqg_status", "'active'"},
    {"pqg_agent", "pqg_role", "'agent'"},
    {"pqg_agent", "pqg_custom", "'{}'::jsonb"},
    {"pqm_message", "pqm_sender_type", "'customer'"},
    {"pqm_message", "pqm_message_type", "'reply'"},
    {"pqm_message", "pqm_attachments", "ARRAY[]::text[]"},
    {"pqm_message", "pqm_created_via", "'web'"},
    {"pqn_macro", "pqn_tags", "ARRAY[]::text[]"},
    {"pqn_macro", "pqn_enabled", "true"},
    {"pqs_csat", "pqs_channel", "'email'"}
  ]

  @not_null [
    {"pql_sla", ~w(pql_name)},
    {"pqn_macro", ~w(pqn_name)},
    {"pqs_csat", ~w(pqs_score)},
    {"pqo_csat_survey_token", ~w(pqo_token_digest pqo_expires_at)}
  ]

  def up do
    for {table, column, default} <- @defaults, do: alter!(table, column, "SET DEFAULT #{default}")
    for {table, columns} <- @not_null, column <- columns, do: set_not_null(repo(), table, column)
  end

  def down do
    for {table, columns} <- @not_null, column <- columns, do: drop_not_null(repo(), table, column)
    for {table, column, _default} <- @defaults, do: alter!(table, column, "DROP DEFAULT")
  end

  defp alter!(table, column, change), do: repo().query!("ALTER TABLE #{table} ALTER COLUMN #{column} #{change}")
end
