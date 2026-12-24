defmodule Samen.Catalog.Synonyms do
  @moduledoc """
  Which synonyms an app's catalog offers: the app's own names win over the framework's words.

  A framework table comes with synonyms ("bill" for an invoice) that an app cannot edit. When the app has a table of its own that
  goes by such a word, the word belongs to that table: `offered/3` leaves it out of the framework table and of its fields. A synonym
  the app wrote itself is never left out, so `mix samen.verify.catalog_meaning` names a clash the app can mend.

  A table goes by its label, its module's name, its table name and its synonyms. It is the framework's when the framework's code
  declares it (`use Samen.Resource, framework: true`, `Samen.Info.framework?/1`), and the app's own otherwise.

  Every reader goes through `Samen.Catalog.Meaning.table/2` and `fields/2` with one set of `app_names/1`: the dictionary, the
  verifier, and `Samen.Api.Help`, which the MCP help and the OpenAPI document read.
  """

  alias Samen.Catalog.Meaning

  @typedoc "The normalized names the app's own tables go by."
  @type names :: MapSet.t(String.t())

  @doc """
  The names the app's own tables among `resources` go by. What is no resource has none; a resource that cannot be read is reported
  and has none (the verifier names it as a violation of its own).
  """
  @spec app_names([term()]) :: names()
  def app_names(resources) when is_list(resources) do
    for resource <- resources, own?(resource), name <- names(resource), into: MapSet.new(), do: normalize(name)
  end

  @doc "`app_names/1` of every table of this host: its registered domains and `domains`."
  @spec host_names([module()]) :: names()
  def host_names(domains \\ []) do
    (Samen.HostDomains.registry() ++ domains) |> Enum.uniq() |> Samen.Catalog.resource_modules() |> app_names()
  end

  @doc "The `synonyms` of `resource`, or of one of its fields, without the framework's words that `names` holds."
  @spec offered(module(), [String.t()], names()) :: [String.t()]
  def offered(_resource, [], _names), do: []

  def offered(resource, synonyms, names) do
    if Samen.Info.framework?(resource), do: Enum.reject(synonyms, &MapSet.member?(names, normalize(&1))), else: synonyms
  end

  @doc "How two names are compared: without case, outer spaces, or the difference between `_` and a space."
  @spec normalize(String.t()) :: String.t()
  def normalize(name), do: name |> String.trim() |> String.downcase() |> String.replace("_", " ")

  defp own?(resource), do: Ash.Resource.Info.resource?(resource) and not Samen.Info.framework?(resource)

  defp names(resource) do
    %{label: label, synonyms: synonyms} = Meaning.table(resource)
    [label, Meaning.module_label(resource), Samen.Catalog.table(resource).table_name | synonyms]
  rescue
    e ->
      Samen.Observability.Failure.report(:catalog_app_names, nil, e)
      []
  end
end
