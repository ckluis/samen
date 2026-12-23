defmodule Samen.Web.Automation.ActionForm do
  @moduledoc """
  The workflow editor's form for one action (ADR-039 §5.2): which settings each action kind has, how the form's text
  becomes the stored configuration, and the one-line summary of a stored action.

  The form checks nothing itself. A number that is no number, or a line that is no `name=value`, goes to the kernel as it
  was typed, and the action's own `validate/2` refuses it there. Only the settings of the chosen kind are stored, whatever
  else is posted.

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
