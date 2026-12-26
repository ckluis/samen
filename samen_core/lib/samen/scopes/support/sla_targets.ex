defmodule Samen.Scopes.Support.SlaTargets do
  @moduledoc false
  # A service level whose `resolve_minutes` change moves the deadline of its tickets with it, in the transaction of the write: of those that
  # are still open, were not missed, and have the deadline the level gave them. A deadline that somebody set stays.
  use Ash.Resource.Change

  import Ecto.Query

  alias Samen.Policy.StoredRow

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :resolve_minutes),
        do: Ash.Changeset.put_context(changeset, :minutes_before, StoredRow.lock(changeset, [:resolve_minutes]).resolve_minutes),
        else: changeset
    end)
    |> Ash.Changeset.after_action(fn changeset, level ->
      move(changeset.context[:minutes_before], level, StoredRow.value(changeset, :org_id))
      {:ok, level}
    end)
  end

  defp move(before, %{resolve_minutes: now, id: id} = level, org_id) when is_integer(before) and is_integer(now) and before != now do
    for ticket <- tickets(level.__struct__) do
      # authz-scope: the tickets of the level's own organization; whoever may change the level sets their deadline
      from(t in ticket,
        where: t.org_id == ^org_id and t.sla_id == ^id and t.breached == false,
        where: fragment("?::text NOT IN ('resolved', 'closed')", t.status),
        where: fragment("abs(extract(epoch FROM (? - ?)) - ? * 60) < 60", t.sla_breach_at, t.inserted_at, ^before),
        update: [set: [sla_breach_at: fragment("? + make_interval(mins => ?)", t.sla_breach_at, ^(now - before))]]
      )
      |> AshPostgres.DataLayer.Info.repo(ticket, :mutate).update_all([])
    end
  end

  defp move(_before, _level, _org_id), do: :ok

  # the resource of the same domain whose `:sla` is this one
  defp tickets(level) do
    for resource <- level |> Ash.Resource.Info.domain() |> Ash.Domain.Info.resources(),
        match?(%{destination: ^level}, Ash.Resource.Info.relationship(resource, :sla)),
        do: resource
  end
end
