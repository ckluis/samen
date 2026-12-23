defmodule Samen.WebTest.Repo.Migrations.AddApprovals do
  @moduledoc "`wav_approval`: the approvals engine's table for the reveal-decision and agent-decision tests (`Samen.WebTest.Approvals.Approval`); the shape of the generated app's migration."
  use Samen.Migration

  @resources [Samen.WebTest.Approvals.Approval]

  def up do
    create table(:wav_approval, primary_key: false) do
      # NULL = plane-global governance approval (reveal); non-NULL = tenant-plane (§4.1).
      add(:wav_org_id, :uuid)
      add(:wav_kind, :text, null: false)
      add(:wav_subject_ref, :text, null: false)
      add(:wav_requested_by, :text, null: false)
      add(:wav_decided_by, :text)
      add(:wav_reason, :text)
      add(:wav_deadline_at, :utc_datetime_usec)
      add(:wav_requested_at, :utc_datetime_usec)
      add(:wav_decided_at, :utc_datetime_usec)
      add(:wav_state, :text, null: false, default: "pending")
      add(:wav_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:wav_inserted_at, :utc_datetime, null: false)
      add(:wav_updated_at, :utc_datetime, null: false)
    end

    # Distinct-party DB CHECK — the rvg_distinct_party twin (§4.2 layer 2), carrying the
    # T34-F1 tightening: a DECIDED row (approved | rejected) MUST carry a non-NULL approver.
    create(
      constraint(:wav_approval, :wav_distinct_party,
        check: """
        (wav_decided_by IS NULL OR wav_decided_by <> wav_requested_by)
        AND (wav_state NOT IN ('approved', 'rejected') OR wav_decided_by IS NOT NULL)
        """
      )
    )

    create(
      unique_index(:wav_approval, [:wav_org_id, :wav_kind, :wav_subject_ref],
        where: "wav_state = 'pending' AND wav_org_id IS NOT NULL",
        name: "wav_approval_pending_tenant_idx"
      )
    )

    create(
      unique_index(:wav_approval, [:wav_kind, :wav_subject_ref],
        where: "wav_state = 'pending' AND wav_org_id IS NULL",
        name: "wav_approval_pending_global_idx"
      )
    )

    create(index(:wav_approval, [:wav_org_id], name: "wav_approval_org_idx"))

    # ARCH-4: the tenant keyset index (org_id, <keyset sort>, id) on every org-scoped table above.
    create_org_keyset_indexes(@resources)
    catalog_sync(@resources)
  end

  def down do
    catalog_sync_down(@resources)
    drop_org_keyset_indexes(@resources)

    drop(index(:wav_approval, [:wav_org_id], name: "wav_approval_org_idx"))

    drop(
      unique_index(:wav_approval, [:wav_kind, :wav_subject_ref],
        name: "wav_approval_pending_global_idx"
      )
    )

    drop(
      unique_index(:wav_approval, [:wav_org_id, :wav_kind, :wav_subject_ref],
        name: "wav_approval_pending_tenant_idx"
      )
    )

    drop(constraint(:wav_approval, :wav_distinct_party))
    drop(table(:wav_approval))
  end
end
