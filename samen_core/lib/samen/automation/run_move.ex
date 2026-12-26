defmodule Samen.Automation.RunMove do
  @moduledoc false
  # The body of `Automation.Run`'s `:advance` action (ADR-061 §6): one move of a run, written only while the stored row is
  # still in the state and at the number of moves the caller saw. A move that lost changes nothing and answers a
  # stale-record error.
  #
  # It counts the move and stamps the times: `started_at` when the run leaves the queue, `finished_at` and `duration_ms`
  # when it ends. A run that has ended is no longer open, so its `open_key` is cleared.
  use Ash.Resource.Change

  require Ash.Expr

  @ends [:succeeded, :failed, :cancelled]

  @impl true
  def change(changeset, _opts, _context) do
    seq = Ash.Changeset.get_argument(changeset, :seq)
    to = Ash.Changeset.get_argument(changeset, :to)

    # both are required: without one the action is refused already, and `Ash.can?/3` asks without either
    if is_nil(seq) or is_nil(to), do: changeset, else: move(changeset, seq, to, DateTime.utc_now())
  end

  defp move(changeset, seq, to, now) do
    changeset
    |> Ash.Changeset.force_change_attributes(%{step_seq: seq + 1, held_at: nil})
    |> started(Ash.Changeset.get_data(changeset, :started_at), now)
    |> ended(to, now)
    |> AshStateMachine.transition_state(to)
    |> Samen.Automation.RunStateGuard.guard()
    |> Ash.Changeset.filter(Ash.Expr.expr(step_seq == ^seq))
  end

  defp started(changeset, nil, now), do: Ash.Changeset.force_change_attribute(changeset, :started_at, now)
  defp started(changeset, _started_at, _now), do: changeset

  defp ended(changeset, to, now) when to in @ends do
    started_at = Ash.Changeset.get_data(changeset, :started_at) || now

    changeset
    |> Ash.Changeset.force_change_attribute(:finished_at, now)
    |> Ash.Changeset.force_change_attribute(:duration_ms, DateTime.diff(now, started_at, :millisecond))
    |> Ash.Changeset.force_change_attribute(:open_key, nil)
  end

  defp ended(changeset, _to, _now), do: changeset
end
