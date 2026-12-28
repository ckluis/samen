defmodule Samen.Sequences.ReceiptLookup do
  @moduledoc """
  The `Samen.Delivery.Deliverability` `:receipt_lookup` for the emails to contacts, as `Samen.Delivery.MarketingReceiptLookup` is for
  campaigns: a bounce or a complaint about one of them puts the contact on the suppression list every email reads
  (`Samen.Delivery.Suppression`).

  The recipient is the contact the email's row names (`person_id`). An email of an enrollment names none; there it is the enrollment's.

  ## Usage

      config :samen_core, Samen.Delivery.Deliverability,
        receipt_lookup: Samen.Sequences.ReceiptLookup.build(MyApp.Outreach.StepSend, MyApp.Outreach.Enrollment)

  A host running BOTH Marketing and Outreach composes its own combinator
  (`Samen.Delivery.Deliverability` accepts any arity-1 function):

      receipt_lookup: fn pmi ->
        case Samen.Delivery.MarketingReceiptLookup.build(Send).(pmi) do
          :not_found -> Samen.Sequences.ReceiptLookup.build(StepSend, Enrollment).(pmi)
          found -> found
        end
      end

  ## Org-pinned by construction

  The returned receipt's `org_id`/`subscriber_id` come from the MATCHED
  `StepSend`/`Enrollment` rows themselves (never from the webhook payload) —
  `Samen.Delivery.Suppression.suppress/2` then writes `{org_id, subscriber_id}`
  exactly as resolved here, so the resulting suppression row is scoped to the
  SAME org the bounced step actually belongs to. A DIFFERENT org's enrollment
  of the identically-shaped `person_id` is untouched (the `dlv_suppression`
  table's own compound key, `Samen.Delivery.Chokepoint.suppressed?/2`'s
  existing org-pinned check — nothing new to pin here beyond that established
  contract).
  """

  require Ash.Query

  @doc """
  Build a receipt-lookup function backed by `step_send_module` and, for the emails of enrollments, `enrollment_module`.
  """
  @spec build(module(), module()) :: (String.t() -> {:ok, map()} | :not_found | {:error, :unavailable})
  def build(step_send_module, enrollment_module)
      when is_atom(step_send_module) and is_atom(enrollment_module) do
    fn provider_message_id -> lookup(step_send_module, enrollment_module, provider_message_id) end
  end

  defp lookup(_step_send_module, _enrollment_module, nil), do: :not_found

  defp lookup(step_send_module, enrollment_module, provider_message_id) do
    with {:ok, send_row} <- fetch_send(step_send_module, provider_message_id),
         {:ok, person_id} <- recipient(enrollment_module, send_row) do
      {:ok, %{send_id: send_row.id, org_id: send_row.org_id, subscriber_id: person_id}}
    else
      # a send or an enrollment that is genuinely absent is an unmatched event
      {:error, :not_found} ->
        :not_found

      # Any other failure is a READ that failed, not "no such send": the bounce would match nothing and the recipient
      # would keep getting emails. Reported, and its own answer (Deliverability retries it, then the DLQ).
      {:error, reason} ->
        Samen.Observability.Failure.report(:sequence_receipt_lookup, nil, reason)
        {:error, :unavailable}
    end
  rescue
    # A host whose StepSend schema doesn't (yet) carry provider_message_id raises here: a miswired lookup, not an
    # unmatched event — reported and unavailable, never a crash of the webhook worker.
    e ->
      Samen.Observability.Failure.report(:sequence_receipt_lookup, nil, e)
      {:error, :unavailable}
  end

  defp recipient(_enrollment_module, %{person_id: person_id}) when not is_nil(person_id), do: {:ok, person_id}

  defp recipient(enrollment_module, %{enrollment_id: id, org_id: org_id}) do
    enrollment_module
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    # authz-scope: webhook-ingest receipt lookup; the enrollment of the matched send row, in that row's organization
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, enrollment} -> {:ok, enrollment.person_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_send(step_send_module, provider_message_id) do
    step_send_module
    |> Ash.Query.filter(provider_message_id == ^provider_message_id)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.Query.limit(1)
    # authz-scope: webhook-ingest receipt lookup keyed on the unique provider_message_id
    # (<=1 row); org_id is read FROM the matched send row, never from the request
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end
end
