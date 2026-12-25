defmodule Samen.Automation.Steps.Save do
  @moduledoc false
  # What a save of a workflow stores (ADR-061 §5): its `steps`, the list of `actions` that mirrors them for the release
  # before (`Samen.Automation.Steps.mirror/1`), and the digest of the flat fields as they stood at this save.
  #
  # A save gives either form, not both. One that gives a list of actions gets the step it is, and keeps the title and the key
  # of a step the workflow already has. A list with more actions than a step may hold is stored without a step form and runs
  # as the list it is. A workflow of several steps has no list to change, so a save that changes its actions is refused.
  #
  # A list with an `escalate` action is stored with the wait and the notice the escalation stands for
  # (`Samen.Automation.Steps.Unfold`), and the list keeps the escalation for the release before.
  #
  # A save that touches neither the actions, the conditions nor the resource leaves all of this alone.
  use Ash.Resource.Change

  alias Samen.Automation.Steps

  @several "this workflow has several steps; change its steps, not its list of actions"

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      Ash.Changeset.changing_attribute?(changeset, :steps) and is_list(value(changeset, :steps)) -> from_steps(changeset)
      changeset.action_type == :create or Enum.any?([:actions, :conditions, :resource_key], &Ash.Changeset.changing_attribute?(changeset, &1)) -> from_actions(changeset)
      true -> changeset
    end
  end

  defp from_steps(changeset) do
    steps = value(changeset, :steps)

    cond do
      # `Steps.Validate` says what is wrong with them; there is nothing to mirror.
      Steps.Validate.shape(steps) != :ok ->
        changeset

      is_map_key(changeset.params, "actions") or is_map_key(changeset.params, :actions) ->
        Ash.Changeset.add_error(changeset, field: :actions, message: "a save gives the steps or the actions, not both")

      true ->
        changeset
        |> Ash.Changeset.set_context(%{automation_list_of_steps: true})
        |> Ash.Changeset.force_change_attribute(:actions, Steps.mirror(steps))
        |> stamp()
    end
  end

  defp from_actions(changeset) do
    actions = value(changeset, :actions) || []
    stored = changeset.data.steps
    several? = is_list(stored) and Steps.mirror(stored) == [Steps.mirror_of_steps()]

    cond do
      # The conditions or the resource changed, or a list an earlier release added to is the mirror again.
      several? and actions == [Steps.mirror_of_steps()] -> stamp(changeset)
      several? and still_stands?(changeset.data) -> Ash.Changeset.add_error(changeset, field: :actions, message: @several)
      true -> store(changeset, steps_for(actions, stored))
    end
  end

  # An earlier release may have replaced the whole list; then the steps are the older version and the list counts.
  defp still_stands?(workflow), do: Steps.mirror_of_steps() in List.wrap(workflow.actions)

  @doc false
  # The step form of a list of actions, with the key and the title of the one step it stood for; `nil` when it has none. An
  # escalation is unfolded where runs can wait, which takes a run log.
  @spec steps_for([map()], [map()] | nil) :: [map()] | nil
  def steps_for(actions, stored) do
    with {:ok, %{steps: [step]}} <- Steps.from_flat(%{actions: actions}),
         :ok <- Steps.Validate.shape([step]) do
      cond do
        Steps.Unfold.of_list?(stored, actions) -> stored
        match?([%{"kind" => "actions"}], stored) -> stored |> hd() |> Map.merge(Map.take(step, ["config", "outcomes"])) |> unfolded()
        true -> unfolded(step)
      end
    else
      {:error, _no_step_form} -> nil
    end
  end

  defp unfolded(step) do
    with true <- Samen.Automation.run_module() != nil, {:ok, steps} <- Steps.Unfold.steps([step]), do: steps, else: (_stays -> [step])
  end

  defp store(changeset, nil), do: Ash.Changeset.force_change_attributes(changeset, %{steps: nil, steps_from_digest: nil})

  defp store(changeset, steps) do
    changeset
    |> Ash.Changeset.set_context(%{automation_steps_of_list: steps})
    |> Ash.Changeset.force_change_attribute(:steps, steps)
    |> stamp()
  end

  defp stamp(changeset) do
    flat = Map.new([:actions, :conditions, :resource_key], &{&1, value(changeset, &1)})
    Ash.Changeset.force_change_attribute(changeset, :steps_from_digest, Steps.flat_digest(flat))
  end

  defp value(changeset, name), do: Ash.Changeset.get_attribute(changeset, name)
end
