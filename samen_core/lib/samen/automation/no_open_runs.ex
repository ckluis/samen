defmodule Samen.Automation.NoOpenRuns do
  @moduledoc false
  # Refuses to delete a workflow that has open runs (ADR-061 §6): they are cancelled first (`Samen.Automation.Runs.cancel_all/3`).
  use Ash.Resource.Change

  alias Samen.Automation.Runs

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case Runs.count_open(changeset.data.id) do
        {:ok, 0} -> changeset
        {:ok, open} -> Ash.Changeset.add_error(changeset, field: :id, message: "this workflow has #{open} open run(s); cancel them first")
        {:error, :unavailable} -> Ash.Changeset.add_error(changeset, field: :id, message: "the open runs of this workflow could not be counted")
      end
    end)
  end
end
