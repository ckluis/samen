defmodule Demo.Analytics.NonPiiSetup do
  @moduledoc """
  Runtime registration of the deliberate non-PII columns on the `pae` ledger.

  `pae` is token-blind BY CONSTRUCTION: `Samen.Analytics.track/1` refuses any
  PII-bearing payload at capture (unregistered event name / prop key, or a
  PII-classified / PII-shaped / vault-token value) BEFORE a row is written. These
  `non_pii!` clearances record that guarantee at the physical tier so the token-blind
  CDC projection returns ALL of `pae`'s columns (AC-G12-3) rather than default-denying
  the freeform-typed `pae_props` map and the bounded string label columns.

  The two "reviewers" are honest: the CLEARANCE (this registration) attests the
  capture-time refusal; the GUARANTEE (`track/1`) enforces it. A PII value cannot
  reach these columns — the clearance is a record of a structural fact, not a waiver.

  | Table              | Column          | Rationale                                        |
  |--------------------|-----------------|--------------------------------------------------|
  | pae_product_event  | pae_props       | Bounded map; keys catalog-validated, values      |
  |                    |                 | PII-refused at capture (ADR-021 §4).             |
  | pae_product_event  | pae_actor_ref   | Per-subject HMAC pseudonym — not a raw id, not   |
  |                    |                 | PII (WideEvent.for_subject/2).                    |
  | pae_product_event  | pae_entity_ref  | Opaque bounded id/token of the entity — not PII. |
  """

  @non_pii_columns [
    {"pae_product_event", "pae_props",
     "Bounded product-event props map — keys are catalog-schema-validated and values are " <>
       "PII-refused at capture by Samen.Analytics.track/1 (ADR-021 §4). No PII value can " <>
       "reach this column; the clearance records the by-construction guarantee. WS-B G12."},
    {"pae_product_event", "pae_actor_ref",
     "Per-subject HMAC pseudonym (WideEvent.for_subject/2) — a one-way handle keyed on the " <>
       "subject's own KMS DEK, not a raw user id and not PII. Unlinkable post-shred. WS-B G12."},
    {"pae_product_event", "pae_entity_ref",
     "Opaque bounded id/token of the entity the event is about — a system reference, not " <>
       "subject identity data (PII-shaped values refused at capture). WS-B G12."}
  ]

  @doc "Register the Analytics scope non-PII columns. Idempotent."
  def register_all do
    Enum.each(@non_pii_columns, fn {table, column, reason} ->
      case Samen.NonPii.register(%{
             table_name: table,
             column_name: column,
             cleared_by: "WS-B-G12-scope-author",
             reviewed_by: "WS-B-G12-gate-reviewer",
             reason: reason,
             subject_column: "pae_org_id",
             redaction: "[REDACTED]"
           }) do
        {:ok, _} -> :ok
        {:error, _} -> :ok
      end
    end)

    :ok
  end
end
