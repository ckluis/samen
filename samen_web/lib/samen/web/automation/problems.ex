defmodule Samen.Web.Automation.Problems do
  @moduledoc false
  # Why a workflow cannot be saved, in plain words and at the step it belongs to.
  #
  # The rules are the kernel's (`Samen.Automation.Steps.Validate`, `Samen.Automation.SavedCheck`,
  # `Samen.Automation.NonPiiPredicates`), asked before a save so that every problem is there at once. The save judges again,
  # and its answer is the one that counts. No sentence repeats a value that was typed.

  alias Samen.Automation.{Condition, NonPiiPredicates, SavedCheck}
  alias Samen.Automation.Steps.Validate
  alias Samen.Catalog.Meaning
  alias Samen.Web.Automation.{ActionForm, Draft}

  @type problem :: %{step: String.t() | nil, message: String.t()}

  @doc """
  Every problem of the draft, those of the workflow itself (`step: nil`) first. With an `org_id` the people the steps name are
  looked up as well.
  """
  @spec of(Draft.t(), Draft.opened(), String.t() | nil) :: [problem()]
  def of(draft, opened, org_id \\ nil) do
    built = Draft.built(draft, opened)
    workflow(built) ++ settings(draft) ++ steps(built, org_id)
  end

  defp workflow(built) do
    messages = [
      if(built["name"] == nil, do: "Give the workflow a name."),
      if(built["trigger_kind"] == "resource_event" and built["resource_key"] == nil, do: "Say which records start the workflow."),
      if(built["resource_key"] != nil and match?({:error, _, _, _}, NonPiiPredicates.eligible_names(built["resource_key"])), do: "The kind of record is not one this app has."),
      conditions(built["conditions"], built["resource_key"])
    ]

    for message when is_binary(message) <- messages, do: %{step: nil, message: message}
  end

  defp conditions(conditions, resource_key) do
    cond do
      not Condition.valid?(conditions) -> "A condition of the workflow has no field."
      NonPiiPredicates.check(conditions, [], resource_key) != :ok -> "A condition of the workflow uses a field that a workflow cannot use."
      true -> nil
    end
  end

  # A module the app registered takes whatever its lines say, so a line that is none is said here.
  defp settings(draft) do
    for card <- draft["steps"], card["kind"] == "actions", {row, position} <- Enum.with_index(card["actions"], 1), is_binary(ActionForm.build(row)["settings"]) do
      %{step: card["key"], message: "Action #{position}: write one name=value on each line."}
    end
  end

  defp steps(%{"steps" => steps, "resource_key" => resource_key}, org_id) do
    # A save stops at the first kind of problem. Here each step is judged by itself first, so one does not hide another.
    alone = for {step, position} <- Enum.with_index(steps, 1), %{reason: reason} <- found(Validate.check([to_the_end(step)], resource_key)), do: %{step: position, reason: reason}
    between = found(Validate.shape(steps))
    people = if org_id, do: found(Validate.members(steps, org_id)), else: []

    for %{step: position, reason: reason} <- (alone ++ between ++ people) |> Enum.uniq_by(& &1.step) |> Enum.sort_by(&(&1.step || 0)) do
      step = position && Enum.at(steps, position - 1)
      %{step: step && step["key"], message: message(reason, step, resource_key)}
    end
  end

  defp found(:ok), do: []
  defp found({:error, problems}), do: problems

  defp to_the_end(step), do: Map.update!(step, "outcomes", fn outcomes -> Enum.map(outcomes, &%{&1 | "to" => "end"}) end)

  defp message(:action_refused, step, resource_key) do
    case SavedCheck.refused(step["config"]["actions"], resource_key) do
      # The kind is then a text of the author's.
      [{position, _action, :unknown_action_kind} | _] -> "Action #{position}: this app does not have this kind of action any more."
      [{position, action, reason} | _] -> "Action #{position} (#{Meaning.humanize(ActionForm.kind(action))}): #{setting(reason)}"
    end
  end

  defp message(:field_not_eligible, %{"kind" => "actions"}, _resource_key), do: "A text of this step uses a field that a workflow cannot use."
  defp message(:field_not_eligible, _step, _resource_key), do: "This step uses a field that a workflow cannot use. Choose one from the list."
  defp message(:invalid_config, %{"kind" => "condition"}, _resource_key), do: "Add a condition."
  defp message(:invalid_config, %{"kind" => "wait"}, _resource_key), do: message(:field_not_a_date)
  defp message(reason, _step, _resource_key), do: message(reason)

  @doc "A refusal of `Samen.Automation.Steps.Validate` as a sentence."
  @spec message(atom()) :: String.t()
  def message(:no_steps), do: "The workflow has no step."
  def message(:too_many_steps), do: "A workflow has at most 75 steps."
  def message(:too_many_actions), do: "A step has at most 10 actions. Put the others in a step of their own."
  def message(:invalid_title), do: "The title is too long: at most 200 characters."
  def message(:invalid_conditions), do: "A condition of this step has no field."
  def message(:invalid_person), do: "Say who decides."
  def message(:invalid_minutes), do: "Say how long, as a whole number greater than 0."
  def message(:wait_too_long), do: "A wait or a time limit is at most 365 days."
  def message(:invalid_outcome), do: "The text of a choice is too long: at most 80 characters."
  def message(:no_choice), do: "Give the person at least one choice."
  def message(:too_many_choices), do: "A decision has at most 6 choices."
  def message(:invalid_second_person), do: "A choice can need a second person only when a role decides, not one named person."
  def message(:unknown_target), do: "Say where the workflow goes after this step."
  def message(:unreachable), do: "No other step leads here, so it would never run. Lead one to it, or remove it."
  def message(:loop_without_wait), do: "This step leads back to itself without a wait or a decision between, so the workflow would never end."
  def message(:escalation_in_steps), do: "An escalation is a wait and a notice. Remove it here, and add a step that waits and one that notifies."
  def message(:field_not_a_date), do: "Choose a field that holds a date or a time."
  def message(:resource_sends_no_events), do: "This app does not send events for these records, so the wait would never end that way."
  def message(:not_a_contact), do: "Only a workflow about contacts sends emails to them and waits for their reply. Choose the contacts as the kind of record."
  def message(:invalid_subject), do: "Write a subject, on one line."
  def message(:subject_too_long), do: "The subject is too long: at most 200 characters."
  def message(:invalid_text), do: "Write the text of the email."
  def message(:text_too_long), do: "The text of the email is too long: at most 20,000 characters."
  def message(:replies_not_read), do: "This app does not read replies, so the wait would never end that way."
  def message(:approvals_not_configured), do: "This app is not set up for decisions by two persons."
  def message(:not_a_member), do: "The person named here is not an active member of the organisation. Choose somebody else."
  def message(:member_not_checked), do: "The person named here could not be looked up right now. Try again."
  def message(reason), do: "This step cannot be saved as it is (#{reason |> Meaning.humanize() |> String.downcase()})."

  @settings %{
    invalid_url: "write the whole address, beginning with https://.",
    invalid_template_key: "name the template.",
    invalid_tag: "write the tag.",
    invalid_to: "say who gets it.",
    invalid_recipient: "say who gets it.",
    invalid_user_id: "say who the new owner is.",
    invalid_attribute: "name the owner field.",
    missing_schedule: "say in how many minutes, or at the time in which field.",
    invalid_offset_minutes: "the minutes are a whole number.",
    invalid_deadline_minutes: "the minutes are a whole number.",
    invalid_attrs: "write one name=value on each line.",
    missing_resource_key: "say which kind of record to create.",
    invalid_resource: "say which kind of record.",
    invalid_id: "write the id of the record.",
    invalid_query: "say what to search for.",
    invalid_limit: "the number of results is a whole number greater than 0, and not too large."
  }

  defp setting(reason), do: @settings[reason] || "a setting is missing or not valid (#{reason |> Meaning.humanize() |> String.downcase()})."
end
