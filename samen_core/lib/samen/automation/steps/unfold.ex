defmodule Samen.Automation.Steps.Unfold do
  @moduledoc false
  # An `escalate` action as the steps it stands for (ADR-061 D37): the other actions of its step, then a wait until the deadline,
  # then a notice to each person of its chain with the waits between them.
  #
  # In a list of actions the actions beside an escalation run at once, wherever it stands in the list, and only the notice
  # comes later. So they come first here. A notice that cannot be delivered does not keep the next person of the chain from hearing.
  # Two escalations of one step are one, as they always were: the people of the first, at the deadline of the last.
  #
  # A list of actions keeps its escalation, which the release before runs. `of_list?/2` says whether steps are what such a list stands for.

  alias Samen.Automation.Steps

  @default_chain [%{"after_minutes" => 0, "recipient" => "org", "channel" => "in_app"}]

  @doc "Whether a step opens an escalation."
  @spec escalates?(map()) :: boolean()
  def escalates?(%{"kind" => "actions", "config" => %{"actions" => actions}}) when is_list(actions), do: Enum.any?(actions, &escalation?/1)
  def escalates?(_step), do: false

  @doc """
  The steps with every escalation unfolded; the same steps when there is none. `{:error, reason}` changes nothing:

    * `:goes_on` - after the step with the escalation the workflow goes on to another one. The escalation runs beside it, and a wait
      in its place would hold it up;
    * `:invalid_escalation` - its settings are none that an escalation can run with;
    * another reason of `Samen.Automation.Steps.Validate`, for a deadline of more than a year or too many steps.
  """
  @spec steps([map()]) :: {:ok, [map()]} | {:error, atom()}
  def steps(steps) do
    if Enum.any?(steps, &escalates?/1) do
      with {:ok, unfolded} <- each(steps, Enum.map(steps, & &1["key"]), []), :ok <- shape(unfolded), do: {:ok, unfolded}
    else
      {:ok, steps}
    end
  end

  @doc "Whether `steps` are what the list `actions` stands for once its escalation is unfolded. Titles are the author's own and do not count."
  @spec of_list?(term(), term()) :: boolean()
  def of_list?([%{"key" => key} | _] = steps, actions) when is_list(actions) do
    with {:ok, %{steps: [step]}} <- Steps.from_flat(%{actions: actions}), true <- escalates?(step), {:ok, unfolded} <- steps([%{step | "key" => key}]) do
      Enum.map(unfolded, &Map.delete(&1, "title")) == Enum.map(steps, &Map.delete(&1, "title"))
    else
      _another_list -> false
    end
  end

  def of_list?(_steps, _actions), do: false

  defp shape(steps) do
    with {:error, [%{reason: reason} | _]} <- Steps.Validate.shape(steps), do: {:error, reason}
  end

  defp each([], _keys, done), do: {:ok, done |> Enum.reverse() |> Enum.concat()}

  defp each([step | rest], keys, done) do
    if escalates?(step) do
      with {:ok, own} <- one(step, keys), do: each(rest, Enum.uniq(keys ++ Enum.map(own, & &1["key"])), [own | done])
    else
      each(rest, keys, [[step] | done])
    end
  end

  defp one(%{"config" => %{"actions" => actions}, "outcomes" => outcomes} = step, keys) do
    {escalations, others} = Enum.split_with(actions, &escalation?/1)
    to = Map.new(outcomes, &{&1["key"], &1["to"]})

    cond do
      to["ok"] != "end" ->
        {:error, :goes_on}

      stations = stations(List.first(escalations)["chain"], List.last(escalations)["deadline_minutes"]) ->
        first = if others == [], do: [], else: [%{"kind" => "actions", "title" => step["title"], "config" => %{"actions" => others}}]
        {:ok, (first ++ stations) |> named(step["key"], keys) |> linked(to["failed"])}

      true ->
        {:error, :invalid_escalation}
    end
  end

  defp escalation?(action), do: is_map(action) and (action["kind"] || action[:kind]) in ["escalate", :escalate]

  # The steps without keys and outcomes: for each person of the chain a wait, unless the moment is there already, and the notice.
  defp stations(chain, minutes) when is_integer(minutes) and minutes >= 0 do
    chain = if chain in [nil, []], do: @default_chain, else: chain

    if is_list(chain) and Enum.all?(chain, &is_map/1) do
      {stations, _due} =
        chain
        |> Enum.with_index()
        |> Enum.flat_map_reduce(0, fn {person, at}, now ->
          # The first person hears at the deadline, the next ones so long after it.
          due = max(now, minutes + if(at == 0, do: 0, else: after_minutes(person)))
          wait = if due > now, do: [%{"kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => due - now}}], else: []
          title = if length(chain) == 1, do: "Escalation", else: "Escalation #{at + 1}"
          {wait ++ [%{"kind" => "actions", "title" => title, "config" => %{"actions" => [notice(person)]}, "station" => true}], due}
        end)

      stations
    end
  end

  defp stations(_chain, _no_deadline), do: nil

  defp after_minutes(%{"after_minutes" => minutes}) when is_number(minutes), do: ceil(minutes)
  defp after_minutes(_person), do: 0

  # The type of the event is the escalation's, so whoever turned those notices off does not get them again.
  defp notice(person) do
    recipient = if is_binary(person["recipient"]), do: person["recipient"], else: "org"
    notice = %{"kind" => "notify", "recipient" => recipient, "event_type" => "escalation_step"}
    if person["channel"] == "email", do: Map.put(notice, "channel", "email"), else: notice
  end

  # Other steps lead to the step that is unfolded, so the first of its steps has its key.
  defp named([first | rest], key, keys) do
    {rest, _keys} =
      Enum.map_reduce(rest, keys, fn step, keys ->
        base = if step["kind"] == "wait", do: "wait", else: "notice"
        free = Enum.find(Stream.map(Stream.iterate(1, &(&1 + 1)), &"#{base}_#{&1}"), &(&1 not in keys))
        {Map.put(step, "key", free), [free | keys]}
      end)

    [Map.put(first, "key", key) | rest]
  end

  defp linked(steps, failed) do
    steps
    |> Enum.zip(Enum.drop(steps, 1) ++ [nil])
    |> Enum.map(fn {step, next} ->
      to = if next, do: next["key"], else: "end"
      step |> Map.delete("station") |> Map.put("outcomes", for({key, to} <- ways(step, to, next, failed), do: %{"key" => key, "label" => nil, "to" => to}))
    end)
  end

  defp ways(%{"kind" => "wait"}, to, _next, _failed), do: [{"done", to}]
  # The next person hears also when this one could not be told.
  defp ways(%{"station" => true}, to, next, _failed) when next != nil, do: [{"ok", to}, {"failed", to}]
  defp ways(_actions, to, _next, failed), do: [{"ok", to}, {"failed", failed}]
end
