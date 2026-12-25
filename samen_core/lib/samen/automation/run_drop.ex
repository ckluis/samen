defmodule Samen.Automation.RunDrop do
  @moduledoc false
  # What `:drop_held` does to a run that waits past its time (`Samen.Jobs.Overdue.drop/2`): it is cancelled, as one move with
  # its history row (`Samen.Automation.Advance.cancel/3`).
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.force_change_attribute(:held_at, DateTime.utc_now())
    |> Ash.Changeset.after_action(fn _changeset, run -> Samen.Automation.Advance.cancel(run, run.step_seq) end)
  end
end
