defmodule Samen.Web.Billing.Dunning do
  @moduledoc """
  The framework Billing DUNNING reads (F7 / G8): "who is behind on payment".

  An account is IN DUNNING when it has any past-due invoice (`status in [:open, :draft]`
  with `due_date` before `now`) OR a `:past_due` / `:unpaid` subscription — the SAME
  dunning definition the kernel score uses (`Samen.Web.Operator.HealthScore.dunning?/1`),
  so the cockpit's "behind on payment" view can never disagree with the health score.

  ## Asked of the database, over all invoices and subscriptions

  Which customers are behind, how many invoices, how much and since when is one grouped
  statement (`Samen.Web.Reads.Grouped`) over every past-due invoice of the organisation.
  `overview_result/3` returns the #{200} customers that are behind the longest, and header
  numbers that cover all of them, also the ones that are not in the list. The names are
  read for the customers in the list only. A read that fails is an error, never an empty list.

  ## MASKING INVARIANT (🔒 vault PII)

  Each row's `:__customer__` is the record `Reads.customers_by_id/3` resolved through `Samen.Api.PiiResolution` on the actor's plane — tenant CLEAR,
  operator `%Masked{}` (→ ••••). This module never calls the vault, never unwraps a
  `%Masked{}`, never has a "show plaintext" branch, and never re-resolves on a different
  plane: it carries the resolver's decision through verbatim. `billing_name` / `billing_email`
  reach the LiveView only as whatever the shared chokepoint returned.

  ## Clock discipline (ONE reading — B9 carry B4-P2-1)

  `now` is captured ONCE by the caller default and threaded to every past-due
  determination, so a due date crossing "now" mid-assembly can never desync the count from
  the days-overdue. The LiveView renders these values verbatim and NEVER reads a clock.
  """

  require Ash.Query

  alias Samen.Web.Billing.Reads
  alias Samen.Web.Mount
  alias Samen.Web.Reads.{Grouped, Guard}

  # The customers in the list: the ones that are behind the longest.
  @shown 200

  @doc """
  Per-customer dunning rows for `scope`, worst first (oldest overdue, then largest amount), at most #{@shown}.
  Each row: `%{customer_id, __customer__ (PII plane-resolved), past_due_count, amount_cents,
  max_days_overdue, sub_status}`. `now` defaults to one reading and is threaded to every day-count.
  """
  def rows(mount, scope, now \\ DateTime.utc_now()),
    do: rows_result(mount, scope, now) |> Guard.value([])

  @doc """
  Tagged sibling of `rows/3` (WP6): `{:ok, rows}`, or `{:error, :unavailable}` when either
  read FAILED (an outage is not "nobody is behind on payment"), or `{:error, :forbidden}`.
  """
  def rows_result(mount, scope, now \\ DateTime.utc_now()) do
    with {:ok, behind} <- Guard.run(:billing_invoices, scope, fn -> longest_behind(mount, scope, now) end) do
      Guard.run(:billing_subscriptions, scope, fn -> behind |> with_unpaid(mount, scope) |> named(mount, scope, now) end)
    end
  end

  @doc """
  What the screen shows, read once: `{:ok, %{rows: rows, metrics: metrics}}`, or the error of a read that failed. The
  metrics cover every customer in dunning, so `metrics.accounts` may be more than `length(rows)`.
  """
  def overview_result(mount, scope, now \\ DateTime.utc_now()) do
    with {:ok, rows} <- rows_result(mount, scope, now),
         {:ok, metrics} <- Guard.run(:billing_dunning_metrics, scope, fn -> read_metrics(mount, scope, now) end) do
      {:ok, %{rows: rows, metrics: metrics}}
    end
  end

  @doc """
  Non-PII dunning header metrics (`accounts`, `overdue_cents`, `invoices`, `max_days_overdue`) over EVERY customer in
  dunning, as database aggregates; zeros when the read failed (`overview_result/3` tells the difference).
  """
  def metrics(mount, scope, now \\ DateTime.utc_now()) do
    Guard.run(:billing_dunning_metrics, scope, fn -> read_metrics(mount, scope, now) end)
    |> Guard.value(%{accounts: 0, overdue_cents: 0, invoices: 0, max_days_overdue: 0})
  end

  # -- private -----------------------------------------------------------------

  @measures [count: :count, cents: {:sum, :amount_due_cents}, oldest: {:min, :due_date}]

  defp past_due(mount, now), do: Mount.resource(mount, Invoice) |> Ash.Query.filter(status in [:open, :draft] and due_date < ^now)

  defp unpaid(mount), do: Mount.resource(mount, Subscription) |> Ash.Query.filter(status in [:past_due, :unpaid])

  defp longest_behind(mount, scope, now) do
    mount
    |> past_due(now)
    |> Grouped.rows!([:customer_id], @measures, scope: scope, sort: [oldest: :asc, cents: :desc, customer_id: :asc], limit: @shown)
  end

  # A customer whose subscription is past due with no past-due invoice comes after the others. They are looked for only when
  # the list has room, and then it holds every customer with a past-due invoice.
  defp with_unpaid(behind, _mount, _scope) when length(behind) >= @shown, do: behind

  defp with_unpaid(behind, mount, scope) do
    known = for %{customer_id: id} when not is_nil(id) <- behind, do: id

    more =
      mount
      |> unpaid()
      |> Ash.Query.filter(customer_id not in ^known)
      |> Grouped.rows!([:customer_id], [count: :count], scope: scope, sort: [customer_id: :asc], limit: @shown - length(behind))

    behind ++ Enum.map(more, &%{customer_id: &1.customer_id, count: 0, cents: 0, oldest: nil})
  end

  defp named(behind, mount, scope, now) do
    ids = Enum.map(behind, & &1.customer_id)
    customers = Reads.customers_by_id(mount, scope, ids)
    statuses = sub_status_by_customer(mount, scope, Enum.reject(ids, &is_nil/1))

    Enum.map(behind, fn row ->
      %{
        customer_id: row.customer_id,
        __customer__: Map.get(customers, row.customer_id),
        past_due_count: row.count,
        amount_cents: row.cents,
        max_days_overdue: days_overdue(row.oldest, now),
        sub_status: Map.get(statuses, row.customer_id)
      }
    end)
  end

  defp read_metrics(mount, scope, now) do
    [totals] = mount |> past_due(now) |> Grouped.rows!([], @measures, scope: scope)

    %{
      accounts: Grouped.distinct_count!([{past_due(mount, now), :customer_id}, {unpaid(mount), :customer_id}], scope: scope),
      overdue_cents: totals.cents,
      invoices: totals.count,
      max_days_overdue: days_overdue(totals.oldest, now)
    }
  end

  defp days_overdue(nil, _now), do: 0
  defp days_overdue(%DateTime{} = due, now), do: div(max(DateTime.diff(now, due), 0), 86_400)

  # Worst-dunning subscription status wins per customer (unpaid > past_due > other); among the others the first one.
  defp sub_status_by_customer(_mount, _scope, []), do: %{}

  defp sub_status_by_customer(mount, scope, ids) do
    Mount.resource(mount, Subscription)
    |> Ash.Query.filter(customer_id in ^ids)
    |> Grouped.rows!([:customer_id, :status], [first: {:min, :inserted_at}], scope: scope, sort: [first: :asc], limit: :all)
    |> Enum.reduce(%{}, fn s, acc -> Map.update(acc, s.customer_id, s.status, &worse_status(&1, s.status)) end)
  end

  defp worse_status(a, b), do: if(rank(b) > rank(a), do: b, else: a)
  defp rank(:unpaid), do: 3
  defp rank(:past_due), do: 2
  defp rank(_), do: 0
end
