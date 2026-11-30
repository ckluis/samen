defmodule Samen.BreakGlass.Migration do
  @moduledoc """
  The break-glass kernel tables (T4.4), defined ONCE (ADR-055; they used to be copied into every host's migration).
  Both are token-only (operator ids, subject tokens, bounded metadata, never plaintext PII), backed by plain
  `Ecto.Schema`s consulted by the deny paths, and NOT catalogued.

    * `brl_reveal_ledger` - the durable, cross-path reveal ledger the breadth budget counts
      (`Samen.BreakGlass.Budget`): one row per (operator, subject, time); DISTINCT subjects in the window is the breadth.
    * `brc_break_glass_anchor` - which local break-glass entries were anchored into the central chain
      (`Samen.BreakGlass.Reconciliation`), keyed by the local entry's content hash (UNIQUE) so reconciliation is idempotent.

  `Samen.OperatorPlane.Migration.create_operator_suspension/0` holds the third break-glass table.
  """
  import Ecto.Migration

  @doc "Create both tables (inside a migration)."
  @spec up() :: :ok
  def up do
    create table(:brl_reveal_ledger, primary_key: false) do
      add(:brl_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:brl_operator_id, :string, null: false)
      add(:brl_subject_id, :string, null: false)
      add(:brl_break_glass, :boolean, null: false, default: false)
      add(:brl_revealed_at, :utc_datetime_usec, null: false)
    end

    # The breadth count query: DISTINCT subjects for an operator within a window.
    create(index(:brl_reveal_ledger, [:brl_operator_id, :brl_revealed_at]))

    create table(:brc_break_glass_anchor, primary_key: false) do
      add(:brc_id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      # The local entry's content hash: the idempotency key, so a re-run never double-anchors an entry.
      add(:brc_local_hash, :string, null: false)
      add(:brc_local_seq, :bigint, null: false)
      add(:brc_org_id, :string, null: false)
      add(:brc_subject_id, :string)
      add(:brc_actor_id, :string)
      add(:brc_correlation_id, :string)
      add(:brc_anchored_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:brc_break_glass_anchor, [:brc_local_hash]))
    :ok
  end

  @doc "Drop both tables."
  @spec down() :: :ok
  def down do
    drop(table(:brc_break_glass_anchor))
    drop(table(:brl_reveal_ledger))
    :ok
  end
end
