defmodule Samen.Automation.Steps.Save do
  @moduledoc false
  # What a save of a workflow stores when it gives a list of actions, the argument `actions` (ADR-061 §5): the one step the list is, with the
  # key and the title of the step the workflow has already.
  #
  # A save gives the steps or the actions, not both. A workflow of several steps has no list to change, so a save that gives one is refused.
  # A workflow that is created with neither gets a step without actions.
  #
  # A list with an `escalate` action is stored with the wait and the notice the escalation stands for (`Samen.Automation.Steps.Unfold`). An
  # update that gives the same list again changes nothing.
  use Ash.Resource.Change

  alias Samen.Automation.Steps

  @both "a save gives the steps or the actions, not both"
  @several "this workflow has several steps; change its steps, not its list of actions"

  @impl true
  def change(changeset, _opts, _context) do
    actions = Ash.Changeset.get_argument(changeset, :actions)
    steps? = Ash.Changeset.changing_attribute?(changeset, :steps) and is_list(Ash.Changeset.get_attribute(changeset, :steps))

    cond do
      steps? and actions != nil -> Ash.Changeset.add_error(changeset, field: :actions, message: @both)
      steps? -> changeset
      actions != nil or changeset.action_type == :create -> from_actions(changeset, actions || [])
      true -> changeset
    end
  end

  defp from_actions(changeset, actions) do
    with {:ok, steps} <- steps(actions, changeset.data.steps) do
      changeset
      |> Ash.Changeset.set_context(%{automation_steps_of_list: steps})
      |> Ash.Changeset.force_change_attribute(:steps, steps)
    else
      {:error, message} -> Ash.Changeset.add_error(changeset, field: :actions, message: message)
    end
  end

  defp steps(actions, stored) do
    with {:ok, step} <- Steps.from_actions(actions), :ok <- Steps.Validate.shape([step]) do
      cond do
        Steps.Unfold.of_list?(stored, actions) -> {:ok, stored}
        match?([%{"kind" => "actions"}], stored) -> {:ok, stored |> hd() |> Map.merge(Map.take(step, ["config", "outcomes"])) |> unfolded()}
        stored in [nil, []] -> {:ok, unfolded(step)}
        true -> {:error, @several}
      end
    else
      {:error, [%{reason: :too_many_actions} | _]} -> {:error, "a step has at most 10 actions; give the others in a step of their own (`steps`)"}
      {:error, _reason} -> {:error, "the actions are no list of maps"}
    end
  end

  # An escalation is unfolded where runs can wait, which takes a run log.
  defp unfolded(step) do
    with true <- Samen.Automation.run_module() != nil, {:ok, steps} <- Steps.Unfold.steps([step]), do: steps, else: (_stays -> [step])
  end
end
