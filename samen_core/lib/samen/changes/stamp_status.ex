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

    Ash.Changeset.before_action(changeset, fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :status) and not Ash.Changeset.changing_attribute?(changeset, field),
        do: stamp(changeset, status, field, before(changeset), Ash.Changeset.get_attribute(changeset, :status)),
        else: changeset
    end)
  end

  defp stamp(changeset, status, field, before, status) when before != status,
    do: Ash.Changeset.force_change_attribute(changeset, field, DateTime.utc_now(:second))

  defp stamp(changeset, status, field, status, now) when now != status, do: Ash.Changeset.force_change_attribute(changeset, field, nil)
  defp stamp(changeset, _status, _field, _before, _now), do: changeset

  defp before(%{action_type: :create}), do: nil
  defp before(changeset), do: Samen.Policy.StoredRow.lock(changeset, [:status]).status
end
