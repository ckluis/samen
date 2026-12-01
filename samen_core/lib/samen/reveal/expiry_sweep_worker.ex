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
       the time. Once a day a grant revoked before the window that is still unchained is reported by name
       (`reveal_chain_unchained_beyond_window`).

  Bounded: at most `@batch` grants per step per run; the next run takes the rest. `unique` keeps two sweeps from
  running at once.
  """
  use Oban.Worker,
    queue: :reveal,
    max_attempts: 3,
    unique: [period: 600, states: [:scheduled, :available, :executing, :retryable, :suspended]]

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Samen.Reveal.{Grants, RevealGrant, RevealRequest}

  @batch 500
  @default_window_days 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    now = DateTime.utc_now()
    report = sweep(now: now, check_beyond_window: now.hour == 3 and now.minute < 15)

    case report.failed do
      0 -> :ok
      n -> {:error, {:reveal_sweep_incomplete, n}}
    end
  end

  @doc """
  One sweep. Returns `%{revoked: n, chained: n, failed: n, beyond_window: n}`. Options: `:now`, `:repo`,
  `:window_days`, `:check_beyond_window`, and `:revoke_fun` / `:chain_fun` (the per-grant calls, `fn id -> … end`;
  tests inject a failing one).
  """
  @spec sweep(keyword()) :: map()
  def sweep(opts \\ []) do
    repo = Keyword.get(opts, :repo, Grants.repo())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    days = Keyword.get(opts, :window_days, Application.get_env(:samen_core, :reveal_chain_sweep_window_days, @default_window_days))
    cutoff = DateTime.add(now, -days * 86_400, :second)

    expired =
      repo.all(
        from(g in RevealGrant,
          where: g.expires_at < ^now and is_nil(g.revoked_at),
          order_by: [asc: g.expires_at, asc: g.id],
          limit: @batch,
          select: g.id
        )
      )

    unchained =
      repo.all(
        from(g in RevealGrant,
          left_join: q in RevealRequest,
          on: q.id == g.request_id,
          where: ^unchained(:since, cutoff),
          order_by: [asc: g.revoked_at, asc: g.id],
          limit: @batch,
          select: g.id
        )
      )

    revoke_fun = Keyword.get(opts, :revoke_fun, fn id -> Grants.auto_revoke(id, %{repo: repo}) end)
    chain_fun = Keyword.get(opts, :chain_fun, fn id -> Grants.chain_lifecycle_event(id, %{repo: repo}) end)

    revoked = each_grant(expired, revoke_fun)
    chained = each_grant(unchained, chain_fun)
    beyond = if Keyword.get(opts, :check_beyond_window, false), do: beyond_window(repo, cutoff), else: 0

    %{revoked: revoked.ok, chained: chained.ok, failed: revoked.failed + chained.failed, beyond_window: beyond}
  end

  # Each grant on its own: a raise or an error answer is counted and reported, and the next grant still runs.
  defp each_grant(ids, fun) do
    Enum.reduce(ids, %{ok: 0, failed: 0}, fn id, acc ->
      outcome =
        try do
          fun.(id)
        rescue
          e -> {:error, e}
        end

      case outcome do
        {:error, :not_found} ->
          acc

        {:error, reason} ->
          Samen.Observability.Failure.report_write(:reveal_sweep_grant, nil, reason)
          %{acc | failed: acc.failed + 1}

        _ ->
          %{acc | ok: acc.ok + 1}
      end
    end)
  end

  defp beyond_window(repo, cutoff) do
    count =
      repo.aggregate(
        from(g in RevealGrant,
          left_join: q in RevealRequest,
          on: q.id == g.request_id,
          where: ^unchained(:before, cutoff)
        ),
        :count
      )

    if count > 0, do: Samen.Observability.Failure.report_write(:reveal_chain_unchained_beyond_window, nil, {:grants, count})
    count
  end

  # No `grant_lifecycle` revoked/expired chain entry for this grant under its org (the request's, or `__global__`).
  defp unchained(:since, cutoff) do
    dynamic([g, q], not is_nil(g.revoked_at) and g.revoked_at >= ^cutoff and ^unchained_filter())
  end

  defp unchained(:before, cutoff) do
    dynamic([g, q], not is_nil(g.revoked_at) and g.revoked_at < ^cutoff and ^unchained_filter())
  end

  defp unchained_filter do
    dynamic(
      [g, q],
      fragment(
        "NOT EXISTS (SELECT 1 FROM aud_chain e WHERE e.ach_org_id = COALESCE(?::text, ?) AND e.ach_event_type = 'grant_lifecycle' AND e.ach_correlation_id = ?::text AND e.ach_detail ~ '^event=(revoked|expired) ')",
        q.org_id,
        ^Samen.AuditChain.global_org(),
        g.id
      )
    )
  end
end
