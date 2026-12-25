defmodule Samen.Web.Automation.EditorCard do
  @moduledoc false
  # The parts of the workflow editor's form (`Samen.Web.Automation.EditorLive`): a card for each step with its settings and where it
  # goes next, and the rows of conditions and actions. Function components over a `Samen.Web.Automation.Draft`; they read nothing.
  #
  # Every field has a label, every button says what it is about, and nothing needs a pointer: steps are added, moved and removed
  # with buttons, and "then go to" is a list to choose from.
  #
  # The lists offer what `pick` holds, and that is eligible fields only. A stored field that is not eligible any more is shown as not
  # available, without its name.
  use Phoenix.Component

  import Samen.UI, only: [button: 1]

  alias Phoenix.LiveView.JS
  alias Samen.Catalog.Meaning
  alias Samen.Web.Automation.{ActionForm, Draft}

  @kinds [{"Actions", "actions"}, {"Condition", "condition"}, {"Wait", "wait"}, {"A person decides", "person"}]
  @email {"Send an email", "email"}
  @modes [{"For a length of time", "for"}, {"Until a date in the record", "until"}, {"Until something happens to the record", "event"}]
  @units [{"minutes", "minutes"}, {"hours", "hours"}, {"days", "days"}]
  @events [{"The record is changed", "updated"}, {"The record is deleted", "destroyed"}]
  @replied {"The contact replies", "replied"}
  @roles [{"Any member", "role:member"}, {"An admin", "role:admin"}, {"An owner", "role:owner"}]
  @ends [{"End: finished", "end"}, {"End: failed", "end_failed"}]
  @ops [
    {"is", "eq"},
    {"is not", "neq"},
    {"is one of", "in"},
    {"is none of", "not_in"},
    {"is more than", "gt"},
    {"is at least", "gte"},
    {"is less than", "lt"},
    {"is at most", "lte"},
    {"is empty", "is_nil"},
    {"is not empty", "not_nil"},
    {"was changed", "changed"}
  ]

  # ── one field ───────────────────────────────────────────────────────────────────────────────────────────────────

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: ""
  attr :type, :string, default: "text", values: ~w(text select textarea)
  attr :options, :list, default: []
  attr :prompt, :string, default: nil, doc: "what an empty select says"
  attr :hint, :string, default: nil
  attr :wide, :boolean, default: false
  attr :invalid, :boolean, default: false
  attr :rest, :global, include: ~w(list maxlength inputmode placeholder rows)

  @doc "A label, a control and its hint."
  def field(assigns) do
    ~H"""
    <div class={["wf-field", @wide && "wf-wide"]}>
      <label for={@id}>{@label}</label>
      <select :if={@type == "select"} id={@id} name={@name} aria-invalid={@invalid && "true"} aria-describedby={@hint && "#{@id}-hint"}>
        <option :if={@prompt && (@value == "" or @invalid)} value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(offered(@options, @value), @value)}
      </select>
      <textarea :if={@type == "textarea"} id={@id} name={@name} aria-describedby={@hint && "#{@id}-hint"} phx-debounce="300" {@rest}>{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      <input :if={@type == "text"} type="text" id={@id} name={@name} value={@value} autocomplete="off" aria-describedby={@hint && "#{@id}-hint"} phx-debounce="300" {@rest} />
      <p :if={@hint} id={"#{@id}-hint"} class="wf-hint">{@hint}</p>
    </div>
    """
  end

  # A value that is not offered stays the value: a browser would otherwise choose the first option in its place.
  defp offered(options, value) when value in ["", nil], do: options
  defp offered(options, value), do: if(Enum.any?(options, &(elem(&1, 1) == value)), do: options, else: options ++ [{"Not available any more", value}])

  # The name of a field that is not eligible is not sent to the page; `Draft.unavailable/0` means it.
  defp field_value(value, eligible), do: if(value == "" or value in eligible, do: value, else: Draft.unavailable())

  defp field_options(names), do: Enum.map(names, &{Meaning.humanize(&1), &1})

  # ── rows of conditions ──────────────────────────────────────────────────────────────────────────────────────────

  attr :rows, :list, required: true
  attr :name, :string, required: true, doc: "the name of the list in the form"
  attr :id, :string, required: true
  attr :step, :string, default: nil, doc: "the key of the step, or nil for the conditions of the workflow"
  attr :fields, :list, required: true
  attr :of, :string, required: true, doc: "what the conditions belong to, for the names of the buttons"

  @doc "The conditions of the workflow or of a step. All of them have to match."
  def conditions(assigns) do
    ~H"""
    <input type="hidden" name={"#{@name}[_]"} value="" />
    <fieldset :for={{row, at} <- Enum.with_index(@rows)} class="wf-row condition-row" id={"#{@id}-#{at}"}>
      <legend>Condition {at + 1}</legend>
      <input type="hidden" name={"#{@name}[#{at}][ref]"} value={row["ref"]} />
      <.field id={"#{@id}-#{at}-attribute"} name={"#{@name}[#{at}][attribute]"} label="Field" type="select" prompt="Choose a field" options={field_options(@fields)} value={field_value(row["attribute"], @fields)} />
      <.field id={"#{@id}-#{at}-op"} name={"#{@name}[#{at}][op]"} label="Compare" type="select" options={ops()} value={row["op"]} />
      <.field
        :if={Draft.values?(row["op"])}
        id={"#{@id}-#{at}-values"}
        name={"#{@name}[#{at}][values]"}
        label={if row["op"] in ["in", "not_in"], do: "Values, one on each line", else: "Value"}
        type="textarea"
        rows={lines(row)}
        value={row["values"]}
      />
      <.button type="button" phx-click="remove_row" phx-value-key={@step} phx-value-list="conditions" phx-value-index={at} aria-label={"Remove condition #{at + 1} of #{@of}"}>Remove</.button>
    </fieldset>
    <.button type="button" phx-click="add_row" phx-value-key={@step} phx-value-list="conditions" id={"#{@id}-add"} aria-label={"Add a condition to #{@of}"}>Add condition</.button>
    """
  end

  defp ops, do: @ops
  defp lines(row), do: row["values"] |> String.split("\n") |> length() |> max(if(row["op"] in ["in", "not_in"], do: 3, else: 1)) |> min(8)

  # ── a step ──────────────────────────────────────────────────────────────────────────────────────────────────────

  attr :card, :map, required: true
  attr :position, :integer, required: true
  attr :draft, :map, required: true
  attr :opened, :map, required: true
  attr :pick, :map, required: true, doc: "what the lists offer: `fields`, `dates`, `kinds`, `people`, `two_persons?`, `emails?`, `replies?`"
  attr :problems, :list, default: [], doc: "the sentences for this step"
  attr :here, :any, default: nil, doc: "`{turn, text}` when the last change was made here"

  @doc "One step: what it is, its settings, and where it goes next."
  def step(assigns) do
    assigns =
      assign(assigns,
        id: "step-#{assigns.card["key"]}",
        name: "w[steps][#{assigns.position - 1}]",
        called: called(assigns.card, assigns.position),
        count: length(assigns.draft["steps"]),
        from: comes_from(assigns.draft, assigns.card["key"])
      )

    ~H"""
    <section class={["card", "wf-step", @problems != [] && "wf-refused"]} id={@id} aria-labelledby={"#{@id}-h"} data-kind={@card["kind"]}>
      <input type="hidden" name={"#{@name}[key]"} value={@card["key"]} />
      <input type="hidden" name={"#{@name}[ref]"} value={@card["ref"]} />

      <div class="wf-head">
        <h3 id={"#{@id}-h"}>{@called}</h3>
        <div class="wf-tools">
          <.button :if={@position > 1} type="button" phx-click="move_step" phx-value-key={@card["key"]} phx-value-to="up" aria-label={"Move #{@called} up"}>Up</.button>
          <.button :if={@position < @count} type="button" phx-click="move_step" phx-value-key={@card["key"]} phx-value-to="down" aria-label={"Move #{@called} down"}>Down</.button>
          <.button :if={@count > 1} type="button" phx-click="remove_step" phx-value-key={@card["key"]} id={"#{@id}-remove"} aria-label={"Remove #{@called}"}>Remove</.button>
        </div>
      </div>

      <.here at={@here} />
      <p class="wf-from">{if @position == 1, do: "A run begins here."}{if @from != [], do: " Comes from " <> Enum.join(@from, "; ") <> "."}</p>
      <ul :if={@problems != []} class="wf-problems" id={"#{@id}-problems"}><li :for={text <- @problems}>{text}</li></ul>

      <div class="wf-fields">
        <.field id={"#{@id}-title"} name={"#{@name}[title]"} label="Title" value={@card["title"]} maxlength="200" hint={if @position == 1 and @card["title"] == "", do: "What the step is called in the history of a run."} />
        <.field id={"#{@id}-kind"} name={"#{@name}[kind]"} label="What happens in this step" type="select" options={kinds(@pick)} value={@card["kind"]} />
      </div>

      <.settings {assigns} />

      <fieldset class="wf-next">
        <legend>Then</legend>
        <div :for={{outcome, to} <- Draft.outcomes(@card)} class="wf-way">
          <.field
            id={"#{@id}-to-#{outcome}"}
            name={to_name(@name, @card, outcome)}
            label={"#{way(@card, outcome)}, go to"}
            type="select"
            options={targets(@draft)}
            prompt="Choose where to go"
            invalid={to not in ["end", "end_failed"] and Draft.step(@draft, to) == nil}
            value={if to in ["end", "end_failed"] or Draft.step(@draft, to), do: to, else: ""}
          />
          <.button type="button" phx-click="add_step" phx-value-after={@card["key"]} phx-value-outcome={outcome} id={"#{@id}-add-#{outcome}"} aria-label={"New step after #{@called}: #{way(@card, outcome)}"}>New step here</.button>
        </div>
      </fieldset>
    </section>
    """
  end

  attr :at, :any, required: true

  @doc "What the last button did, with the focus, since the button that was pressed may be gone."
  def here(assigns) do
    ~H"""
    <p :if={@at} id={"here-#{elem(@at, 0)}"} class="wf-here" tabindex="-1" role="status" phx-mounted={JS.focus()}>{elem(@at, 1)}</p>
    """
  end

  defp kinds(pick), do: if(pick.emails?, do: @kinds ++ [@email], else: @kinds)

  @doc "What a step is called on the page: its number, and its title or its kind."
  @spec called(map(), pos_integer()) :: String.t()
  def called(card, position) do
    kind = with({name, _kind} <- List.keyfind([@email | @kinds], card["kind"], 1), do: name, else: (_ -> "Step of another kind"))
    title = String.trim(card["title"])
    "Step #{position}: #{if title == "", do: kind, else: title}"
  end

  defp targets(draft), do: for({card, at} <- Enum.with_index(draft["steps"], 1), do: {called(card, at), card["key"]}) ++ @ends

  defp comes_from(draft, key) do
    for {card, at} <- Enum.with_index(draft["steps"], 1), {outcome, ^key} <- Draft.outcomes(card), do: "step #{at} (#{lower(way(card, outcome))})"
  end

  defp lower(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  # The target of a choice is posted with the choice.
  defp to_name(name, %{"kind" => "person"} = card, outcome) when outcome != "timeout", do: "#{name}[choices][#{Enum.find_index(card["choices"], &(&1["key"] == outcome))}][to]"
  defp to_name(name, _card, outcome), do: "#{name}[to][#{outcome}]"

  defp way(%{"kind" => "actions"}, "ok"), do: "When the actions are done"
  defp way(%{"kind" => "actions"}, "failed"), do: "When an action fails"
  defp way(%{"kind" => "condition"}, "true"), do: "When all conditions match"
  defp way(%{"kind" => "condition"}, "false"), do: "When they do not all match"
  defp way(%{"kind" => "email"}, "sent"), do: "When it was sent"
  defp way(%{"kind" => "email"}, "replied"), do: "When the contact has replied before it is sent"
  defp way(%{"kind" => "email"}, "refused"), do: "When the contact may not get it"
  defp way(%{"kind" => "email"}, "unknown"), do: "When it is not known whether it arrived"
  defp way(%{"kind" => "wait", "mode" => "event"}, "done"), do: "When it happens"
  defp way(%{"kind" => "wait"}, "done"), do: "After the wait"
  defp way(_step, "timeout"), do: "When the time limit passes"

  defp way(%{"kind" => "person"} = card, outcome) do
    choice = Enum.find(card["choices"], &(&1["key"] == outcome))
    "When the choice is \"#{choice_name(choice)}\""
  end

  defp way(_step, outcome), do: Meaning.humanize(outcome)

  defp choice_name(choice), do: if(String.trim(choice["label"]) == "", do: Meaning.humanize(choice["key"]), else: choice["label"])

  # ── the settings of each kind ───────────────────────────────────────────────────────────────────────────────────

  defp settings(%{card: %{"kind" => "actions"}} = assigns) do
    ~H"""
    <input type="hidden" name={"#{@name}[actions][_]"} value="" />
    <p :if={@card["actions"] == []} class="wf-hint">This step does nothing yet.</p>
    <fieldset :for={{row, at} <- Enum.with_index(@card["actions"])} class="wf-row action-row" id={"#{@id}-action-#{at}"}>
      <legend>Action {at + 1}</legend>
      <input type="hidden" name={"#{@name}[actions][#{at}][ref]"} value={row["ref"]} />
      <.field id={"#{@id}-action-#{at}-kind"} name={"#{@name}[actions][#{at}][kind]"} label="Kind" type="select" options={Enum.map(@pick.kinds, &{Meaning.humanize(&1), &1})} value={row["kind"]} />
      <.field
        :for={setting <- ActionForm.fields(row["kind"])}
        id={"#{@id}-action-#{at}-#{setting.name}"}
        name={"#{@name}[actions][#{at}][#{setting.name}]"}
        label={setting.label}
        type={setting_type(setting.as)}
        rows={if setting.as == :map, do: 3}
        options={setting_options(setting.as)}
        value={row[setting.name]}
        hint={hint(setting, row, @opened)}
      />
      <p :if={kept(row, @opened) != []} class="wf-hint action-kept">Also stored, and kept: {Enum.join(kept(row, @opened), ", ")}.</p>
      <.button type="button" phx-click="remove_row" phx-value-key={@card["key"]} phx-value-list="actions" phx-value-index={at} aria-label={"Remove action #{at + 1} of #{@called}"}>Remove</.button>
    </fieldset>
    <.button type="button" phx-click="add_row" phx-value-key={@card["key"]} phx-value-list="actions" id={"#{@id}-action-add"} aria-label={"Add an action to #{@called}"}>Add action</.button>
    """
  end

  defp settings(%{card: %{"kind" => "condition"}} = assigns) do
    ~H"""
    <.conditions rows={@card["conditions"]} name={"#{@name}[conditions]"} id={"#{@id}-condition"} step={@card["key"]} fields={@pick.fields} of={@called} />
    """
  end

  defp settings(%{card: %{"kind" => "wait"}} = assigns) do
    ~H"""
    <div class="wf-fields">
      <.field id={"#{@id}-mode"} name={"#{@name}[mode]"} label="Wait" type="select" options={modes()} value={@card["mode"]} />
      <.field
        :if={@card["mode"] == "until"}
        id={"#{@id}-attribute"}
        name={"#{@name}[attribute]"}
        label="Field with the date"
        type="select"
        prompt="Choose a field"
        options={field_options(@pick.dates)}
        value={field_value(@card["attribute"], @pick.dates)}
        hint={if @pick.dates == [], do: "These records have no date a workflow can use."}
      />
      <.field :if={@card["mode"] == "event"} id={"#{@id}-event"} name={"#{@name}[event]"} label="What has to happen" type="select" options={events(@pick)} value={@card["event"]} />
      <.duration :if={@card["mode"] != "until"} id={@id} name={@name} card={@card} label={if @card["mode"] == "event", do: "Wait at most", else: "How long"} />
    </div>
    """
  end

  defp settings(%{card: %{"kind" => "person"}} = assigns) do
    ~H"""
    <div class="wf-fields">
      <.field id={"#{@id}-who"} name={"#{@name}[who]"} label="Who decides" type="select" options={roles() ++ @pick.people} value={@card["who"]} hint={@pick.people_hint} />
      <.duration id={@id} name={@name} card={@card} label="Time limit (optional)" />
    </div>
    <input type="hidden" name={"#{@name}[choices][_]"} value="" />
    <fieldset :for={{choice, at} <- Enum.with_index(@card["choices"])} class="wf-row choice-row" id={"#{@id}-choice-#{at}"}>
      <legend>Choice {at + 1}</legend>
      <input type="hidden" name={"#{@name}[choices][#{at}][key]"} value={choice["key"]} />
      <.field id={"#{@id}-choice-#{at}-label"} name={"#{@name}[choices][#{at}][label]"} label="Text of the button" value={choice["label"]} maxlength="80" placeholder={Meaning.humanize(choice["key"])} />
      <div :if={choice["second_person"] == "true" or (@pick.two_persons? and String.starts_with?(@card["who"], "role:"))} class="wf-check">
        <input type="hidden" name={"#{@name}[choices][#{at}][second_person]"} value="false" />
        <input type="checkbox" id={"#{@id}-choice-#{at}-second"} name={"#{@name}[choices][#{at}][second_person]"} value="true" checked={choice["second_person"] == "true"} />
        <label for={"#{@id}-choice-#{at}-second"}>A second person has to confirm it</label>
      </div>
      <.button type="button" phx-click="remove_row" phx-value-key={@card["key"]} phx-value-list="choices" phx-value-index={at} aria-label={"Remove choice #{at + 1} of #{@called}"}>Remove</.button>
    </fieldset>
    <.button type="button" phx-click="add_row" phx-value-key={@card["key"]} phx-value-list="choices" id={"#{@id}-choice-add"} aria-label={"Add a choice to #{@called}"}>Add choice</.button>
    """
  end

  defp settings(%{card: %{"kind" => "email"}} = assigns) do
    ~H"""
    <div class="wf-fields">
      <.field id={"#{@id}-subject"} name={"#{@name}[subject]"} label="Subject" value={@card["subject"]} maxlength="200" wide />
      <.field
        id={"#{@id}-text"}
        name={"#{@name}[text]"}
        label="Text"
        type="textarea"
        rows={8}
        value={@card["text"]}
        wide
        hint="It is sent to the contact as it is written here, with a link to unsubscribe under it. A contact who unsubscribed gets none."
      />
    </div>
    """
  end

  defp settings(assigns), do: ~H""

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :card, :map, required: true
  attr :label, :string, required: true

  defp duration(assigns) do
    ~H"""
    <div class="wf-length">
      <.field id={"#{@id}-amount"} name={"#{@name}[amount]"} label={@label} value={@card["amount"]} inputmode="numeric" />
      <.field id={"#{@id}-unit"} name={"#{@name}[unit]"} label="Unit" type="select" options={units()} value={@card["unit"]} />
    </div>
    """
  end

  defp modes, do: @modes
  defp events(pick), do: if(pick.replies?, do: @events ++ [@replied], else: @events)
  defp units, do: @units
  defp roles, do: @roles

  defp setting_type({:choice, _}), do: "select"
  defp setting_type(:map), do: "textarea"
  defp setting_type(_text), do: "text"

  defp setting_options({:choice, options}), do: Enum.map(options, &{Meaning.humanize(&1), &1})
  defp setting_options(_text), do: []

  # What is stored and not shown, for an action that is still the one it came from.
  defp stored(row, opened), do: with(%{} = stored <- Draft.origin(row, opened, "actions"), true <- ActionForm.kind(stored) == row["kind"], do: stored, else: (_ -> nil))
  defp kept(row, opened), do: if(stored = stored(row, opened), do: for(name when is_binary(name) <- ActionForm.kept(stored), do: Meaning.humanize(name)), else: [])

  defp hint(%{name: "url"} = setting, row, opened) do
    case stored(row, opened) && Enum.find(ActionForm.kept(stored(row, opened)), &match?({:host, _}, &1)) do
      {:host, host} -> "An address at #{host} is stored. It is not shown again. Leave this empty to keep it."
      _none -> setting.hint
    end
  end

  defp hint(%{name: "settings"} = setting, row, opened),
    do: if(kept(row, opened) == [], do: setting.hint, else: "Stored values are not shown again. A line name=value replaces the one of that name.")

  defp hint(setting, _row, _opened), do: setting.hint
end
