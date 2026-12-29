defmodule Samen.Pii.Lookup.Backfill do
  @moduledoc false
  # `Samen.Pii.Lookup.backfill/0`: every record, a page at a time. The page is read and decrypted without a lock. Then one short transaction locks
  # the records of the page and writes the rows of those whose value is still the one that was read. A record that changed meanwhile was written by
  # the app, which wrote its row too; one that is being written now is waited for. The vault is asked again in that transaction, with its rows held:
  # a person who was erased meanwhile gets a row without fingerprints, and an erasure that comes later waits and empties the row.

  import Ecto.Query, only: [from: 2]

  alias Samen.Pii.{Info, Lookup}
  alias Samen.Vault.VaultRow

  @type counts :: %{recorded: non_neg_integer(), unfinished: non_neg_integer(), changed: non_neg_integer()}

  @page 200

  @spec run([module()], pos_integer()) :: counts()
  def run(resources, page \\ @page) do
    lookups = for resource <- resources, %{name: name} <- Info.lookups(resource), do: {resource, name}
    Enum.reduce(lookups, %{recorded: 0, unfinished: 0, changed: 0}, &pages(&1, page, nil, &2))
  end

  defp pages({resource, name} = lookup, page, after_id, counts) do
    # authz-scope: the framework's own work; every organization, and each value goes to the fingerprints of its own
    records = from(r in resource, where: not is_nil(r.org_id), order_by: r.id, limit: ^page) |> later(after_id) |> Lookup.repo!(resource).all()
    counts = records |> Enum.group_by(& &1.org_id) |> Enum.reduce(counts, fn {org_id, of_org}, acc -> look_at(resource, name, org_id, of_org, acc) end)
    if length(records) == page, do: pages(lookup, page, List.last(records).id, counts), else: counts
  end

  defp later(query, nil), do: query
  defp later(query, id), do: from(r in query, where: r.id > ^id)

  defp look_at(resource, name, org_id, records, counts) do
    read = Lookup.read(resource, name, org_id, records)
    {found, unreadable} = Enum.split_with(records, &match?({:ok, _}, read[&1.id]))
    recorded = record(resource, name, org_id, found, read)
    %{counts | recorded: counts.recorded + recorded, unfinished: counts.unfinished + length(unreadable), changed: counts.changed + length(found) - recorded}
  end

  defp record(_resource, _name, _org_id, [], _read), do: 0

  defp record(resource, name, org_id, records, read) do
    repo = Lookup.repo!(resource)
    seen = Map.new(records, &{&1.id, token(Map.get(&1, name))})
    ids = Map.keys(seen)

    {:ok, recorded} =
      repo.transaction(fn ->
        # before the records: an erasure takes the vault's rows first too
        tokens = for {_id, token} <- seen, is_binary(token), do: token
        live = MapSet.new(repo.all(from(v in VaultRow, where: v.token in ^tokens and v.state == "active", order_by: v.token, lock: "FOR SHARE", select: v.token)))
        now = repo.all(from(r in resource, where: r.id in ^ids, order_by: r.id, lock: "FOR NO KEY UPDATE", select: {r.id, field(r, ^name)}))
        rows = for {id, value} <- now, token(value) == seen[id], do: Lookup.row(id, name, org_id, if(seen[id] in live, do: read[id] |> elem(1), else: []))
        Lookup.put(repo, rows)
        length(rows)
      end)

    recorded
  end

  defp token(%Samen.Masked{token: token}), do: token
  defp token(nil), do: nil
end
