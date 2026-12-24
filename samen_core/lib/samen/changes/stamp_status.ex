defmodule Samen.Changes.StampStatus do
  @moduledoc """
  Keeps the date that belongs to a status: `field` is filled when a write moves the record into `status`, and emptied when a write
  moves it out again. A date the write itself gives is kept as given.

      change({Samen.Changes.StampStatus, status: :completed, field: :completed_at})
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _context) do
    status = Keyword.fetch!(opts, :status)
    field = Keyword.fetch!(opts, :field)
    before = if changeset.action_type == :create, do: nil, else: Map.get(changeset.data, :status)
    now = Ash.Changeset.get_attribute(changeset, :status)

    cond do
      Ash.Changeset.changing_attribute?(changeset, field) or now == before -> changeset
      now == status -> Ash.Changeset.force_change_attribute(changeset, field, DateTime.truncate(DateTime.utc_now(), :second))
      before == status -> Ash.Changeset.force_change_attribute(changeset, field, nil)
      true -> changeset
    end
  end
end
