defmodule Samen.Policy.StoredRow do
  @moduledoc """
  The row a write is about to change, as it is stored now. A rule about what a record already is reads this in a `before_action`:
  `changeset.data` is what the caller loaded, maybe long ago.
  """

  require Ash.Query

  @doc """
  The stored `fields` of the changeset's record, its row locked until the write's transaction ends. An archived row counts too. A row
  that is gone answers with the caller's record: the write itself then finds nothing to change.
  """
  @spec lock(Ash.Changeset.t(), [atom()]) :: Ash.Resource.Record.t()
  def lock(%{resource: resource, data: data}, fields) do
    actions = Enum.filter([:read, :archived], &Ash.Resource.Info.action(resource, &1))
    Enum.find_value(actions, data, &read(resource, &1, data.id, fields))
  end

  defp read(resource, action, id, fields) do
    resource
    |> Ash.Query.for_read(action)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id | fields])
    |> Ash.Query.lock(:for_update)
    # authz-scope: one row by the primary key of the record the write was already allowed to change
    |> Ash.read_one!(authorize?: false)
  end
end
