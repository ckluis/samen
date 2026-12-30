defmodule Samen.Reveal.AutoRevokeWorker do
  @moduledoc """
  The reveal-grant auto-revoke job (T1.6 clause (d); doc D6 "Oban auto-revoke job
  scheduled in the same transaction that writes the grant").

  `Samen.Reveal.Grants.approve/2` enqueues this worker with `scheduled_at:
  expires_at` IN THE SAME TRANSACTION that inserts the grant row (via
  `Oban.insert/2` on the multi's repo). Because the enqueue and the grant insert
  share one transaction, a grant insert that rolls back leaves NO `oban_jobs`
  row — proven by the crash test in `reveal_grant_same_tx_test.exs`.

  At `expires_at` the job runs and flips the grant's `revoked_at` to now (if not
  already revoked), and writes an `expired` event to the grant's own org chain. This is
  belt-and-suspenders with the deny-on-read policy (clause (c)): even if this job
  never ran, `Samen.Reveal.Grants.active?/2` already denies past `expires_at`.
  The job exists so the row is eventually reconciled to `revoked`, not to make
  expiry safe (expiry is safe on read regardless).
  """
  use Oban.Worker, queue: :reveal, max_attempts: 5

  alias Samen.Reveal.Grants
  alias Samen.RowSecurity

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"grant_id" => grant_id}}) do
    RowSecurity.across("a grant is found by its id, and its request says the organization", fn ->
      # Idempotent: a grant already revoked (a manual revoke won the race) writes no second record; a grant that is gone
      # (e.g. subject fully erased) has nothing to revoke. It is the SAME mechanism as `Grants.revoke/2`: the revoke
      # commits in a transaction that does not touch the audit chain, and its `expired` event is then written to the
      # grant's own org chain (an event the chain could not take is chained by `Samen.Reveal.ExpirySweepWorker`). A lock
      # timeout is `{:error, :unavailable}`, retried by Oban. `expires_at` is never touched (clause (e)). A job that is
      # discarded leaves nothing unreconciled: the sweep revokes every expired grant that is still unrevoked.
      case Grants.auto_revoke(grant_id) do
        {:ok, _grant} -> :ok
        {:error, :not_found} -> :ok
        {:error, _reason} = err -> err
      end
    end)
  end
end
