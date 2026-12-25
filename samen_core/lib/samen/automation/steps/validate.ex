defmodule Samen.Automation.Steps.Validate do
  @moduledoc false
  # Says whether a list of steps is a definition the engine can follow to an end (ADR-061 §3). Pure, and the one place these
  # rules are kept.
  #
  # `check/2` is what a save asks for. It refuses:
  #
  #   * a step without a valid key of its own, of an unknown kind, or with a configuration its kind does not have;
  #   * outcomes other than the ones the kind has, and an outcome that leads to a step that does not exist;
  #   * a step no path reaches, and a loop on which nothing waits: such a run would never end;
  #   * more than 75 steps, 10 actions in a step or 6 choices, and a wait of more than 365 days;
  #   * an action its own `c:Samen.Automation.Action.validate/2` refuses (`Samen.Automation.SavedCheck`);
  #   * an `escalate` action: in steps an escalation is a wait and a notice (`Samen.Automation.Steps.Unfold`);
  #   * a condition, a wait or an interpolation on a field that is not condition-eligible
  #     (`Samen.Automation.NonPiiPredicates`), wherever in the steps it stands, and a wait for a field that holds no date;
  #   * a wait for an event the resource does not send (`Samen.Automation.EventSources`);
  #   * an email, or a wait for a reply, in a workflow that is not about the contacts of an Outreach mount, and a wait for a reply in an app
  #     that reads none (`Samen.Automation.Emails`);
  #   * a choice for two persons in an app without approvals (`Samen.Approvals`).
  #
  # A save also refuses a step for a named person who is not an active member of the workflow's organisation
  # (`Samen.Identity.ActiveMember`). Somebody who leaves later is refused when they decide.
  #
  # `shape/1` judges the first four only. The conversion of stored workflows uses it: an action that a save would refuse
  # today is kept and reported there, not refused.
  #
  # A problem names the step by its position and says what is wrong; it repeats no configured value.
  use Ash.Resource.Validation

  alias Samen.Identity.ActiveMember
  alias Samen.Automation.{Condition, Emails, NonPiiPredicates, SavedCheck, Steps}

  @max_steps 75
  @max_actions 10
  @max_choices 6
  @max_subject 200
  @max_text 20_000
  @max_minutes 365 * 24 * 60

  @key ~r/\A[a-z][a-z0-9_]{0,39}\z/

  @fixed_outcomes %{"actions" => ["failed", "ok"], "condition" => ["false", "true"], "email" => ["refused", "replied", "sent", "unknown"]}
  # The record is there when a run begins, so its creation is no event to wait for.
  @events ["updated", "destroyed", "replied"]
  @roles ["member", "admin", "owner"]

  @type problem :: %{step: pos_integer() | nil, reason: atom()}

  @impl true
  def validate(changeset, _opts, _context) do
    steps = Ash.Changeset.get_attribute(changeset, :steps)

    if is_nil(steps) or changeset.context[:automation_steps_of_list] == steps or not judged?(changeset) do
      :ok
    else
      with :ok <- check(steps, Ash.Changeset.get_attribute(changeset, :resource_key)), :ok <- people(steps, changeset) do
        :ok
      else
        {:error, [problem | _]} -> {:error, field: :steps, message: message(problem)}
      end
    end
  end

  defp people(steps, changeset) do
    if Enum.any?(steps, &is_map_key(&1["config"], "user_id")), do: members(steps, org_id(changeset)), else: :ok
  end

  @doc "The rule on the people the steps name: each is an active member of the organisation."
  @spec members([map()], String.t()) :: :ok | {:error, [problem(), ...]}
  def members(steps, org_id),
    do: steps |> each(&if(is_map_key(&1["config"], "user_id"), do: member_problem(&1["config"]["user_id"], org_id))) |> result()

  defp member_problem(user_id, org_id) do
    case ActiveMember.resolve(user_id, org_id) do
      {:ok, _member} -> nil
      {:error, :not_authorized} -> :not_a_member
      {:error, _unresolvable} -> :member_not_checked
    end
  end

  defp org_id(changeset) do
    case Ash.Changeset.get_attribute(changeset, :org_id) do
      %Ash.NotLoaded{} -> changeset.data |> Ash.load!([:org_id], reuse_values?: true, authorize?: false) |> Map.get(:org_id) |> to_string()
      org_id -> to_string(org_id)
    end
  end

  # Steps are judged when they are written, and again when the resource their fields belong to changes. Steps that a save made
  # from a list of actions are not judged here: `SavedCheck` and `NonPiiPredicates` judged the list, and what was stored
  # with the workflow before is left alone there.
  defp judged?(changeset),
    do: Ash.Changeset.changing_attribute?(changeset, :steps) or Ash.Changeset.changing_attribute?(changeset, :resource_key)

  @doc "A problem as a sentence."
  @spec message(problem()) :: String.t()
  def message(%{step: nil, reason: reason}), do: "the steps are refused: #{reason}"
  def message(%{step: step, reason: reason}), do: "step #{step} is refused: #{reason}"

  @doc "Every rule. `resource_key` is the resource the workflow's fields belong to."
  @spec check(term(), String.t() | nil) :: :ok | {:error, [problem(), ...]}
  def check(steps, resource_key) do
    with :ok <- shape(steps), do: steps |> contents(resource_key) |> result()
  end

  @doc "The rules on the steps themselves: keys, kinds, outcomes, paths and limits."
  @spec shape(term()) :: :ok | {:error, [problem(), ...]}
  def shape(steps) when is_list(steps) do
    cond do
      steps == [] -> refuse(:no_steps)
      length(steps) > @max_steps -> refuse(:too_many_steps)
      true -> with :ok <- steps |> each(&step_problem/1) |> result(), do: paths(steps)
    end
  end

  def shape(_not_a_list), do: refuse(:invalid_steps)

  defp refuse(reason), do: {:error, [%{step: nil, reason: reason}]}

  defp result([]), do: :ok
  defp result(problems), do: {:error, problems}

  # One problem for each step that has one.
  defp each(steps, judge) do
    for {step, position} <- Enum.with_index(steps, 1), reason = judge.(step), do: %{step: position, reason: reason}
  end

  # ── one step ────────────────────────────────────────────────────────────────────────────────────────────────────

  defp step_problem(%{"key" => key, "kind" => kind, "config" => %{} = config, "outcomes" => outcomes} = step) when is_list(outcomes) do
    cond do
      not (is_binary(key) and key =~ @key) or key in Steps.ends() -> :invalid_key
      kind not in Steps.kinds() -> :unknown_kind
      Map.keys(step) -- ["key", "kind", "title", "config", "outcomes"] != [] -> :unknown_field
      not text?(step["title"], 200) -> :invalid_title
      reason = config_problem(kind, config) -> reason
      true -> outcomes_problem(kind, config, outcomes)
    end
  end

  defp step_problem(_not_a_step), do: :invalid_step

  defp text?(nil, _max), do: true
  defp text?(text, max), do: is_binary(text) and String.valid?(text) and String.length(text) <= max

  defp config_problem("actions", %{"actions" => actions} = config) when is_list(actions) and map_size(config) == 1 do
    cond do
      length(actions) > @max_actions -> :too_many_actions
      not Enum.all?(actions, &is_map/1) -> :invalid_actions
      true -> nil
    end
  end

  defp config_problem("condition", %{"conditions" => [_ | _] = conditions} = config) when map_size(config) == 1,
    do: if(not Condition.valid?(conditions), do: :invalid_conditions)

  defp config_problem("wait", %{"mode" => "for", "minutes" => minutes} = config) when map_size(config) == 2, do: minutes_problem(minutes)

  defp config_problem("wait", %{"mode" => "until", "attribute" => attribute} = config) when map_size(config) == 2,
    do: if(not is_binary(attribute) or attribute == "", do: :invalid_config)

  defp config_problem("wait", %{"mode" => "event", "event" => event, "timeout_minutes" => minutes} = config)
       when map_size(config) == 3 and event in @events,
       do: minutes_problem(minutes)

  defp config_problem("person", config) do
    {who, timeout} = Map.split(config, ["role", "user_id"])

    cond do
      not one_person?(who) -> :invalid_person
      timeout == %{} -> nil
      Map.keys(timeout) == ["timeout_minutes"] -> minutes_problem(timeout["timeout_minutes"])
      true -> :invalid_config
    end
  end

  defp config_problem("email", %{"subject" => subject, "text" => text} = config) when map_size(config) == 2 do
    cond do
      not written?(subject) or subject =~ ~r/[\r\n]/ -> :invalid_subject
      not written?(text) -> :invalid_text
      String.length(subject) > @max_subject -> :subject_too_long
      String.length(text) > @max_text -> :text_too_long
      true -> nil
    end
  end

  defp config_problem(_kind, _config), do: :invalid_config

  defp written?(text), do: is_binary(text) and String.valid?(text) and String.trim(text) != ""

  defp one_person?(%{"role" => role} = who) when map_size(who) == 1, do: role in @roles
  defp one_person?(%{"user_id" => id} = who) when map_size(who) == 1, do: is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id))
  defp one_person?(_neither_or_both), do: false

  defp minutes_problem(minutes) when is_integer(minutes) and minutes > @max_minutes, do: :wait_too_long
  defp minutes_problem(minutes) when is_integer(minutes) and minutes > 0, do: nil
  defp minutes_problem(_minutes), do: :invalid_minutes

  # ── its outcomes ────────────────────────────────────────────────────────────────────────────────────────────────

  defp outcomes_problem(kind, config, outcomes) do
    keys = Enum.map(outcomes, &outcome_key/1)

    cond do
      nil in keys -> :invalid_outcome
      Enum.uniq(keys) != keys -> :duplicate_outcome
      Enum.any?(outcomes, &(&1["second_person"] && (not is_map_key(config, "role") or &1["key"] == "timeout"))) -> :invalid_second_person
      true -> keys_problem(kind, config, Enum.sort(keys))
    end
  end

  defp outcome_key(%{"key" => key, "to" => to} = outcome) when is_binary(key) and is_binary(to) do
    if key =~ @key and text?(outcome["label"], 80) and is_boolean(Map.get(outcome, "second_person", false)) and Map.keys(outcome) -- ["key", "label", "to", "second_person"] == [], do: key
  end

  defp outcome_key(_not_an_outcome), do: nil

  defp keys_problem("wait", %{"mode" => "event"}, keys), do: if(keys != ["done", "timeout"], do: :wrong_outcomes)
  defp keys_problem("wait", _config, keys), do: if(keys != ["done"], do: :wrong_outcomes)

  defp keys_problem("person", config, keys) do
    choices = keys -- ["timeout"]

    cond do
      choices == [] -> :no_choice
      length(choices) > @max_choices -> :too_many_choices
      "timeout" in keys != is_map_key(config, "timeout_minutes") -> :wrong_outcomes
      true -> nil
    end
  end

  defp keys_problem(kind, _config, keys), do: if(keys != @fixed_outcomes[kind], do: :wrong_outcomes)

  # ── the paths between steps ─────────────────────────────────────────────────────────────────────────────────────

  defp paths(steps) do
    keys = Enum.map(steps, & &1["key"])
    leads = Map.new(steps, &{&1["key"], for(outcome <- &1["outcomes"], outcome["to"] not in Steps.ends(), uniq: true, do: outcome["to"])})

    cond do
      Enum.uniq(keys) != keys ->
        steps |> each(&if(Enum.count(keys, fn key -> key == &1["key"] end) > 1, do: :duplicate_key)) |> result()

      Enum.any?(leads, fn {_key, to} -> to -- keys != [] end) ->
        steps |> each(&if(leads[&1["key"]] -- keys != [], do: :unknown_target)) |> result()

      true ->
        reached = reach(leads, [hd(keys)], %{})
        idle = Map.drop(leads, for(step <- steps, step["kind"] in ["wait", "person"], do: step["key"]))

        steps
        |> each(fn %{"key" => key} ->
          cond do
            not is_map_key(reached, key) -> :unreachable
            is_map_key(reach(idle, Map.get(idle, key, []), %{}), key) -> :loop_without_wait
            true -> nil
          end
        end)
        |> result()
    end
  end

  # Every step reachable from `keys` over `leads`, as the keys of a map. A step missing from `leads` stops the walk and is not reached.
  defp reach(_leads, [], seen), do: seen

  defp reach(leads, [key | rest], seen) do
    if is_map_key(seen, key) or not is_map_key(leads, key),
      do: reach(leads, rest, seen),
      else: reach(leads, leads[key] ++ rest, Map.put(seen, key, true))
  end

  # ── what the steps do ───────────────────────────────────────────────────────────────────────────────────────────

  defp contents(steps, resource_key) do
    each(steps, fn step ->
      cond do
        step["kind"] == "actions" and SavedCheck.refused(step["config"]["actions"], resource_key) != [] -> :action_refused
        Steps.Unfold.escalates?(step) -> :escalation_in_steps
        NonPiiPredicates.check_steps([step], resource_key) != :ok -> :field_not_eligible
        step["config"]["mode"] == "until" and not date?(step["config"]["attribute"], resource_key) -> :field_not_a_date
        needs_mount?(step) and Emails.mount_of(resource_key) == nil -> :not_a_contact
        step["config"]["event"] == "replied" -> if(not Emails.replies?(), do: :replies_not_read)
        step["config"]["mode"] == "event" and not sends?(resource_key, step["config"]["event"]) -> :resource_sends_no_events
        Enum.any?(step["outcomes"], & &1["second_person"]) and not Samen.Approvals.configured?() -> :approvals_not_configured
        true -> nil
      end
    end)
  end

  defp needs_mount?(%{"kind" => kind, "config" => config}), do: kind == "email" or config["event"] == "replied"

  defp sends?(resource_key, event) do
    case Samen.Suite.Names.resolve(resource_key) do
      {:ok, resource} -> Samen.Automation.EventSources.sends?(resource, event)
      _unknown -> false
    end
  end

  @dates [Ash.Type.Date, Ash.Type.DateTime, Ash.Type.UtcDatetime, Ash.Type.UtcDatetimeUsec, Ash.Type.NaiveDatetime]

  @doc "Whether the field `name` of a resource holds a date or a time, so that a step can wait for it."
  @spec date?(term(), term()) :: boolean()
  def date?(name, resource_key) do
    with {:ok, resource} <- Samen.Suite.Names.resolve(resource_key),
         %{type: type} <- Ash.Resource.Info.attribute(resource, name) do
      type in @dates
    else
      _unknown -> false
    end
  end
end
