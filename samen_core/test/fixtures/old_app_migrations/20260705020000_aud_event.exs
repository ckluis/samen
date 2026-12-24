defmodule Driftwood.Repo.Migrations.AudEvent do
  @moduledoc "T2.2: the aud_event append-only event/audit tier."
  use Ecto.Migration

  # The Postgres role the app CONNECTS as — the REVOKE UPDATE/DELETE target that makes
  # aud_event append-only for the app (a superuser/owner bypasses it, by design). Resolved at
  # MIGRATION TIME (ADR-045 §4.2, O4) — NEVER a hardcoded developer laptop role, which would
  # ship a `REVOKE ... FROM <someone's-laptop-role>` into every adopter's prod migration:
  #   1. the explicit `:aud_event_app_role` knob (what a real prod deploy sets — see the deploy
  #      runbook's Operator TODO), else
  #   2. the repo's CONFIGURED `:username` (the role this app actually connects as in dev/CI),
  #      else
  #   3. RAISE a named error — refusing to guess a role, since a REVOKE against the WRONG role
  #      silently leaves aud_event mutable for the real app role (an audit-integrity gap).
  defp app_role do
    case Application.get_env(:samen_core, :aud_event_app_role) do
      role when is_binary(role) and role != "" ->
        role

      _ ->
        repo_username =
          :samen_core
          |> Application.get_env(Driftwood.Repo, [])
          |> Keyword.get(:username)

        case repo_username do
          role when is_binary(role) and role != "" ->
            role

          _ ->
            raise """
            #{inspect(__MODULE__)}: cannot determine the Postgres app role for the aud_event
            REVOKE UPDATE, DELETE grant.

            Set it explicitly (the deploy runbook's `aud_event_app_role` step):

                config :samen_core, :aud_event_app_role, "your_app_db_role"

            It could not be derived from the repo's configured :username either. Refusing to
            emit an arbitrary role — a REVOKE against the wrong role would silently leave
            aud_event mutable for the real app role (an audit-integrity gap).
            """
        end
    end
  end

  @resource "Samen.AuditEvent"
  @table "aud_event"
  @fields [
    {"aud_id", "id", "UUID"},
    {"aud_event_type", "event_type", "String"},
    {"aud_subject_id", "subject_id", "String"},
    {"aud_actor_id", "actor_id", "String"},
    {"aud_correlation_id", "correlation_id", "UUID"},
    {"aud_detail", "detail", "String"},
    {"aud_occurred_at", "occurred_at", "UTCDatetime"}
  ]

  def up do
    execute """
    CREATE TABLE aud_event (
      aud_id             UUID        NOT NULL DEFAULT gen_random_uuid(),
      aud_event_type     TEXT        NOT NULL,
      aud_subject_id     TEXT,
      aud_actor_id       TEXT,
      aud_correlation_id UUID,
      aud_detail         TEXT,
      aud_occurred_at    TIMESTAMPTZ NOT NULL,
      PRIMARY KEY (aud_id, aud_occurred_at)
    ) PARTITION BY RANGE (aud_occurred_at)
    """,
    "DROP TABLE IF EXISTS aud_event"

    execute """
    CREATE TABLE IF NOT EXISTS aud_event_y2026m07
    PARTITION OF aud_event
    FOR VALUES FROM ('2026-07-01 00:00:00+00') TO ('2026-08-01 00:00:00+00')
    """,
    "DROP TABLE IF EXISTS aud_event_y2026m07"

    execute """
    CREATE INDEX aud_event_brin_occurred_at
    ON aud_event USING BRIN (aud_occurred_at)
    """,
    "DROP INDEX IF EXISTS aud_event_brin_occurred_at"

    execute """
    CREATE OR REPLACE FUNCTION aud_event_enforce_append_only()
    RETURNS TRIGGER LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'aud_event is append-only: UPDATE and DELETE are not permitted. '
        'Event id: %, type: %',
        COALESCE(OLD.aud_id::text, '?'),
        COALESCE(OLD.aud_event_type, '?');
    END;
    $$
    """,
    "DROP FUNCTION IF EXISTS aud_event_enforce_append_only()"

    execute """
    CREATE TRIGGER aud_event_append_only_tg
    BEFORE UPDATE OR DELETE ON aud_event
    FOR EACH ROW EXECUTE FUNCTION aud_event_enforce_append_only()
    """,
    "DROP TRIGGER IF EXISTS aud_event_append_only_tg ON aud_event"

    execute """
    REVOKE UPDATE, DELETE ON aud_event FROM #{app_role()}
    """,
    """
    GRANT UPDATE, DELETE ON aud_event TO #{app_role()}
    """

    execute """
    INSERT INTO tam_table (tam_table_name, tam_resource)
    VALUES ('#{@table}', '#{@resource}')
    ON CONFLICT (tam_table_name) DO NOTHING
    """,
    """
    DELETE FROM tam_table WHERE tam_table_name = '#{@table}'
    """

    for {col, logical, type} <- @fields do
      execute """
      INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type)
      VALUES ('#{@table}', '#{col}', '#{logical}', '#{type}')
      ON CONFLICT (fld_table_name, fld_column_name) DO NOTHING
      """,
      """
      DELETE FROM fld_field
      WHERE fld_table_name = '#{@table}' AND fld_column_name = '#{col}'
      """
    end
  end

  def down do
    for {col, _logical, _type} <- Enum.reverse(@fields) do
      execute """
      DELETE FROM fld_field
      WHERE fld_table_name = '#{@table}' AND fld_column_name = '#{col}'
      """
    end

    execute "DELETE FROM tam_table WHERE tam_table_name = '#{@table}'"

    execute "GRANT UPDATE, DELETE ON aud_event TO #{app_role()}"
    execute "DROP TRIGGER IF EXISTS aud_event_append_only_tg ON aud_event"
    execute "DROP FUNCTION IF EXISTS aud_event_enforce_append_only()"
    execute "DROP INDEX IF EXISTS aud_event_brin_occurred_at"
    execute "DROP TABLE IF EXISTS aud_event_y2026m07"
    execute "DROP TABLE IF EXISTS aud_event"
  end
end
