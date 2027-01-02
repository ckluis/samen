defmodule Samen.AuditChain.Events do
  @moduledoc """
  The names of what samen writes to an organization's audit trail and to the record of protected access. A report, an alert or an export of
  your own can go by them: within 1.x a name stays and keeps its meaning, and new ones may come (`docs/compatibility.md`).

  An entry of the audit trail has its name in `event_type`. Where that is `"system"`, the first word of `detail` says what happened; for an
  event of an account that is `identity.` and the name here, such as `identity.auth.login`. Everything else in `detail` is for a reader and may change.
  """

  # one list for each place that writes them
  @access [
    "approval_approved",
    "approval_cancelled",
    "approval_rejected",
    "approval_requested",
    "approval_self_decide_refused",
    "break_glass",
    "calendar_export",
    "csv_export",
    "dsar_export",
    "erasure",
    "erasure_refused",
    "erasure_requested",
    "file_download",
    "grant_lifecycle",
    "impersonation",
    "impersonation_write",
    "operator_suspension",
    "policy_denial",
    "replay.viewed",
    "system"
  ]

  @records ["billing_manual_entry", "billing_platform_row", "record_archived", "record_restored"]

  @accounts [
    "auth.account_connected",
    "auth.account_created",
    "auth.account_deleted",
    "auth.account_note_added",
    "auth.account_opened",
    "auth.account_plan_change_asked",
    "auth.account_plan_change_done",
    "auth.account_plan_change_refused",
    "auth.account_plan_change_unknown",
    "auth.account_plan_named",
    "auth.account_refund_asked",
    "auth.account_refund_done",
    "auth.account_refund_pending",
    "auth.account_refund_refused",
    "auth.account_refund_unknown",
    "auth.account_resumed",
    "auth.account_suspended",
    "auth.address_proof_retired",
    "auth.email_change_requested",
    "auth.email_changed",
    "auth.email_verified",
    "auth.feedback_status",
    "auth.invite_accepted",
    "auth.invite_revoked",
    "auth.invite_send_failed",
    "auth.invite_sent",
    "auth.login",
    "auth.login_failed",
    "auth.logout",
    "auth.member_added",
    "auth.member_left",
    "auth.member_removed",
    "auth.membership_deleted",
    "auth.membership_status",
    "auth.password_change_failed",
    "auth.password_changed",
    "auth.password_reset",
    "auth.password_reset_requested",
    "auth.recovery_code_used",
    "auth.recovery_codes_regenerated",
    "auth.session_revoked",
    "auth.sessions_revoked_all",
    "auth.signup",
    "auth.sso_linked",
    "auth.totp_disabled",
    "auth.totp_enrolled",
    "auth.two_factor_change_failed"
  ]

  # `event` of the record of protected access (`Samen.Reveal.Grants`) and of the key store
  @protected [
    "denied",
    "erased",
    "erasures_reapplied",
    "expired",
    "granted",
    "key_import_closed",
    "key_store_bound",
    "keys_exported",
    "keys_imported",
    "keys_recorded_lost",
    "keys_reshredded",
    "master_key_copy_destroyed",
    "master_key_copy_shown",
    "master_key_retired",
    "master_key_rotated",
    "operator_suspended",
    "operator_unsuspended",
    "requested",
    "revoked"
  ]

  @doc "Every name, sorted."
  @spec all() :: [String.t()]
  def all, do: Enum.sort(@access ++ @records ++ @accounts ++ @protected)
end
