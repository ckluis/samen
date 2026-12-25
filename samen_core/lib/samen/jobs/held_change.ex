defmodule Samen.Jobs.HeldChange do
  @moduledoc false
  # The guard of `:release_held` and `:drop_held` (`Samen.Jobs.OverdueHold`): the update applies only while the stored row
  # still has the due time the person saw, and only if that time is held. A row that was released, dropped or moved on in the
  # meantime is refused as stale.
  #
  # With `release: true` the row falls due now. `shift:` names other times that keep their distance to it: an escalation
  # counts its later steps from its deadline, so the deadline moves along.
  use Ash.Resource.Change

  alias Samen.Jobs.OverdueHold

  @impl true
  def change(changeset, opts, _context) do
    due = Keyword.fetch!(opts, :due)

    case Ash.Changeset.get_data(changeset, due) do
      %DateTime{} = at ->
        if DateTime.compare(at, OverdueHold.cutoff()) == :gt,
          do: Ash.Changeset.add_error(changeset, field: due, message: "is not held: it is less than a day late"),
          else: changeset |> Ash.Changeset.filter([{due, [eq: at]}]) |> release(due, at, opts)

      _unread ->
        Ash.Changeset.add_error(changeset, field: due, message: "the due time of this record is unknown")
    end
  end

  defp release(changeset, due, at, opts) do
    if opts[:release] do
      now = DateTime.truncate(DateTime.utc_now(), :second)
      changeset = Ash.Changeset.force_change_attribute(changeset, due, now)

      opts
      |> Keyword.get(:shift, [])
      |> Enum.reduce(changeset, fn name, changeset ->
        time = Ash.Changeset.get_data(changeset, name)
        Ash.Changeset.force_change_attribute(changeset, name, DateTime.add(time, DateTime.diff(now, at), :second))
      end)
    else
      changeset
    end
  end
end
