defmodule Samen.DataMap.Organization do
  @moduledoc """
  What this app stores for one organization, for the organization's own administrators: `Samen.DataMap` without what is not theirs.

  In it is every table of the app, those of the sign-in too, which belong to a person and not to an organization. Left out
  are the token-blind aggregate tables, which hold no organization's rows, and the notes the operator keeps about accounts
  (`Samen.Scopes.Support.AccountNote`), whose rows belong to the operator's own organization. A suite that is switched off is in it: its rows stay.

  Like the map, it is made from the code and reads no row, so it is the same for every organization of the app.
  """

  @not_theirs [inspect(Samen.Scopes.Support.AccountNote)]

  @type field :: %{name: String.t(), label: String.t(), description: String.t() | nil, personal: boolean()}
  @type kind :: %{resource: String.t(), label: String.t(), description: String.t() | nil, fields: [field()], personal: [field()]}

  @doc "The kinds of record, those with personal fields first, each group by its label. Options as for `Samen.DataMap.build/1`."
  @spec kinds(keyword()) :: [kind()]
  def kinds(opts \\ []) do
    modules = opts[:resources] || Samen.Catalog.resource_modules(opts[:domains] || Samen.HostDomains.registry())
    by_name = Map.new(modules, &{inspect(&1), &1})

    for(%{"resource" => name} = entry <- Samen.AI.Catalog.dict(modules)["tables"], theirs?(name, by_name[name]), do: kind(entry, secrets(by_name[name])))
    |> Enum.sort_by(&{&1.personal == [], &1.label, &1.resource})
  end

  defp theirs?(name, _module) when name in @not_theirs, do: false
  defp theirs?(_name, module), do: not Samen.DataMap.aggregate_only?(module)

  # A key a machine holds is stored like a personal field and is none: the rule an erasure follows (`Samen.Erasure.Requests`).
  defp secrets(module), do: for(field <- Samen.Pii.Info.fields(module), Samen.Vault.Class.secret?(field.vault), do: to_string(field.name))

  defp kind(entry, secrets) do
    fields =
      for %{"logical_name" => name} = field <- entry["fields"], name not in Samen.DataMap.universal_fields() do
        %{name: name, label: field["label"] || name, description: field["description"], personal: field["pii"] and name not in secrets}
      end

    %{resource: entry["resource"], label: entry["label"] || entry["resource"], description: entry["description"], fields: fields, personal: Enum.filter(fields, & &1.personal)}
  end

  @doc "The map as CSV: one line per field."
  @spec csv([kind()]) :: String.t()
  def csv(kinds) do
    lines = for kind <- kinds, field <- kind.fields, do: [kind.label, field.label, field.name, if(field.personal, do: "yes", else: "no"), field.description || ""]
    [["record", "field", "name", "personal", "description"] | lines] |> Enum.map_join("", &(Enum.map_join(&1, ",", fn cell -> quoted(cell) end) <> "\r\n"))
  end

  # A cell that a spreadsheet would run as a formula gets an apostrophe in front.
  defp quoted(cell) do
    cell = if String.starts_with?(cell, ["=", "+", "-", "@", "\t", "\r"]), do: "'" <> cell, else: cell
    ~s(") <> String.replace(cell, ~s("), ~s("")) <> ~s(")
  end
end
