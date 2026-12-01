defmodule Samen.Impersonation.Migration do
  @moduledoc """
  The masked-impersonation session table `imp_impersonation_session` (T4.1/T150), defined ONCE (ADR-055; it used to be
  copied into every host's migration). An operator opens a short-TTL, single-org session with a REQUIRED reason; the
  runtime denies once `now() > imp_expires_at` (checked per request) or when `imp_closed_at` is set. Token-only, not
  catalogued; backs `Samen.Impersonation.Schema`.
  """
  import Ecto.Migration

  @doc "Create the table (inside a migration)."
  @spec up() :: :ok
  def up do
    create table(:imp_impersonation_session, primary_key: false) do
      add(:imp_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      # The operator-plane actor who opened the session (bounded id, never PII).
      add(:imp_operator_id, :string, null: false)
      # The ONE target tenant org the session is scoped to.
      add(:imp_org_id, :uuid, null: false)
      # Reason-for-access: REQUIRED, NOT NULL backstops `Sessions.open/1`.
      add(:imp_reason, :text, null: false)
      add(:imp_expires_at, :utc_datetime_usec, null: false)
      add(:imp_closed_at, :utc_datetime_usec)
      # "manual" | "expired": a bounded token, never subject content.
      add(:imp_close_cause, :text)
      timestamps(type: :utc_datetime_usec, inserted_at: :imp_inserted_at, updated_at: :imp_updated_at)
    end

    create(index(:imp_impersonation_session, [:imp_org_id]))
    create(index(:imp_impersonation_session, [:imp_operator_id]))
    create(index(:imp_impersonation_session, [:imp_expires_at]))
    :ok
  end

  @doc "Drop the table."
  @spec down() :: :ok
  def down do
    drop(table(:imp_impersonation_session))
    :ok
  end
end
