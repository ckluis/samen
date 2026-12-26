defmodule Samen.Web.Automation.Draft do
  @moduledoc false
  # What the workflow editor holds while somebody edits: the text of every field, for the trigger, the conditions and each
  # step. Pure: it reads and writes nothing, and it judges nothing (`Samen.Web.Automation.Problems` does).
  #
  # `open/1` makes the draft of a stored workflow, with what was opened beside it. `from_params/2` takes the posted form.
  # `attrs/2` gives what a save has to write.
  #
  # ## Nothing is lost between opening and saving
  #
  # Every condition and action of a draft names the stored one it came from (`"ref"`). `attrs/2` changes in that one only the
  # fields whose text was changed, so a setting this editor does not know, a number, or the address of a webhook stays as it is
  # stored. A field of the workflow that was not changed is not written at all.
  #
  # ## A field that is no longer available
  #
  # A stored field that a workflow may not use any more has the value `unavailable/0` in the form, so its name is not in the
  # page; a posted `unavailable/0` means the field as it was.

  alias Samen.Automation.{Definition, Steps}
  alias Samen.Web.Automation.ActionForm

  @trigger ["name", "trigger_kind", "resource_key", "event", "schedule_cron"]
  @attributes %{"name" => :name, "trigger_kind" => :trigger_kind, "resource_key" => :resource_key, "event" => :event, "schedule_cron" => :schedule_cron, "conditions" => :conditions, "steps" => :steps}
  @step ["key", "ref", "kind", "title", "mode", "amount", "unit", "attribute", "event", "who", "subject", "text"]
  @condition ["ref", "attribute", "op", "values"]
  @choice ["key", "label", "to", "second_person"]
  @units [{"days", 1440}, {"hours", 60}, {"minutes", 1}]
  @rows 200
  @unavailable "?"

  @type t :: %{String.t() => term()}
  @type opened :: %{
          state: :new | :ok | :two_versions | :invalid_actions,
          version: String.t() | nil,
          fields: %{String.t() => term()},
          steps: [map()]
        }

  @doc "The value a form shows for a stored field that is not available any more."
  @spec unavailable() :: String.t()
  def unavailable, do: @unavailable

  # ── a stored workflow, as a draft ───────────────────────────────────────────────────────────────────────────────

  @doc "The draft of a workflow, or of a new one for `nil`, and what was opened."
  @spec open(map() | nil) :: {t(), opened()}
  def open(nil) do
    draft = %{"name" => "", "trigger_kind" => "resource_event", "resource_key" => "", "event" => "", "schedule_cron" => "", "conditions" => [], "steps" => [blank_step("s1", "end")]}
    {draft, %{state: :new, version: nil, fields: %{}, steps: []}}
  end

  def open(workflow) do
    {state, steps} =
      case Steps.of_workflow(workflow) do
        # An escalation is shown as the wait and the notice a save makes of it.
        {:ok, steps} -> with({:error, _it_stays} <- Steps.Unfold.steps(steps), do: {:ok, steps})
        # The steps are what the list of actions stood for before another release changed it.
        {:error, :two_versions} -> {:two_versions, workflow.steps}
        {:error, reason} -> {reason, []}
      end

    fields = Map.put(Map.new(@trigger, &{&1, stored(workflow, &1)}), "conditions", List.wrap(Definition.flat(workflow)["conditions"]))
    opened = %{state: state, version: Definition.version(workflow), fields: fields, steps: steps}
    {draft_of(opened), opened}
  end

  defp stored(workflow, "trigger_kind"), do: to_string(workflow.trigger_kind)
  defp stored(workflow, "event"), do: workflow.event && to_string(workflow.event)
  defp stored(workflow, name), do: Map.get(workflow, @attributes[name])

  defp draft_of(%{fields: fields, steps: steps}) do
    cards = if steps == [], do: [blank_step("s1", "end")], else: Enum.map(steps, &card/1)

    fields
    |> Map.new(fn {name, value} -> {name, value || ""} end)
    |> Map.merge(%{"conditions" => conditions(fields["conditions"], "w"), "steps" => cards})
  end

  defp card(%{"key" => key, "kind" => kind, "config" => config, "outcomes" => outcomes} = step) do
    limit = config["minutes"] || config["timeout_minutes"]

    blank_step(key, "end")
    |> Map.merge(%{"ref" => key, "kind" => kind, "title" => step["title"] || "", "to" => Map.new(outcomes, &{&1["key"], &1["to"]})})
    |> Map.merge(amount(limit))
    |> Map.merge(%{"mode" => config["mode"] || "for", "attribute" => config["attribute"] || "", "event" => config["event"] || "updated", "who" => who(config)})
    |> Map.merge(%{"subject" => ActionForm.typed(config["subject"]) || "", "text" => shown_text(config["text"])})
    |> Map.merge(%{
      "actions" => for({action, at} <- Enum.with_index(List.wrap(config["actions"])), do: action |> ActionForm.shown() |> Map.put("ref", "#{key}/#{at}")),
      "conditions" => conditions(config["conditions"], key),
      "choices" => if(kind == "person", do: for(%{"key" => choice} = outcome <- outcomes, choice != "timeout", do: choice(outcome)), else: [])
    })
  end

  # A browser posts a text with the line ends of this form.
  defp shown_text(text), do: (ActionForm.typed(text) || "") |> String.replace("\r\n", "\n")

  defp who(%{"user_id" => id}), do: "user:#{id}"
  defp who(%{"role" => role}), do: "role:#{role}"
  defp who(_nobody), do: "role:admin"

  defp choice(outcome),
    do: %{"key" => outcome["key"], "label" => outcome["label"] || "", "to" => outcome["to"], "second_person" => if(outcome["second_person"], do: "true", else: "false")}

  defp conditions(list, owner), do: for({condition, at} <- Enum.with_index(List.wrap(list)), do: condition |> condition_shown() |> Map.put("ref", "#{owner}/#{at}"))

  defp condition_shown(%{} = condition),
    do: %{"attribute" => ActionForm.typed(condition["attribute"]) || "", "op" => ActionForm.typed(condition["op"]) || "eq", "values" => condition["values"] |> List.wrap() |> Enum.map_join("\n", &(ActionForm.typed(&1) || ""))}

  defp condition_shown(_not_a_condition), do: %{"attribute" => "", "op" => "eq", "values" => ""}

  defp amount(minutes) when is_integer(minutes) and minutes > 0 do
    {unit, size} = Enum.find(@units, fn {_unit, size} -> rem(minutes, size) == 0 end)
    %{"amount" => to_string(div(minutes, size)), "unit" => unit}
  end

  defp amount(other), do: %{"amount" => ActionForm.typed(other) || "", "unit" => "minutes"}

  defp blank_step(key, to) do
    %{
      "key" => key,
      "ref" => "",
      "kind" => "actions",
      "title" => "",
      "mode" => "for",
      "amount" => "",
      "unit" => "hours",
      "attribute" => "",
      "event" => "updated",
      "who" => "role:admin",
      "subject" => "",
      "text" => "",
      "to" => %{"ok" => to, "failed" => "end_failed"},
      "actions" => [],
      "conditions" => [],
      "choices" => []
    }
  end

  # ── a posted form ───────────────────────────────────────────────────────────────────────────────────────────────

  @doc """
  The draft with what the form posted. Only the fields a draft has are read, each as text. What the form does not show (the
  settings of another kind) stays as `draft` has it, and so does a list the form did not post; a list it posted empty is empty.
  """
  @spec from_params(t(), term()) :: t()
  def from_params(draft, %{} = params) do
    draft
    |> Map.merge(texts(params, @trigger))
    |> posted(params, "conditions", &condition_row/2)
    |> posted(params, "steps", fn row, _at -> step_row(row, Enum.find(draft["steps"], &(&1["key"] == row["key"])) || blank_step("", "")) end)
    |> update_in(["steps"], &named/1)
  end

  def from_params(draft, _no_form), do: draft

  defp texts(params, names), do: for({name, value} <- Map.take(params, names), is_binary(value), String.valid?(value), into: %{}, do: {name, String.replace(value, "\r\n", "\n")})

  # The rows of a list under `name`, in the order of their numbers. The form posts one entry `"_"` with every list it shows.
  defp posted(into, params, name, row) do
    case params[name] do
      %{} = rows ->
        before = into[name]

        numbered = for {at, %{} = posted} <- rows, {at, ""} <- [Integer.parse(at)], do: {at, posted}
        rows = for {at, posted} <- numbered |> Enum.sort_by(&elem(&1, 0)) |> Enum.take(@rows), do: row.(posted, if(at >= 0, do: Enum.at(before, at)))
        Map.put(into, name, rows)

      _not_shown ->
        into
    end
  end

  @doc """
  The draft without the stored actions and conditions it came from, for a form that was filled in on a version that is not known
  any more: what is stored now under the same number may be somebody else's.
  """
  @spec forget(t()) :: t()
  def forget(draft) do
    new = fn rows -> Enum.map(rows, &Map.put(&1, "ref", "")) end
    cards = for card <- new.(draft["steps"]), do: %{card | "actions" => new.(card["actions"]), "conditions" => new.(card["conditions"])}
    %{draft | "conditions" => new.(draft["conditions"]), "steps" => cards}
  end

  defp condition_row(row, before), do: Map.merge(blank_condition(), texts(row, @condition)) |> as_it_was(before)

  defp step_row(row, before) do
    typed = texts(row, @step)
    kind = typed["kind"] || before["kind"]
    to = Map.merge(before["to"], if(is_map(row["to"]), do: texts(row["to"], Map.keys(row["to"])), else: %{}))

    before
    |> Map.merge(typed)
    |> as_it_was(before)
    |> Map.put("to", to)
    |> posted(row, "conditions", &condition_row/2)
    |> posted(row, "choices", fn choice, _before -> Map.merge(blank_choice(""), texts(choice, @choice)) end)
    |> posted(row, "actions", &action_row/2)
    |> kind_changed(before["kind"], kind)
  end

  defp as_it_was(%{"attribute" => @unavailable} = row, before), do: Map.put(row, "attribute", (before || %{})["attribute"] || "")
  defp as_it_was(row, _before), do: row

  # A setting that the kind before has as well stays as it was typed; what nobody typed is the default of the new kind.
  defp action_row(row, before) do
    kind = texts(row, ["kind"])["kind"] || "notify"
    untyped = if before && before["kind"] != kind, do: ActionForm.params(before["kind"]), else: %{}
    typed = row |> texts(Enum.map(ActionForm.fields(kind), & &1.name)) |> Map.reject(fn {name, value} -> untyped[name] == value end)
    kind |> ActionForm.params(typed) |> Map.put("ref", texts(row, ["ref"])["ref"] || "")
  end

  # Two cards never share a key, and none is without one.
  defp named(cards) do
    {named, _keys} =
      Enum.map_reduce(cards, [], fn card, keys ->
        key = if card["key"] in ["" | keys], do: free("s", Enum.map(cards, & &1["key"]) ++ keys), else: card["key"]
        {%{card | "key" => key}, [key | keys]}
      end)

    named
  end

  # A step of another kind goes on where the step went on; its other ways out begin at the ends.
  defp kind_changed(card, kind, kind), do: card

  defp kind_changed(card, before, kind) do
    onward = onward(%{card | "kind" => before})

    case kind do
      "actions" -> put_to(card, %{"ok" => onward, "failed" => "end_failed"})
      "condition" -> card |> put_to(%{"true" => onward, "false" => "end"}) |> with_rows("conditions", [blank_condition()])
      "wait" -> put_to(card, %{"done" => onward, "timeout" => "end"})
      "person" -> card |> put_to(%{"timeout" => "end"}) |> Map.merge(%{"choices" => [blank_choice("yes", "Yes", onward), blank_choice("no", "No", "end")], "amount" => ""})
      "email" -> put_to(card, %{"sent" => onward, "replied" => "end", "refused" => "end_failed", "unknown" => "end_failed"})
      _unknown -> card
    end
  end

  defp put_to(card, to), do: %{card | "to" => to}
  defp with_rows(card, name, rows), do: if(card[name] == [], do: %{card | name => rows}, else: card)

  # ── ways out ────────────────────────────────────────────────────────────────────────────────────────────────────

  @doc "The ways out of a card, in the order the page shows them: the key of each and where it leads."
  @spec outcomes(map()) :: [{String.t(), String.t()}]
  def outcomes(%{"kind" => "person"} = card) do
    timeout = if String.trim(card["amount"]) == "", do: [], else: [{"timeout", card["to"]["timeout"] || "end"}]
    Enum.map(card["choices"], &{&1["key"], &1["to"]}) ++ timeout
  end

  def outcomes(card), do: for(key <- fixed(card), do: {key, card["to"][key] || if(key == "timeout", do: "end", else: "")})

  defp fixed(%{"kind" => "condition"}), do: ["true", "false"]
  defp fixed(%{"kind" => "wait", "mode" => "event"}), do: ["done", "timeout"]
  defp fixed(%{"kind" => "wait"}), do: ["done"]
  defp fixed(%{"kind" => "email"}), do: ["sent", "replied", "refused", "unknown"]
  defp fixed(_actions), do: ["ok", "failed"]

  # Where a run goes on after the step when all goes well.
  defp onward(card) do
    case outcomes(card) do
      [{_key, to} | _] -> to
      [] -> "end"
    end
  end

  # ── changing the list ───────────────────────────────────────────────────────────────────────────────────────────

  @doc "Add a step on the way out `outcome` of the step `after_key`: it goes on where that led. Returns the key of the new step."
  @spec add_step(t(), String.t(), String.t()) :: {:ok, t(), String.t()} | {:error, :unknown_step}
  def add_step(draft, after_key, outcome) do
    with %{} = card <- step(draft, after_key),
         {_outcome, to} <- List.keyfind(outcomes(card), outcome, 0) do
      key = free("s", Enum.map(draft["steps"], & &1["key"]))
      at = Enum.find_index(draft["steps"], &(&1["key"] == after_key)) + 1
      draft = draft |> lead(after_key, outcome, key) |> update_in(["steps"], &List.insert_at(&1, at, blank_step(key, to)))
      {:ok, draft, key}
    else
      nil -> {:error, :unknown_step}
    end
  end

  @doc """
  Remove a step. What led to it leads to where it went on. When it had several ways out to different places, that is for the
  author to say: what led to it is left open. The last step stays.
  """
  @spec remove_step(t(), String.t()) :: {:ok, t()} | {:error, :unknown_step | :last_step}
  def remove_step(%{"steps" => cards} = draft, key) do
    case step(draft, key) do
      nil -> {:error, :unknown_step}
      _only when length(cards) == 1 -> {:error, :last_step}
      card -> {:ok, removed(draft, card)}
    end
  end

  defp removed(%{"steps" => cards} = draft, %{"key" => key} = card) do
    to = continuation(card)
    rest = Enum.reject(cards, &(&1["key"] == key))
    # A run begins at the first card, so the way on from a removed first step becomes the first one.
    rest = if hd(cards)["key"] == key, do: Enum.sort_by(rest, &(&1["key"] != to)), else: rest
    turn = fn target -> if target == key, do: to, else: target end

    %{
      draft
      | "steps" =>
          Enum.map(rest, fn card ->
            %{card | "to" => Map.new(card["to"], fn {out, target} -> {out, turn.(target)} end), "choices" => Enum.map(card["choices"], &Map.update!(&1, "to", turn))}
          end)
    }
  end

  defp continuation(%{"key" => key, "kind" => "actions"} = card), do: if(onward(card) == key, do: "end", else: onward(card))

  defp continuation(%{"key" => key} = card) do
    case card |> outcomes() |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> List.delete(key) do
      [] -> "end"
      [to] -> to
      _several -> ""
    end
  end

  @doc "Move a card one place `\"up\"` or `\"down\"`. A run begins at the first card; where the steps lead is not changed."
  @spec move_step(t(), String.t(), String.t()) :: {:ok, t()} | {:error, :unknown_step | :at_the_edge}
  def move_step(%{"steps" => cards} = draft, key, direction) do
    at = Enum.find_index(cards, &(&1["key"] == key))
    to = at && if(direction == "up", do: at - 1, else: at + 1)

    cond do
      is_nil(at) -> {:error, :unknown_step}
      to < 0 or to >= length(cards) -> {:error, :at_the_edge}
      true -> {:ok, %{draft | "steps" => Enum.slide(cards, at, to)}}
    end
  end

  @doc """
  Add an empty row to a list: the `"conditions"` of the workflow when `key` is `nil`, or the `"conditions"`, `"actions"` or
  `"choices"` of a step.
  """
  @spec add_row(t(), String.t() | nil, String.t()) :: {:ok, t()} | {:error, :unknown_step}
  def add_row(draft, key, list), do: rows(draft, key, list, &(&1 ++ [blank_row(list, &1)]))

  @doc "Remove the row at `index` (from 0) of a list."
  @spec remove_row(t(), String.t() | nil, String.t(), integer()) :: {:ok, t()} | {:error, :unknown_step}
  def remove_row(draft, key, list, index), do: rows(draft, key, list, &if(index >= 0, do: List.delete_at(&1, index), else: &1))

  defp rows(draft, nil, "conditions", change), do: {:ok, Map.update!(draft, "conditions", change)}

  defp rows(draft, key, list, change) when list in ["conditions", "actions", "choices"] do
    if step(draft, key), do: {:ok, change(draft, key, &Map.update!(&1, list, change))}, else: {:error, :unknown_step}
  end

  defp rows(_draft, _key, _list, _change), do: {:error, :unknown_step}

  defp blank_row("conditions", _rows), do: blank_condition()
  defp blank_row("actions", _rows), do: Map.put(ActionForm.params("notify"), "ref", "")
  defp blank_row("choices", rows), do: blank_choice(free("choice_", Enum.map(rows, & &1["key"])))

  defp blank_condition, do: %{"ref" => "", "attribute" => "", "op" => "eq", "values" => ""}
  defp blank_choice(key, label \\ "", to \\ "end"), do: %{"key" => key, "label" => label, "to" => to, "second_person" => "false"}

  @doc "The card with this key."
  @spec step(t(), term()) :: map() | nil
  def step(draft, key), do: Enum.find(draft["steps"], &(&1["key"] == key))

  defp change(draft, key, fun), do: update_in(draft["steps"], &Enum.map(&1, fn card -> if card["key"] == key, do: fun.(card), else: card end))

  defp lead(draft, key, outcome, to) do
    change(draft, key, fn
      %{"kind" => "person"} = card when outcome != "timeout" ->
        %{card | "choices" => Enum.map(card["choices"], &if(&1["key"] == outcome, do: %{&1 | "to" => to}, else: &1))}

      card ->
        put_in(card, ["to", outcome], to)
    end)
  end

  defp free(prefix, taken), do: Stream.iterate(1, &(&1 + 1)) |> Stream.map(&"#{prefix}#{&1}") |> Enum.find(&(&1 not in taken))

  # ── what a save writes ──────────────────────────────────────────────────────────────────────────────────────────

  @doc """
  The attributes a save has to write: for a workflow that was opened, only those that are not what was opened. The steps of a
  workflow that has two versions of them are always written, so that one is left.
  """
  @spec attrs(t(), opened()) :: map()
  def attrs(draft, %{state: :new} = opened) do
    for {name, value} <- built(draft, opened), into: %{}, do: {@attributes[name], value}
  end

  def attrs(draft, opened) do
    {now, before} = {built(draft, opened), built(draft_of(opened), opened)}
    changed = for {name, value} <- now, value != before[name], into: %{}, do: {@attributes[name], value}
    if opened.state == :two_versions and not is_map_key(changed, :steps), do: Map.put(changed, :actions, Steps.mirror(now["steps"])), else: changed
  end

  @doc "The fields, the conditions and the steps of the draft in the form a workflow stores them."
  @spec built(t(), opened()) :: %{String.t() => term()}
  def built(draft, opened) do
    @trigger
    |> Map.new(&{&1, field(draft[&1], opened.fields[&1])})
    |> Map.put("conditions", Enum.map(draft["conditions"], &condition(&1, opened)))
    |> Map.put("steps", Enum.map(draft["steps"], &built_step(&1, opened)))
  end

  # A text as it was typed, without the spaces around it; one that was not changed is exactly what is stored.
  defp field(typed, stored) when typed == stored or (typed == "" and is_nil(stored)), do: stored
  defp field(typed, _stored), do: blank(typed)

  defp blank(typed), do: with("" <- String.trim(typed), do: nil)

  defp built_step(card, opened) do
    before = Enum.find(opened.steps, &(&1["key"] == card["ref"] and &1["kind"] == card["kind"])) || %{"title" => nil, "config" => %{}, "outcomes" => []}

    Map.merge(before, %{
      "key" => card["key"],
      "kind" => card["kind"],
      "title" => field(card["title"], before["title"]),
      "config" => config(card, before["config"], opened),
      "outcomes" => ways(card, before["outcomes"])
    })
  end

  defp config(%{"kind" => "actions"} = card, _before, opened), do: %{"actions" => Enum.map(card["actions"], &action(&1, opened))}
  defp config(%{"kind" => "condition"} = card, _before, opened), do: %{"conditions" => Enum.map(card["conditions"], &condition(&1, opened))}
  defp config(%{"kind" => "wait", "mode" => "until"} = card, _before, _opened), do: %{"mode" => "until", "attribute" => card["attribute"]}
  defp config(%{"kind" => "wait", "mode" => "event"} = card, before, _opened), do: %{"mode" => "event", "event" => card["event"], "timeout_minutes" => minutes(card, before)}
  defp config(%{"kind" => "wait"} = card, before, _opened), do: %{"mode" => "for", "minutes" => minutes(card, before)}

  defp config(%{"kind" => "person"} = card, before, _opened) do
    who =
      case String.split(card["who"], ":", parts: 2) do
        ["user", id] -> %{"user_id" => id}
        ["role", role] -> %{"role" => role}
        _nobody -> %{}
      end

    if String.trim(card["amount"]) == "", do: who, else: Map.put(who, "timeout_minutes", minutes(card, before))
  end

  # A text that was not changed is exactly what is stored.
  defp config(%{"kind" => "email"} = card, before, _opened) do
    subject = if card["subject"] == before["subject"], do: card["subject"], else: String.trim(card["subject"])
    %{"subject" => subject, "text" => if(card["text"] == shown_text(before["text"]), do: before["text"] || "", else: card["text"])}
  end

  defp config(_unknown_kind, before, _opened), do: before

  # A number of minutes, or what was typed when it is no number; the save then refuses it.
  defp minutes(card, before) do
    stored = before["minutes"] || before["timeout_minutes"]
    {_unit, size} = List.keyfind(@units, card["unit"], 0, {"minutes", 1})

    if stored != nil and Map.take(card, ["amount", "unit"]) == amount(stored) do
      stored
    else
      case Integer.parse(String.trim(card["amount"])) do
        {number, ""} -> number * size
        _no_number -> card["amount"]
      end
    end
  end

  defp ways(card, before) do
    wanted = outcomes(card)
    order = Enum.filter(Enum.map(before, & &1["key"]), &List.keymember?(wanted, &1, 0))

    for key <- Enum.uniq(order ++ Enum.map(wanted, &elem(&1, 0))) do
      {^key, to} = List.keyfind(wanted, key, 0)
      way = Map.put(Enum.find(before, %{"key" => key, "label" => nil}, &(&1["key"] == key)), "to", to)
      choice = if card["kind"] == "person", do: Enum.find(card["choices"], &(&1["key"] == key))
      if choice, do: said(way, choice), else: way
    end
  end

  defp said(way, choice) do
    way = if choice["label"] == (way["label"] || ""), do: way, else: Map.put(way, "label", blank(choice["label"]))
    second? = choice["second_person"] == "true"
    if second? == (way["second_person"] == true), do: way, else: if(second?, do: Map.put(way, "second_person", true), else: Map.delete(way, "second_person"))
  end

  defp action(row, opened) do
    case origin(row, opened, "actions") do
      nil -> ActionForm.build(row)
      stored -> ActionForm.merge(stored, row)
    end
  end

  @without_values ["is_nil", "not_nil", "changed"]

  @doc "Whether a condition with this operator compares with values."
  @spec values?(String.t()) :: boolean()
  def values?(op), do: op not in @without_values

  defp condition(row, opened) do
    stored = origin(row, opened, "conditions")
    shown = condition_shown(stored)

    cond do
      is_nil(stored) -> %{"attribute" => row["attribute"], "op" => row["op"], "values" => if(values?(row["op"]), do: lines(row["values"], []), else: [])}
      Map.take(row, ["attribute", "op", "values"]) == shown -> stored
      true -> changed_condition(stored, shown, row)
    end
  end

  defp changed_condition(stored, shown, row) do
    stored = for name <- ["attribute", "op"], row[name] != shown[name], into: stored, do: {name, row[name]}

    cond do
      not values?(row["op"]) and row["op"] != shown["op"] -> Map.put(stored, "values", [])
      row["values"] == shown["values"] -> stored
      true -> Map.put(stored, "values", lines(row["values"], List.wrap(stored["values"])))
    end
  end

  # One value on each line. A line that still reads as a stored value is that value, which need not be a text.
  defp lines(text, stored) do
    for line <- String.split(text, "\n"), line = String.trim(line), line != "", do: Enum.find(stored, line, &(ActionForm.typed(&1) == line))
  end

  @doc "The stored action or condition a row came from, or `nil` for a new one."
  @spec origin(map(), opened(), String.t()) :: map() | nil
  def origin(%{"ref" => ref}, opened, list) do
    with [owner, at] <- String.split(ref, "/", parts: 2),
         {at, ""} when at >= 0 <- Integer.parse(at),
         rows when is_list(rows) <- owned(owner, opened, list),
         %{} = stored <- Enum.at(rows, at) do
      stored
    else
      _new -> nil
    end
  end

  defp owned("w", opened, "conditions"), do: opened.fields["conditions"]
  defp owned(key, opened, list), do: with(%{"config" => config} <- Enum.find(opened.steps, &(&1["key"] == key)), do: config[list])

  # ── what somebody else changed ──────────────────────────────────────────────────────────────────────────────────

  @doc "What differs between two versions of a workflow, each as it was opened: names of fields, and `{:step, :added | :removed | :changed, step}`."
  @spec differences(opened(), opened()) :: [String.t() | {:step, :added | :removed | :changed, map()} | :order]
  def differences(before, now) do
    fields = for name <- @trigger ++ ["conditions"], before.fields[name] != now.fields[name], do: name
    {old, new} = {Map.new(before.steps, &{&1["key"], &1}), Map.new(now.steps, &{&1["key"], &1})}
    added = for step <- now.steps, not is_map_key(old, step["key"]), do: {:step, :added, step}
    removed = for step <- before.steps, not is_map_key(new, step["key"]), do: {:step, :removed, step}
    changed = for step <- now.steps, is_map_key(old, step["key"]), old[step["key"]] != step, do: {:step, :changed, step}
    both = fn steps, other -> for(%{"key" => key} <- steps, is_map_key(other, key), do: key) end
    order = if both.(before.steps, new) == both.(now.steps, old), do: [], else: [:order]
    fields ++ added ++ removed ++ changed ++ order
  end
end
