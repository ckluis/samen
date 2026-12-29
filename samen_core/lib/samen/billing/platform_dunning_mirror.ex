defmodule Samen.Billing.PlatformDunningMirror do
  @moduledoc """
  The dunning cases of the operator's book (`Samen.Billing.Platform`): one row of `DunningCase` per invoice of the provider that could not be collected.
  It takes the same plain data as `Samen.Billing.PlatformMirror`:

      config :samen_core, :billing_dunning_mirror, {Samen.Billing.PlatformDunningMirror, platform}

  The provider's schedule is kept as it was told: how often it tried and when it tries again. Until when the subscription keeps its features is what
  `Samen.Billing.Dunning` says. A case stays when it closes, with the status `:recovered`, `:void` or `:uncollectible`.

  `Samen.Billing.Dunning` asks for the last event first and leaves out one it has seen and one that is older. The write asks again under a lock for the
  invoice, so of two events at once the older one changes nothing.
  """

  @behaviour Samen.Billing.DunningMirror

  require Ash.Query

  alias Samen.Billing.Platform

  @kept [:provider_subscription_id, :status, :attempt_count, :next_payment_attempt, :grace_until]
  @names %{provider_subscription_id: :provider_subscription_ref}

  @impl true
  def read_state(platform, invoice) do
    with {:ok, operator} <- Platform.operator_org_id(platform), {:ok, row} <- find(platform, operator, invoice), do: {:ok, state(row)}
  end

  defp state(nil), do: %{exists: false, status: nil, provider_subscription_id: nil, last_event_id: nil, watermark: nil}

  defp state(row),
    do: %{exists: true, status: row.status, provider_subscription_id: row.provider_subscription_ref, last_event_id: row.last_event_ref, watermark: row.last_event_at, grace_until: row.grace_until}

  @impl true
  def holding(platform, subscription) do
    with {:ok, operator} <- Platform.operator_org_id(platform),
         {:ok, rows} <-
           platform
           |> Platform.resource(DunningCase)
           |> Ash.Query.filter(org_id == ^operator and provider_subscription_ref == ^subscription and status in [:open, :uncollectible] and not is_nil(grace_until))
           |> Ash.Query.sort(inserted_at: :asc, id: :asc)
           # authz-scope: the operator's own cases for one subscription of its provider
           |> Ash.read(authorize?: false) do
      {:ok, Enum.map(rows, &%{provider_invoice_id: &1.provider_invoice_ref, status: &1.status, grace_until: &1.grace_until, watermark: &1.last_event_at})}
    end
  end

  @impl true
  def write_case(platform, %{provider_invoice_id: invoice} = attrs) do
    with {:ok, operator} <- Platform.operator_org_id(platform) do
      platform.repo.transaction(fn ->
        platform.repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["samen.billing.dunning:" <> invoice])

        with {:ok, row} <- find(platform, operator, invoice), {:ok, row} <- write(platform, operator, row, attrs) do
          %{provider_invoice_id: invoice, status: row.status}
        else
          {:error, reason} -> platform.repo.rollback(reason)
        end
      end)
    end
  end

  defp write(platform, operator, nil, attrs) do
    platform
    |> Platform.resource(DunningCase)
    |> Ash.Changeset.for_create(:mirror, Map.merge(columns(attrs), %{org_id: operator, provider_invoice_ref: attrs.provider_invoice_id}), authorize?: false)
    |> Ash.create()
  end

  defp write(_platform, _operator, row, attrs) do
    if older?(attrs[:occurred_at], row.last_event_at),
      do: {:ok, row},
      else: row |> Ash.Changeset.for_update(:follow, columns(attrs), authorize?: false) |> Ash.update()
  end

  defp older?(%DateTime{} = at, %DateTime{} = last), do: DateTime.compare(at, last) == :lt
  defp older?(_at, _last), do: false

  # Only what the event says: a recovery names no schedule, and the last one stays to be read.
  defp columns(attrs) do
    attrs
    |> Map.take(@kept)
    |> Map.new(fn {name, value} -> {Map.get(@names, name, name), value} end)
    |> Map.merge(for {from, to} <- [occurred_at: :last_event_at, last_event_id: :last_event_ref], value = attrs[from], into: %{}, do: {to, value})
  end

  defp find(platform, operator, invoice) do
    platform
    |> Platform.resource(DunningCase)
    |> Ash.Query.filter(org_id == ^operator and provider_invoice_ref == ^invoice)
    |> Ash.Query.ensure_selected([:org_id])
    # authz-scope: the operator's own case for one invoice of its provider
    |> Ash.read_one(authorize?: false)
  end
end
