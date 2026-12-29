defmodule Samen.Billing.PlatformUsageMirror do
  @moduledoc """
  The metered usage of the operator's book (`Samen.Billing.Platform`), as `Samen.Billing.UsageReporter` reads and marks it:

      config :samen_core, :billing_usage_mirror, {Samen.Billing.PlatformUsageMirror, platform}

  Usage is reported for the customer of a subscription, and the provider bills the last total of its billing period. So a total is reported only when that is
  the whole of the usage, and otherwise it stays and is counted in the log with the reason:

    * no item of the subscription counts the metric (`subscription_items`, which `Samen.Billing.PlatformMirror` keeps from the provider's own answer);
    * its period is not the billing period of the subscription, the one that runs or the one before it. Make the totals with
      `Samen.Billing.UsageTally.rebuild/5` for `current_period_start` and `current_period_end`;
    * its period ended more than 34 days ago;
    * another subscription of the same customer counts the metric in that time: the provider counts for the customer, so one total would replace the other;
    * the customer has no reference at the provider yet.
  """

  @behaviour Samen.Billing.UsageMirror

  require Ash.Query
  require Logger

  alias Samen.Billing.Platform

  @page 200
  @reasons [
    metric: "no item of the subscription counts the metric",
    period: "the period is not the billing period of the subscription",
    late: "the period ended more than 34 days ago, which a provider does not take",
    shared: "another subscription of the customer counts the metric",
    customer: "the customer has no reference at the provider"
  ]

  @impl true
  def read_pending(platform, limit) when is_integer(limit) and limit > 0 do
    with {:ok, operator} <- Platform.operator_org_id(platform), do: collect(platform, operator, limit, nil, [], %{})
  end

  # Page by page, so totals that are not reported do not stand in front of the others.
  defp collect(platform, operator, limit, after_row, found, left) do
    with {:ok, rows} <- pending(platform, operator, after_row), {:ok, siblings} <- siblings(platform, operator, rows) do
      {go, stay} = rows |> Enum.map(&{&1, stays(&1, Map.get(siblings, &1.subscription.customer_id, []))}) |> Enum.split_with(&(elem(&1, 1) == nil))
      found = found ++ Enum.map(go, &record(elem(&1, 0)))
      left = Enum.reduce(stay, left, fn {_row, reason}, left -> Map.update(left, reason, 1, &(&1 + 1)) end)

      if length(rows) < @page or length(found) >= limit do
        for {reason, count} <- left, do: Logger.warning("[samen.billing] #{count} usage total(s) are not reported: #{@reasons[reason]}")
        {:ok, Enum.take(found, limit)}
      else
        collect(platform, operator, limit, List.last(rows), found, left)
      end
    end
  end

  defp stays(%{subscription: subscription} = row, siblings) do
    cond do
      not counts?(subscription, row.metric) -> :metric
      not billed?(row, subscription) -> :period
      DateTime.diff(DateTime.utc_now(), row.period_end, :day) >= 34 -> :late
      Enum.any?(siblings, &(&1.id != subscription.id and counts?(&1, row.metric) and meets?(&1, row))) -> :shared
      subscription.customer.provider_customer_ref in [nil, ""] -> :customer
      true -> nil
    end
  end

  defp counts?(%{subscription_items: %{} = items}, metric), do: Enum.any?(items, fn {_ref, item} -> is_map(item) and item["metric"] == to_string(metric) end)
  defp counts?(_subscription, _metric), do: false

  # The period that runs, or the one before it, which ends where that begins and is as long but for the length of a month.
  defp billed?(%{period_start: %DateTime{} = from, period_end: %DateTime{} = to}, %{current_period_start: %DateTime{} = starts, current_period_end: %DateTime{} = ends}) do
    (same?(from, starts) and same?(to, ends)) or (same?(to, starts) and abs(DateTime.diff(to, from, :day) - DateTime.diff(ends, starts, :day)) <= 3)
  end

  defp billed?(_row, _subscription), do: false

  defp same?(a, b), do: DateTime.compare(a, b) == :eq

  defp meets?(other, row), do: DateTime.compare(other.inserted_at, row.period_end) == :lt and (other.status != :cancelled or later?(ended(other), row.period_start))
  defp ended(subscription), do: subscription.cancelled_at || subscription.current_period_end
  defp later?(nil, _at), do: true
  defp later?(ended, at), do: DateTime.compare(ended, at) == :gt

  # every subscription of the customers of a page
  defp siblings(platform, operator, rows) do
    customers = rows |> Enum.map(& &1.subscription.customer_id) |> Enum.uniq()

    platform
    |> Platform.resource(Subscription)
    |> Ash.Query.filter(org_id == ^operator and customer_id in ^customers)
    |> Ash.Query.ensure_selected([:inserted_at])
    # authz-scope: the operator's own subscriptions of the customers it reports for
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, found} -> {:ok, Enum.group_by(found, & &1.customer_id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pending(platform, operator, after_row) do
    platform
    |> Platform.resource(Usage)
    |> Ash.Query.filter(org_id == ^operator and quantity > reported_quantity)
    |> later(after_row)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.limit(@page)
    |> Ash.Query.ensure_selected([:inserted_at, :updated_at])
    |> Ash.Query.load(subscription: :customer)
    # authz-scope: the operator's own totals; the reporter is a job without a person
    |> Ash.read(authorize?: false)
  end

  defp later(query, nil), do: query
  defp later(query, %{inserted_at: at, id: id}), do: Ash.Query.filter(query, inserted_at > ^at or (inserted_at == ^at and id > ^id))

  defp record(row) do
    row
    |> Map.take([:id, :metric, :quantity, :reported_quantity, :period_start, :period_end, :subscription_id])
    # the row is written when its total is counted, and when a smaller one was marked
    |> Map.merge(%{counted_at: row.updated_at, closed_at: row.subscription.cancelled_at, customer_ref: row.subscription.customer.provider_customer_ref})
  end

  @impl true
  def mark_reported(platform, marks, %DateTime{} = reported_at) when is_list(marks) do
    with {:ok, operator} <- Platform.operator_org_id(platform) do
      platform.repo.transaction(fn ->
        rows = locked(platform, operator, Enum.map(marks, &elem(&1, 0)))

        Enum.each(marks, fn {id, to} ->
          with %{} = row <- rows[id], {:error, reason} <- mark(row, to, reported_at), do: platform.repo.rollback(reason)
        end)

        map_size(rows)
      end)
    end
  end

  # What was sent never moves the mark back.
  defp mark(row, to, reported_at) do
    row |> Ash.Changeset.for_update(:mark_reported, %{reported_quantity: max(row.reported_quantity, to), reported_at: reported_at}, authorize?: false) |> Ash.update()
  end

  defp locked(platform, operator, ids) do
    platform
    |> Platform.resource(Usage)
    |> Ash.Query.filter(org_id == ^operator and id in ^ids)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock("FOR UPDATE")
    # authz-scope: the operator's own totals that were just reported
    |> Ash.read!(authorize?: false)
    |> Map.new(&{&1.id, &1})
  end
end
