defmodule Samen.Reveal.ExpirySweepWorker do
  @moduledoc """
  The reveal-grant reconciliation sweep (cron, every 15 minutes; `Samen.Jobs.default_crontab/0`). Each run does two
  things, each grant in its own try/rescue: a failing grant is counted and reported by name and never blocks the rest
  of the batch.

    1. **Expired, unrevoked grants** (`expires_at < now`, `revoked_at IS NULL`, oldest `expires_at` first) are revoked
       with `Samen.Reveal.Grants.auto_revoke/2` — the row agrees with the deny-on-read answer even when the grant's own
       `Samen.Reveal.AutoRevokeWorker` job was discarded or never ran.
    2. **Revoked grants whose lifecycle event is not in the chain** (revoked within the last
       `:reveal_chain_sweep_window_days`, default 30; oldest `revoked_at` first) are chained with
       `Samen.Reveal.Grants.chain_lifecycle_event/2`, which writes the event to the grant's organisation's chain exactly
       once. A revoke commits without touching the chain, so this is what chains an event the chain could not take at
       the time. A grant revoked before the window that is still unchained is reported by name on every run
       (`reveal_chain_unchained_beyond_window`).

  Each pass walks its grants in keyset order (`(expires_at, id)` / `(revoked_at, id)`) in batches of `@batch`, at most
  `@max_batches` per run, and moves its cursor past every row it processed, failing or not: a run of failing grants at
  the head cannot starve the ones after it. The next run takes the rest. `unique` keeps two sweeps from running at once.
  """
  use Oban.Worker,
    queue: :reveal,
    max_attempts: 3,
    unique: [period: 600, states: [:scheduled, :available, :executing, :retryable, :suspended]]

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}
  alias Samen.RowSecurity

  @batch 500
  @max_batches 4
  @default_window_days 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    RowSecurity.across("the grants of every organization that expired", fn ->
      report = sweep(check_beyond_window: true)

      case report.failed do
        0 -> :ok
        n -> {:error, {:reveal_sweep_incomplete, n}}
      end
    end)
  end

  @doc """
  One sweep. Returns `%{revoked: n, chained: n, already: n, failed: n, beyond_window: n}`: `revoked` grants revoked,
  `chained` events written, `already` events found in the chain, `failed` grants whose call errored or raised.
  Options: `:now`, `:repo`, `:window_days`, `:check_beyond_window`, `:batch_size`, `:max_batches`, and `:revoke_fun` /
  `:chain_fun` (the per-grant calls, `fn id -> … end`; tests inject a failing one).
  """
  @spec sweep(keyword()) :: map()
  def sweep(opts \\ []) do
    repo = Keyword.get(opts, :repo, Grants.repo())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    days = Keyword.get(opts, :window_days, Application.get_env(:samen_core, :reveal_chain_sweep_window_days, @default_window_days))
    cutoff = DateTime.add(now, -days * 86_400, :second)
    size = Keyword.get(opts, :batch_size, @batch)
    max = Keyword.get(opts, :max_batches, @max_batches)

    revoke_fun = Keyword.get(opts, :revoke_fun, fn id -> Grants.auto_revoke(id, %{repo: repo}) end)
    chain_fun = Keyword.get(opts, :chain_fun, fn id -> Grants.chain_lifecycle_event(id, %{repo: repo}) end)

    expired = walk(max, nil, &expired_batch(repo, now, &1, size), revoke_fun)
    unchained = walk(max, nil, &unchained_batch(repo, cutoff, &1, size), chain_fun)
    beyond = if Keyword.get(opts, :check_beyond_window, false), do: beyond_window(repo, cutoff), else: 0

    %{
      revoked: expired.ok,
      chained: unchained.ok,
      already: unchained.already,
      failed: expired.failed + unchained.failed,
      beyond_window: beyond
    }
  end

  # Batches in keyset order; the cursor moves past every row of a batch whatever became of it.
  defp walk(0, _cursor, _fetch, _fun), do: %{ok: 0, already: 0, failed: 0}

  defp walk(left, cursor, fetch, fun) do
    case fetch.(cursor) do
      [] ->
        %{ok: 0, already: 0, failed: 0}

      rows ->
        counts = Enum.reduce(rows, %{ok: 0, already: 0, failed: 0}, fn {id, _key}, acc -> tally(acc, call(fun, id)) end)
        {last_id, last_key} = List.last(rows)
        rest = walk(left - 1, {last_key, last_id}, fetch, fun)
        Map.merge(counts, rest, fn _k, a, b -> a + b end)
    end
  end

  defp call(fun, id) do
    fun.(id)
  rescue
    e -> {:error, e}
  end

  # Outcomes are counted exactly: a revoke or a written chain event is `ok`, an event already in the chain is
  # `already`, a grant that is gone or no longer needs anything is skipped, anything else is `failed` and reported.
  defp tally(acc, {:ok, _grant}), do: %{acc | ok: acc.ok + 1}
  defp tally(acc, :ok), do: %{acc | ok: acc.ok + 1}
  defp tally(acc, :already), do: %{acc | already: acc.already + 1}
  defp tally(acc, :not_revoked), do: acc
  defp tally(acc, {:error, :not_found}), do: acc

  defp tally(acc, {:error, reason}) do
    Samen.Observability.Failure.report_write(:reveal_sweep_grant, nil, reason)
    %{acc | failed: acc.failed + 1}
  end

  defp expired_batch(repo, now, cursor, size) do
    repo.all(
      from(g in RevealGrant,
        where: ^dynamic([g], g.expires_at < ^now and is_nil(g.revoked_at) and ^after_cursor(:expires_at, cursor)),
        order_by: [asc: g.expires_at, asc: g.id],
        limit: ^size,
        select: {g.id, g.expires_at}
      )
    )
  end

  defp unchained_batch(repo, cutoff, cursor, size) do
    repo.all(
      from(g in RevealGrant,
        left_join: q in RevealRequest,
        on: q.id == g.request_id,
        where: ^dynamic([g, q], ^unchained(:since, cutoff) and ^after_cursor(:revoked_at, cursor)),
        order_by: [asc: g.revoked_at, asc: g.id],
        limit: ^size,
        select: {g.id, g.revoked_at}
      )
    )
  end

  defp after_cursor(_field, nil), do: dynamic([g], true)

  defp after_cursor(:expires_at, {key, id}),
    do: dynamic([g], g.expires_at > ^key or (g.expires_at == ^key and g.id > ^id))

  defp after_cursor(:revoked_at, {key, id}),
    do: dynamic([g], g.revoked_at > ^key or (g.revoked_at == ^key and g.id > ^id))

  defp beyond_window(repo, cutoff) do
    count =
      repo.aggregate(
        from(g in RevealGrant, left_join: q in RevealRequest, on: q.id == g.request_id, where: ^unchained(:before, cutoff)),
        :count
      )

    if count > 0, do: Samen.Observability.Failure.report_write(:reveal_chain_unchained_beyond_window, nil, {:grants, count})
    count
  end

  defp unchained(:since, cutoff) do
    dynamic([g, q], not is_nil(g.revoked_at) and g.revoked_at >= ^cutoff and ^unchained_filter())
  end

  defp unchained(:before, cutoff) do
    dynamic([g, q], not is_nil(g.revoked_at) and g.revoked_at < ^cutoff and ^unchained_filter())
  end

  # No `grant_lifecycle` revoked/expired chain entry for this grant under its org (the request's, or `__global__`).
  defp unchained_filter do
    dynamic(
      [g, q],
      fragment(
        "NOT EXISTS (SELECT 1 FROM aud_chain e WHERE e.ach_org_id = COALESCE(?::text, ?) AND e.ach_event_type = 'grant_lifecycle' AND e.ach_correlation_id = ?::text AND e.ach_detail ~ ?)",
        q.org_id,
        ^Samen.AuditChain.global_org(),
        g.id,
        ^Grants.lifecycle_regex()
      )
    )
  end
end
