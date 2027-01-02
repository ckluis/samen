defmodule Samen.Web.Operator.RevenueReads do
  @moduledoc """
  Operator revenue read layer (WS-B / B3, design §1.3-1.4; ADR-017/018). Assembles the
  operator revenue surface — MRR movement waterfall per period, NRR / churn tiles, and
  the cohort retention grid — for the OPERATOR ORG's OWN book of business on the tenant
  plane (per-org drill-down is tenant-book data the SaaS owns: NO aggregate floor
  applies here, per the B2 gate analysis; the CROSS-tenant MRR-by-plan section is the
  separate `operator_aggregate` path on `RevenueLive`, floors enforced at the
  `Samen.Aggregate.read_all/2` chokepoint).

  ## Wraps the kernel fold — never recomputes

  Every metric is `Samen.Revenue.Metrics` (the B2 pure kernel): this module only
  FETCHES bounded rows and THREADS them through `movement_sums_from_rollup_rows/2`,
  `waterfall/1`, `nrr/1`, `gross_churn_rate/1`, `net_churn_rate/1`,
  `logo_churn_rate/1`, and `cohort_retention/1`. The one piece of state this module
  owns is the period CHAINING the kernel documents as caller-threaded: each period's
  `opening_cents` is the prior period's `closing_cents` (day one opens at 0 — the B1
  backfill seeds a synthetic `:new` per active subscription, so the chain reconciles
  from the install boundary; Invariant R1).

  ## Reads the rollup, never a live movement scan (AC-G7-6)

  The per-period sums come from the `mrr_revenue_rollup` RAW table (ADR-018 — the
  `rol_daily_event_count` precedent: cron-refreshed by `RollupRefreshWorker`, no Ash
  resource fronts it, `mrr` is its column prefix, not a registry abbrev), read with an
  explicit `LIMIT` and an `mrr_org_id` filter. The only `mov` LEDGER read is the input of
  the cohort grid: the WHOLE ledger of the operator's organisation, OrgScope'd through Ash
  and folded to one row per customer and month by the database (`Samen.Web.Reads.Grouped`).

  ## Masking / PII posture

  Token-blind by construction: every value this module touches is a bounded id, enum,
  signed cent integer, count, or date — the `mov`/`mrr` columns carry NO PII (AC-G7-3),
  so there is nothing to mask and no `Samen.Vault` call, ever. This is a report module
  over the Postgres-primary rollup (not the CDC mirror); the analytics marker records
  that posture for the `never_read_current` lint.
  """

  use Samen.Cdc.Analytics

  require Ash.Query

  alias Samen.Revenue.Metrics
  alias Samen.Web.Mount
  alias Samen.Web.Reads.{Adoption, Grouped, Guard}

  # The raw rollup table (ADR-018; identical name in every host DB — the rol precedent).
  @rollup_table "mrr_revenue_rollup"

  # What the page has room for: the newest 60 months of the waterfall, and the newest 24 signup months of the cohorts. The months before are
  # read and counted all the same: a month opens with what the months before it left.
  @months_shown 60
  @cohorts_shown 24

  @doc """
  Assemble the whole revenue surface for the operator org:

      %{
        periods: [%{month:, waterfall: %Metrics.Waterfall{}, display:, nrr:,
                    gross_churn:, net_churn:, logo_churn:}, ...]  # ascending, the newest #{@months_shown}
        latest:  the last period (or nil),
        cohorts: Metrics.cohort_retention/1 grid over the mov timeline, the newest #{@cohorts_shown} signup months
        as_of:   when the rollup was last calculated (or nil)
      }

  A pane whose read failed is EMPTY in this legacy shape; `revenue_status/2` names it.
  """
  def revenue(mount, scope) do
    {data, _failed} = revenue_status(mount, scope)
    data
  end

  @doc """
  `revenue/2` plus the panes that could not be read: `{data, failed}` with `failed` a subset of
  `[:rollup, :cohorts]`. `:rollup` covers the four headline tiles AND the waterfall (one read);
  `:cohorts` the cohort grid (a separate read). The two fail alone: a failed waterfall must not
  blank the cohort grid, and neither may render as `$0` / "No revenue movements yet".
  """
  def revenue_status(mount, scope) do
    operator_org_id = Samen.Web.Operator.org_id(mount)

    rollup =
      Guard.run(:operator_revenue_rollup, scope, fn ->
        rows = rollup_rows(mount, operator_org_id)
        {rows |> periods() |> Enum.take(-@months_shown), rows |> Enum.map(& &1.refreshed_at) |> Enum.max(DateTime, fn -> nil end)}
      end)

    cohorts =
      Guard.run(:operator_revenue_cohorts, scope, fn ->
        mount |> movement_timeline(scope) |> Metrics.cohort_retention() |> newest_cohorts()
      end)

    {periods, as_of} = Guard.value(rollup, {[], nil})

    data = %{
      periods: periods,
      latest: List.last(periods),
      cohorts: Guard.value(cohorts, empty().cohorts),
      as_of: as_of
    }

    {data, for({key, result} <- [rollup: rollup, cohorts: cohorts], Guard.unavailable?(result), do: key)}
  end

  @doc "The empty surface shape (no org / read error)."
  def empty do
    %{periods: [], latest: nil, cohorts: %{cohorts: [], max_offset: 0}, as_of: nil}
  end

  @doc "How many months of the waterfall the page has room for."
  def months_shown, do: @months_shown

  @doc "How many signup months of the cohort grid the page has room for."
  def cohorts_shown, do: @cohorts_shown

  # the columns follow the cohorts that stay: the oldest of them has the longest row
  defp newest_cohorts(%{cohorts: cohorts}) do
    kept = Enum.take(cohorts, -@cohorts_shown)
    %{cohorts: kept, max_offset: for(%{retention: months} <- kept, %{month_offset: offset} <- months, reduce: 0, do: (most -> max(most, offset)))}
  end

  # -- rollup read (raw table, bounded SQL) --------------------------------------

  # One org's rollup rows, ascending by period: at most one per month and kind (the table's unique index), six a month. All of them are read: a
  # limit would leave out the newest months, or start the sum in the middle. The org filter keeps this the operator's OWN book (tenant-book
  # drill-down, no floor). Returns [%{period_month:, kind:, delta_cents:, count:, refreshed_at:}].
  defp rollup_rows(_mount, nil), do: []

  defp rollup_rows(%Mount{repo: repo}, operator_org_id) do
    sql = """
    SELECT mrr_period_month, mrr_kind, mrr_delta_cents, mrr_count, mrr_refreshed_at
    FROM #{@rollup_table}
    WHERE mrr_org_id = $1 AND mrr_suppressed = FALSE
    ORDER BY mrr_period_month ASC, mrr_kind ASC
    """

    with {:ok, org_uuid} <- Ecto.UUID.dump(operator_org_id),
         {:ok, %{rows: rows}} <- repo.query(sql, [org_uuid]) do
      Enum.map(rows, fn [month, kind, delta, count, refreshed_at] ->
        %{period_month: month, kind: kind, delta_cents: delta, count: count, refreshed_at: refreshed_at}
      end)
    else
      {:error, error} ->
        # The rollup table is a host migration nothing in `mix samen.gen.app` creates: a host that never
        # adopted it is the honest empty (logged once), decided structurally. Anything else is a failure.
        if Adoption.absent_after_failure?(repo, @rollup_table), do: [], else: raise_query_error(error)

      _ ->
        raise ArgumentError, "revenue rollup query failed"
    end
  end

  defp raise_query_error(error) when is_exception(error), do: raise(error)
  defp raise_query_error(_error), do: raise(RuntimeError, "revenue rollup query failed")

  # -- period chaining (kernel-documented caller threading) -----------------------

  # Fold the rollup rows into per-period metric maps, chaining opening MRR (prior
  # closing) and opening logo count through the kernel folds. All arithmetic beyond
  # the chain thread lives in Samen.Revenue.Metrics.
  defp periods(rollup_rows) do
    {periods, _acc} =
      rollup_rows
      |> Enum.group_by(& &1.period_month)
      |> Enum.sort_by(fn {month, _rows} -> month end, Date)
      |> Enum.map_reduce({0, 0}, fn {month, rows}, {opening_cents, opening_logos} ->
        sums =
          rows
          |> Metrics.movement_sums_from_rollup_rows(opening_cents: opening_cents)
          |> Map.put(:opening_logos, opening_logos)

        waterfall = Metrics.waterfall(sums)

        period = %{
          month: month,
          waterfall: waterfall,
          display: Metrics.waterfall_display(sums),
          nrr: Metrics.nrr(sums),
          gross_churn: Metrics.gross_churn_rate(sums),
          net_churn: Metrics.net_churn_rate(sums),
          logo_churn: Metrics.logo_churn_rate(sums)
        }

        {period, {waterfall.closing_cents, max(opening_logos + logo_delta(rows), 0)}}
      end)

    periods
  end

  # Net logo movement of one period from the rollup COUNTS: new + reactivation − churn.
  defp logo_delta(rows) do
    Enum.reduce(rows, 0, fn %{kind: kind, count: count}, acc ->
      case to_string(kind) do
        "new" -> acc + count
        "reactivation" -> acc + count
        "churn" -> acc - count
        _ -> acc
      end
    end)
  end

  # -- movements per customer and month (cohort grid input) ----------------------

  # `cohort_retention/1` asks of a customer: the month of the first `:new` row, and the sum of the changes up to the end of
  # each month. One row per customer and month, with the sum of its changes, answers both the same as the raw ledger does.
  # Customer-keyed bounded ids + enums + cents + dates — no PII (AC-G7-3).
  defp movement_timeline(mount, scope) do
    Mount.resource(mount, SubscriptionEvent)
    |> Ash.Query.filter(not is_nil(customer_id))
    |> Grouped.rows!([:customer_id, :kind, {:month, {:month, :occurred_at}}], [mrr_delta_cents: {:sum, :mrr_delta_cents}], scope: scope, limit: :all)
    |> Enum.map(&Map.put(&1, :occurred_at, &1.month))
  end
end
