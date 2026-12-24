defmodule PawChart.Repo.Migrations.IdentityColumnsAsTheResourceSays do
  @moduledoc """
  The Identity tables of the operator mount (`20260807120000_mount_operator_scopes.exs`) were created without the NOT NULLs and the
  defaults that the resources declare, and that the same tables have in every generated app. The framework's Identity takes over
  tables of its own definition only (`Samen.Schema.V03`, ADR-058), so this migration brings the columns to it.

  Its timestamp is before `20261225100000_samen_schema_v3.exs` on purpose: on a new database, version 3 moves Identity there already. On
  a database that has run that one, Ecto runs this migration first and then `20261225110000_identity_suite.exs`.

  `Samen.Migration.ExpandContract.set_not_null/4` refuses new NULLs first, counts the old ones, validates, and sets the NOT NULL
  outside the DDL transaction under `lock_timeout`. There is no backfill: the resources never wrote a NULL here, and a session, a key
  or a role with one has no value anybody could choose for it. A NULL stops the migration, naming the column and the count.

  Reversible: `down` drops the NOT NULLs and the defaults. Declared `phase: :expand` for the same reason as
  `20261117100000_operator_sort_columns_not_null.exs`.
  """
  use Samen.Migration, phase: :expand
  @disable_ddl_transaction true

  @defaults [
    {"poo_org", "poo_plan", "'free'"},
    {"pou_user", "pou_status", "'active'"},
    {"pom_membership", "pom_role", "'member'"},
    {"pom_membership", "pom_status", "'active'"},
    {"por_role", "por_enabled", "true"},
    {"pok_api_key", "pok_plane", "'tenant'"},
    {"pok_api_key", "pok_scopes", "'{}'::jsonb"},
    {"pon_invitation", "pon_role", "'member'"},
    {"pon_invitation", "pon_status", "'pending'"},
    {"pol_login_failure", "pol_failure_count", "1"}
  ]

  @not_null [
    {"poo_org", ~w(poo_name)},
    {"por_role", ~w(por_name por_rank)},
    {"pok_api_key", ~w(pok_token_digest pok_plane)},
    {"poc_credential", ~w(poc_email_bidx)},
    {"pot_auth_token", ~w(pot_token_digest pot_context pot_expires_at)},
    {"pos_session", ~w(pos_token_digest pos_expires_at)},
    {"poi_user_identity", ~w(poi_provider poi_provider_uid poi_linked_at)},
    {"pol_login_failure", ~w(pol_key_kind pol_key_value pol_failure_count pol_window_started_at pol_last_failed_at)}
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
