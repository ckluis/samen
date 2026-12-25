defmodule Samen.Automation.RunStateGuard do
  @moduledoc false
  # The compare-and-set of an `Automation.Run` state change (ADR-039 §4.6): the update applies only while the stored
  # `state` is still the one the caller read. The state machine judges the copy in memory; this judges the row, so two
  # jobs holding the same `:queued` copy cannot both start the run, and a copy read before the run started cannot
  # finalize it. With `unbegun: true` the row must also be at the same move and its step without a lease, so two jobs cannot
  # both begin a step. A write that lost answers a stale-record error and changes nothing.
  use Ash.Resource.Change

  @impl true
  def change(changeset, [unbegun: true], _context) do
    seq = Ash.Changeset.get_data(changeset, :step_seq)
    Ash.Changeset.filter(changeset, Ash.Expr.expr(step_seq == ^seq and is_nil(lease_until)))
  end

  def change(changeset, _opts, _context), do: guard(changeset)

  @doc "Add the guard to a changeset whose data is a run."
  @spec guard(Ash.Changeset.t()) :: Ash.Changeset.t()
  def guard(changeset) do
    state = Ash.Changeset.get_data(changeset, :state)
    Ash.Changeset.filter(changeset, Ash.Expr.expr(state == ^state))
  end
end
