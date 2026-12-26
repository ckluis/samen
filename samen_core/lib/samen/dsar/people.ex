defmodule Samen.Dsar.People do
  @moduledoc false
  # Finding the record a subject export or an erasure is about, in one organisation.
  #
  # A vault subject is one record, so what is listed is records, by kind. `kinds/1` derives them from the registered domains:
  # a resource of an organisation is about a person when it holds a name (vault `:pii_name`, or `Samen.Type.FullName`), or an
  # address (vault `:pii_email`) and no message body (vault `:pii_body`). Any other record with protected fields has no page
  # here and is reached by its id (`find/4`).
  #
  # Names and addresses are encrypted, so nothing can be looked up by them: `search/5` opens records one after the other, a
  # bounded number a call (`scan_size/0`), and says where it stopped.
  #
  # Every resource with protected fields has an `org_id` (`Samen.Transformers.CoreAttributes` adds it). The reads are bare
  # queries bound to `org_id`, not Ash reads: an archived record is found too, as in the export. The caller has established that the reader may see the organisation's people. The values are resolved for the reader's plane by
  # `Samen.Api.PiiResolution`.

  import Ecto.Query, only: [from: 2]

  alias Samen.Api.PiiResolution
  alias Samen.Dsar.Records

  @page_size 50
  @scan_size 500

  @typedoc "One record: `name` and `address` are plane-resolved values, `nil` when the kind has no such field."
  @type row :: %{id: String.t(), resource: module(), name: term(), address: term(), archived_at: DateTime.t() | nil}

  @doc "How many records one `search/5` call opens at most."
  @spec scan_size() :: pos_integer()
  def scan_size, do: @scan_size

  @doc "The resources of `domains` (default: the app's registered domains) that are about a person."
  @spec kinds([module()] | nil) :: [module()]
  def kinds(domains \\ nil), do: domains |> Records.resources() |> Enum.filter(&person?/1)

  defp person?(resource) do
    vaults = vaults(resource)

    Records.holds_protected_fields?(resource) and
      (name_field(resource) != nil or ("pii_email" in vaults and "pii_body" not in vaults))
  end

  defp vaults(resource), do: Enum.map(Samen.Pii.Info.fields(resource), &to_string(&1.vault))

  defp name_field(resource), do: field(resource, &(to_string(&1.vault) == "pii_name" or &1.type == Samen.Type.FullName))
  defp address_field(resource), do: field(resource, &(to_string(&1.vault) == "pii_email"))

  defp field(resource, fun) do
    with %{name: name} <- resource |> Samen.Pii.Info.fields() |> Enum.find(fun), do: name
  end

  @doc """
  One page of the records of `resource` in `org_id`, by id. `opts`: `:repo` (required), `:after` (the id a page ended
  with) and `:grant` (as in `Samen.Api.PiiResolution`).
  """
  @spec page(module(), String.t(), map(), keyword()) :: %{rows: [row()], next: String.t() | nil}
  def page(resource, org_id, actor, opts) do
    records = read(resource, org_id, opts, @page_size + 1)
    shown = Enum.take(records, @page_size)
    %{rows: rows(shown, resource, actor, opts), next: if(length(records) > @page_size, do: List.last(shown).id)}
  end

  @doc """
  The records of `resource` in `org_id` whose name or address contains `text`, among the next `scan_size/0` records after
  `opts[:after]`. `next` is where to go on, `nil` when every record was opened; `scanned` is how many this call opened.
  """
  @spec search(module(), String.t(), map(), String.t(), keyword()) :: %{rows: [row()], next: String.t() | nil, scanned: non_neg_integer()}
  def search(resource, org_id, actor, text, opts) do
    wanted = normal(text)
    records = read(resource, org_id, opts, @scan_size + 1)
    opened = Enum.take(records, @scan_size)
    rows = opened |> rows(resource, actor, opts) |> Enum.filter(&(wanted != "" and matches?(&1, wanted)))
    %{rows: rows, next: if(length(records) > @scan_size, do: List.last(opened).id), scanned: length(opened)}
  end

  @doc "The record `id` of `org_id` among `resources`, or `nil`."
  @spec find(String.t(), String.t(), map(), keyword()) :: row() | nil
  def find(id, org_id, actor, opts) do
    opts[:domains]
    |> Records.resources()
    |> Enum.filter(&Records.holds_protected_fields?/1)
    |> Enum.find_value(fn resource ->
      [pk] = Ash.Resource.Info.primary_key(resource)

      with {:ok, id} <- Records.cast(resource, pk, id),
           {:ok, query} <- in_org(resource, org_id),
           [record] <- opts[:repo].all(from(r in query, where: field(r, ^pk) == ^id)) do
        [record] |> rows(resource, actor, opts) |> hd()
      else
        _none -> nil
      end
    end)
  end

  defp read(resource, org_id, opts, limit) do
    [pk] = Ash.Resource.Info.primary_key(resource)

    with {:ok, query} <- in_org(resource, org_id) do
      query = from(r in query, order_by: [asc: field(r, ^pk)], limit: ^limit)

      # a cursor that is no id of this resource reads as the first page
      query =
        case opts[:after] && Records.cast(resource, pk, opts[:after]) do
          {:ok, id} -> from(r in query, where: field(r, ^pk) > ^id)
          _none -> query
        end

      Enum.map(opts[:repo].all(query), &Map.put(&1, :id, Map.fetch!(&1, pk)))
    else
      :error -> []
    end
  end

  defp in_org(resource, org_id) do
    pii = Enum.map(Samen.Pii.Info.fields(resource), & &1.name)
    plain = Enum.filter([:org_id, :archived_at], &Ash.Resource.Info.attribute(resource, &1))
    fields = Enum.uniq(Ash.Resource.Info.primary_key(resource) ++ plain ++ pii)

    with {:ok, org} <- Records.cast(resource, :org_id, org_id),
         do: {:ok, from(r in Records.source(resource), where: r.org_id == ^org, select: struct(r, ^fields))}
  end

  defp rows(records, resource, actor, opts) do
    [pk] = Ash.Resource.Info.primary_key(resource)
    {name, address} = {name_field(resource), address_field(resource)}

    for record <- PiiResolution.resolve(records, resource, actor, Keyword.take(opts, [:repo, :grant])) do
      %{
        id: to_string(Map.fetch!(record, pk)),
        resource: resource,
        name: name && Map.get(record, name),
        address: address && Map.get(record, address),
        archived_at: Map.get(record, :archived_at)
      }
    end
  end

  defp matches?(row, wanted), do: Enum.any?([row.name, row.address], &(&1 |> text() |> normal() |> String.contains?(wanted)))

  defp normal(text), do: text |> String.downcase() |> String.split() |> Enum.join(" ")

  # The words of a resolved value. A masked or withheld value has none, so it matches nothing.
  defp text(%Samen.Type.FullName{first: first, last: last}), do: "#{first} #{last}"
  defp text(%Samen.Type.Emails{entries: entries}), do: text(entries)
  defp text(%{address: address}), do: text(address)
  defp text(%{"address" => address}), do: text(address)
  defp text(list) when is_list(list), do: Enum.map_join(list, " ", &text/1)
  defp text(%{"first" => first, "last" => last}), do: "#{first} #{last}"

  # a composite value comes out of the vault as JSON
  defp text(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> text(decoded)
      _plain -> value
    end
  end

  defp text(%{} = map) when not is_struct(map), do: map |> Map.values() |> text()
  defp text(_value), do: ""
end
