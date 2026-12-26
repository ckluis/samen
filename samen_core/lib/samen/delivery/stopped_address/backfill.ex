defmodule Samen.Delivery.StoppedAddress.Backfill do
  @moduledoc false
  # `Samen.Delivery.StoppedAddress.backfill/0`: the persons on the lists that name them by id, a page at a time, each in a transaction of its own.

  import Ecto.Query, only: [from: 2]

  alias Samen.Delivery.{StoppedAddress, Suppression}
  alias Samen.Delivery.StoppedAddress.People

  @page 500

  @doc "Stop the addresses of everybody on the lists of `repo`."
  @spec run(module()) :: %{recorded: non_neg_integer(), without_address: non_neg_integer(), unfinished: non_neg_integer()}
  def run(repo) do
    lists = if StoppedAddress.used?(), do: lists(), else: []
    Enum.reduce(lists, %{recorded: 0, without_address: 0, unfinished: 0}, &pages(repo, &1, nil, &2))
  end

  # A bounce of a list says nothing of how permanent it was. "manual" is what an unsubscribe of a contact is listed as.
  defp lists do
    missing = from(s in StoppedAddress, where: is_nil(s.fingerprint), select: %{id: s.id, org_id: s.org_id, person_id: s.person_id})
    contacts = from(s in Suppression, where: s.reason in ["manual", "complaint"], select: %{id: s.id, org_id: s.org_id, person_id: s.subscriber_id})

    subscribers =
      for %{suppression: list} <- People.mounts() do
        from(s in list, where: s.active == true and s.reason in ^[:unsubscribed, :complained], select: %{id: s.id, org_id: s.org_id, person_id: s.subscriber_id})
      end

    [missing, contacts | subscribers]
  end

  defp pages(repo, list, after_id, counts) do
    rows = from(s in list, order_by: s.id, limit: @page) |> later(after_id) |> repo.all()
    counts = Enum.reduce(rows, counts, &Map.update!(&2, person(repo, &1), fn n -> n + 1 end))
    if length(rows) == @page, do: pages(repo, list, List.last(rows).id, counts), else: counts
  end

  defp later(query, nil), do: query
  defp later(query, id), do: from(s in query, where: s.id > ^id)

  defp person(repo, %{org_id: org_id, person_id: person_id}) do
    found = StoppedAddress.find(repo, org_id, person_id)
    {:ok, result} = repo.transaction(fn -> StoppedAddress.stop(repo, org_id, person_id, found) end)
    result
  end
end
