defmodule Samen.Automation.ReleaseHeld do
  @moduledoc false
  # A workflow that is started again, by whichever switch, lets its held runs go on (ADR-061 §6), in the transaction that
  # starts it. So does a new owner, because a run is also held when its owner has left.
  use Ash.Resource.Change

  @starts [:status, :owner_id, :disabled_by_operator_at]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, workflow ->
      if workflow.status == :active and is_nil(workflow.disabled_by_operator_at) and Enum.any?(@starts, &Ash.Changeset.changing_attribute?(changeset, &1)) do
        # The caller's record may have been read without its organisation; it is loaded by the workflow's own id.
        with {:ok, of_org} <- Ash.load(workflow, [:org_id], reuse_values?: true, authorize?: false),
             {:ok, _released} <- Samen.Automation.Runs.release_all(of_org),
             do: {:ok, workflow}
      else
        {:ok, workflow}
      end
    end)
  end
end
