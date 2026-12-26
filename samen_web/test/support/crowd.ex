defmodule Samen.WebTest.Crowd do
  @moduledoc """
  Many rows in one statement, and the statements a piece of code runs: for tests that a screen answers about all the data, and
  that it reads no more than what it shows.
  """

  alias Samen.WebTest.Repo

  @doc """
  `n` copies of the row of `record`, with new ids and each older than the one before (`newer: true`: newer), so that `record` is the
  last one of a list that shows the oldest first. `changes` names attributes and the value of each copy; `{:each, list}`
  gives copy number k the k-th of the list. A value kept in a vault belongs to one record, so a copy has none. The ids of the copies.
  """
  def copies!(%resource{id: id}, n, changes \\ %{}, opts \\ []) do
    column = fn name -> to_string(Ash.Resource.Info.attribute(resource, name).source) end
    table = AshPostgres.DataLayer.Info.table(resource)
    step = if opts[:newer], do: 1, else: -1

    vaulted = for %{name: name} <- Ash.Resource.Info.attributes(resource), Samen.Pii.Info.vault_routed?(resource, name), into: %{}, do: {name, nil}

    values =
      for g <- 1..n do
        row = %{column.(:id) => Ash.UUID.generate(), column.(:inserted_at) => DateTime.utc_now() |> DateTime.add(step * (60 + g)) |> DateTime.to_naive()}
        Enum.reduce(Map.merge(vaulted, changes), row, fn {name, value}, row -> Map.put(row, column.(name), value(value, g)) end)
      end

    Repo.query!(
      "INSERT INTO #{table} SELECT (jsonb_populate_record(t, v)).* FROM #{table} t, jsonb_array_elements($2::jsonb) v WHERE t.#{column.(:id)} = $1",
      [Ecto.UUID.dump!(id), values]
    )

    Enum.map(values, & &1[column.(:id)])
  end

  defp value({:each, list}, g), do: value(Enum.at(list, g - 1), g)
  defp value(%DateTime{} = at, _g), do: at |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
  defp value(value, _g), do: value

  @doc "What `fun` answers, and the text of every statement it ran: `{result, statements}`."
  def statements(fun) do
    me = self()
    id = {__MODULE__, make_ref()}
    :telemetry.attach(id, [:samen, :web_test, :repo, :query], fn _event, _times, %{query: query}, _config -> send(me, {id, query}) end, nil)

    try do
      result = fun.()
      {result, collect(id, [])}
    after
      :telemetry.detach(id)
    end
  end

  defp collect(id, acc) do
    receive do
      {^id, query} -> collect(id, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
