defmodule Driftwood.Analytics.NonPiiSetup do
  @moduledoc """
  Runtime registration of the deliberate non-PII columns on Driftwood's `fae`
  product-event ledger — the vertical mirror of `Demo.Analytics.NonPiiSetup`
  (WS-B G12; ADR-021). The CLEARANCE (this registration) attests the capture-time
  PII refusal; the GUARANTEE (`Samen.Analytics.track/1`) enforces it — a PII value
  cannot reach these columns, so the clearance records a structural fact.
  """

  @non_pii_columns [
    {"fae_product_event", "fae_props",
     "Bounded product-event props map — keys are catalog-schema-validated and values are " <>
       "PII-refused at capture by Samen.Analytics.track/1 (ADR-021 §4). No PII value can " <>
       "reach this column; the clearance records the by-construction guarantee. WS-B B9/AC-X1."},
    {"fae_product_event", "fae_actor_ref",
     "Per-subject HMAC pseudonym (WideEvent.for_subject/2) — a one-way handle keyed on the " <>
       "subject's own KMS DEK, not a raw user id and not PII. Unlinkable post-shred. WS-B B9/AC-X1."},
    {"fae_product_event", "fae_entity_ref",
     "Opaque bounded id/token of the entity the event is about — a system reference, not " <>
       "subject identity data (PII-shaped values refused at capture). WS-B B9/AC-X1."}
  ]

  @doc "Register the Analytics scope non-PII columns. Idempotent; returns `:ok` or `{:error, reason}`."
  def register_all(opts \\ []) do
    repo_opts = if repo = Keyword.get(opts, :repo), do: %{repo: repo}, else: %{}

    # A registration that fails leaves a plaintext column OUT of the erasure redaction carve-out, so it is an
    # error the caller sees (it used to be `{:error, _} -> :ok`), like `Driftwood.NonPiiSetup.register_all/0`.
    Enum.reduce_while(@non_pii_columns, :ok, fn {table, column, reason}, _acc ->
      case Samen.NonPii.register(
             Map.merge(repo_opts, %{
               table_name: table,
               column_name: column,
               cleared_by: "WS-B-B9-scope-author",
               reviewed_by: "WS-B-B9-gate-reviewer",
               reason: reason,
               subject_column: "fae_org_id",
               redaction: "[REDACTED]"
             })
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, failure} -> {:halt, {:error, failure}}
      end
    end)
  end
end
