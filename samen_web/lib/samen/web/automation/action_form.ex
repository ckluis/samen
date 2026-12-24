defmodule Samen.Web.Automation.ActionForm do
  @moduledoc """
  The workflow editor's form for one action (ADR-039 §5.2): which settings each action kind has, how the form's text
  becomes the stored configuration, and the one-line summary of a stored action.

  The form checks nothing itself. A number that is no number, or a line that is no `name=value`, goes to the kernel as it
  was typed, and the action's own `validate/2` refuses it there. Only the settings of the chosen kind are stored, whatever
  else is posted.

  A stored action is edited without loss: `shown/1` gives what its form shows, and `merge/2` changes only the settings whose
  text is another one. Settings this form has no field for are kept.

  The address of a webhook and the settings of a kind the app registered itself can hold a credential, so a stored one is
  never shown again: its field is empty, and an empty field keeps it (`hidden?/1`, `kept/1`).

  A kind the app registered itself (`config :samen_core, Samen.Automation.Action, extra:`) takes its settings as
  `name=value` lines, each value as text.
  """

  @type field :: %{
          name: String.t(),
          label: String.t(),
          as: :text | :integer | :list | :map | {:choice, [String.t()]},
          default: String.t(),
          hint: String.t() | nil
        }

  @recipient_hint "owner, org or a member's id"
  @lines_hint "one name=value on each line"

  @fields %{
    "notify" => [
      {"recipient", "Recipient", :text, "owner", @recipient_hint},
      {"event_type", "Event type", :text, "workflow.fired", nil},
      {"template_key", "Template key", :text, "workflow_notify", nil}
    ],
    "send_email" => [
      {"to", "Recipient", :text, "owner", @recipient_hint},
      {"template_key", "Template key", :text, "", "welcome"}
    ],
    "webhook" => [
      {"url", "Address", :text, "", "https://hooks.example.com/incoming"},
      {"include", "Fields to send (comma-separated)", :list, "", "status, stage"}
    ],
    "add_tag" => [{"tag", "Tag", :text, "", "follow-up"}],
    "assign_owner" => [
      {"user_id", "New owner", :text, "", "owner or a member's id"},
      {"attribute", "Owner field", :text, "owner_id", nil}
    ],
    "enqueue_reminder" => [
      {"recipient", "Recipient", :text, "owner", @recipient_hint},
      {"offset_minutes", "Minutes from now", :integer, "", "60"},
      {"at_attribute", "Or at the time in this field", :text, "", "due_at"},
      {"note", "Note", :text, "", nil}
    ],
    "escalate" => [{"deadline_minutes", "Minutes until it escalates", :integer, "", "120"}],
    "mutate_record" => [
      {"mode", "What to do", {:choice, ["update", "create"]}, "update", nil},
      {"resource_key", "Resource (when creating)", :text, "", "MyApp.Work.Task"},
      {"attrs", "Values", :map, "", @lines_hint}
    ],
    "search_records" => [
      {"query", "Search for", :text, "", nil},
      {"limit", "Results at most", :integer, "", "5"}
    ],
    "fetch_record" => [
      {"resource", "Resource", :text, "", "MyApp.Crm.Company"},
      {"id", "Record id", :text, "", nil}
    ],
    "assign_record_owner" => [
      {"resource", "Resource", :text, "", "MyApp.Crm.Company"},
      {"id", "Record id", :text, "", nil},
      {"user_id", "New owner (a member's id)", :text, "", nil}
    ]
  }

  @host_fields [{"settings", "Settings", :map, "", @lines_hint}]

  @doc "The settings of an action kind, in the order the form shows them."
  @spec fields(String.t()) :: [field()]
  def fields(kind) do
    for {name, label, as, default, hint} <- Map.get(@fields, kind, @host_fields),
        do: %{name: name, label: label, as: as, default: default, hint: hint}
  end

  @doc "The form's values for `kind`: its defaults, under whatever `typed` already has for the same settings."
  @spec params(String.t(), map()) :: map()
  def params(kind, typed \\ %{}) do
    for %{name: name, default: default} <- fields(kind), into: %{"kind" => kind}, do: {name, typed[name] || default}
  end

  @hidden ["url", "settings"]

  @doc "Whether a stored value of this setting is never shown again."
  @spec hidden?(String.t()) :: boolean()
  def hidden?(name), do: name in @hidden

  @doc "The kind of a stored action as the form names it."
  @spec kind(map()) :: String.t()
  def kind(%{"kind" => kind}) when is_binary(kind), do: kind
  def kind(_no_kind), do: ""

  @doc "The form's values for a stored action. A hidden setting is empty."
  @spec shown(map()) :: map()
  def shown(%{} = stored) do
    kind = kind(stored)
    for %{name: name, default: default} <- fields(kind), into: %{"kind" => kind}, do: {name, if(hidden?(name), do: "", else: typed(stored[name]) || default)}
  end

  @doc """
  What a stored action holds that its form does not show: `{:host, host}` for the address of a webhook, else the names of
  the settings. Never a value.
  """
  @spec kept(map()) :: [{:host, String.t()} | String.t()]
  def kept(%{} = stored) do
    names = for %{name: name} <- fields(kind(stored)), not hidden?(name), do: name

    stored
    |> Map.drop(["kind" | names])
    |> Enum.sort()
    |> Enum.map(fn
      {"url", url} when is_binary(url) -> {:host, URI.parse(url).host || "an address"}
      {name, _value} -> to_string(name)
    end)
  end

  @doc "The stored action with the settings changed whose text is not what `shown/1` gave. Another kind is another action."
  @spec merge(map(), map()) :: map()
  def merge(stored, params) do
    if kind(stored) == params["kind"], do: changed(stored, params), else: build(params)
  end

  defp changed(stored, params) do
    before = shown(stored)
    built = build(params)

    Enum.reduce(fields(kind(stored)), stored, fn %{name: name, as: as, default: default}, action ->
      cond do
        (params[name] || default) == before[name] -> action
        name == "settings" -> Map.merge(action, built)
        text(params[name]) == nil and default == "" -> Map.delete(action, name)
        as == :map and is_map(built[name]) -> Map.put(action, name, same_lines(action[name], built[name]))
        true -> Map.put(action, name, built[name])
      end
    end)
  end

  # A line that still reads as it did keeps its stored value, which need not be a text.
  defp same_lines(%{} = stored, lines), do: Map.new(lines, fn {name, value} -> {name, if(typed(stored[name]) == value, do: stored[name], else: value)} end)
  defp same_lines(_none, lines), do: lines

  @doc "A stored value as the text of a form field, or `nil` when there is none."
  @spec typed(term()) :: String.t() | nil
  def typed(nil), do: nil
  def typed(value) when is_binary(value), do: value
  def typed(value) when is_number(value) or is_boolean(value), do: to_string(value)
  def typed(values) when is_list(values), do: Enum.map_join(values, ", ", &(typed(&1) || ""))
  def typed(%{} = map) when not is_struct(map), do: map |> Enum.sort() |> Enum.map_join("\n", fn {name, value} -> "#{name}=#{typed(value)}" end)
  def typed(value), do: inspect(value)

  @doc "The action to store. A setting left empty takes its default, or is left out when it has none."
  @spec build(map()) :: map()
  def build(params) do
    kind = params["kind"] || "notify"

    config =
      for %{name: name, as: as, default: default} <- fields(kind),
          text = text(params[name]) || text(default),
          into: %{},
          do: {name, value(as, text)}

    config |> settings() |> Map.put("kind", kind)
  end

  # A host kind's lines are its whole configuration, not one setting of it.
  defp settings(%{"settings" => %{} = settings}), do: settings
  defp settings(config), do: config

  @doc "One line about a stored action. A webhook shows its host only: the rest of an address can be a credential."
  @spec summary(map()) :: String.t()
  def summary(%{} = action) do
    action
    |> Enum.map(fn {key, value} -> {to_string(key), value} end)
    |> Enum.reject(fn {key, value} -> key == "kind" or value in [nil, "", [], %{}] end)
    |> Enum.sort()
    |> Enum.map_join(", ", fn {key, value} -> "#{key}: #{shown(key, value)}" end)
  end

  def summary(_not_an_action), do: ""

  defp shown("url", url) when is_binary(url), do: URI.parse(url).host || "—"
  defp shown(_key, value) when is_binary(value) or is_number(value) or is_atom(value), do: to_string(value)
  defp shown(_key, values) when is_list(values), do: Enum.map_join(values, " ", &if(is_binary(&1), do: &1, else: "…"))
  defp shown(_key, %{} = map), do: map |> Map.keys() |> Enum.sort() |> Enum.map_join(" ", &to_string/1)
  defp shown(_key, _other), do: "…"

  defp text(typed) when is_binary(typed) do
    case String.trim(typed) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_not_text), do: nil

  defp value(:integer, text) do
    case Integer.parse(text) do
      {number, ""} -> number
      _not_a_number -> text
    end
  end

  defp value(:list, text), do: text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp value(:map, text) do
    pairs = for line <- String.split(text, ["\r\n", "\n"]), String.trim(line) != "", do: String.split(line, "=", parts: 2)

    if Enum.all?(pairs, &match?([_name, _value], &1)),
      do: Map.new(pairs, fn [name, value] -> {String.trim(name), String.trim(value)} end),
      else: text
  end

  defp value(_text_or_choice, text), do: text
end
