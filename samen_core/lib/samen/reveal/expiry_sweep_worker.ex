defmodule Samen.Reveal.ExpirySweepWorker do
  @moduledoc """
  Reconciles every reveal grant that is past `expires_at` and still unrevoked (`Samen.Reveal.Grants.auto_revoke/2`:
  the same mechanism as the per-grant `Samen.Reveal.AutoRevokeWorker`, so the `expired` event rides the grant's own org
  chain, or is parked for the reconciler when the chain is down). Mount via `Samen.Jobs.default_crontab/0`.

  Expiry is already enforced on read (`Grants.active?/3`); this sweep makes the row agree with it when the
  per-grant job was discarded or never ran. Bounded per run (`@batch`), oldest first; the next run takes the rest.
  """
  use Oban.Worker, queue: :reveal, max_attempts: 3

  import Ecto.Query, only: [from: 2]

  alias Samen.Reveal.{Grants, RevealGrant}

  @batch 500

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    repo = Grants.repo()
    now = DateTime.utc_now()

    ids =
      repo.all(
        from(g in RevealGrant,
          where: g.expires_at < ^now and is_nil(g.revoked_at),
          order_by: [asc: g.expires_at],
          limit: @batch,
          select: g.id
        )
      )

    # a grant erased since the read (`:not_found`) has nothing left to revoke
    failed = for id <- ids, {:error, reason} <- [Grants.auto_revoke(id)], reason != :not_found, do: reason

    case failed do
      [] -> :ok
      _ -> {:error, {:expiry_sweep_incomplete, length(failed)}}
    end
  end
end
