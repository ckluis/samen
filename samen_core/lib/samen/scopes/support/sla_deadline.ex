defmodule Samen.Scopes.Support.SlaDeadline do
  @moduledoc false
  # The deadline of a ticket (`sla_breach_at`) from its service level: the start of the ticket plus the `resolve_minutes` of the level. It
  # runs when a write changes the level. A ticket without a deadline gets one. One that came from the level before (`from_level?/3`) follows
  # the new level, and goes when there is none; one that somebody set, one that the write gives, and one that was missed stay. A level that
  # is not in use (`enabled: false`) sets none. `Samen.Scopes.Support.SlaTargets` is the other side: a level whose minutes change.
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Policy.StoredRow

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      cond do
        not Ash.Changeset.changing_attribute?(changeset, :sla_id) -> changeset
        is_nil(StoredRow.value(changeset, :sla_breach_at)) -> fill(changeset, Ash.Changeset.get_attribute(changeset, :sla_id))
        changeset.action_type == :update and not Ash.Changeset.changing_attribute?(changeset, :sla_breach_at) -> follow(changeset)
        true -> changeset
      end
    end)
  end

  @doc "Whether the deadline `at` is the one a level of `minutes` sets for a ticket that started at `start`. The two are taken a moment apart."
  def from_level?(at, start, minutes), do: abs(DateTime.diff(at, DateTime.add(start, minutes, :minute))) < 60

  defp follow(changeset) do
    stored = StoredRow.lock(changeset, [:sla_id, :sla_breach_at, :breached])

    with %{sla_id: before, sla_breach_at: %DateTime{} = at, breached: false} when before != nil <- stored,
         {:ok, %{resolve_minutes: minutes}} when is_integer(minutes) <- level(changeset, before),
         true <- from_level?(at, start(changeset), minutes) do
      changeset |> Ash.Changeset.force_change_attribute(:sla_breach_at, nil) |> fill(Ash.Changeset.get_attribute(changeset, :sla_id))
    else
      _ -> changeset
    end
  end

  defp fill(changeset, nil), do: changeset

  defp fill(changeset, sla_id) do
    case level(changeset, sla_id) do
      {:ok, %{enabled: true, resolve_minutes: minutes}} when is_integer(minutes) ->
        Ash.Changeset.force_change_attribute(changeset, :sla_breach_at, DateTime.add(start(changeset), minutes, :minute))

      {:ok, _none} ->
        changeset

      {:error, _reason} ->
        Ash.Changeset.add_error(changeset, field: :sla_id, message: "the service level could not be read")
    end
  end

  defp level(changeset, sla_id) do
    org_id = StoredRow.value(changeset, :org_id)

    # authz-scope: the level of the ticket's own organization; whoever may write the ticket gets its deadline
    changeset.resource
    |> Ash.Resource.Info.relationship(:sla)
    |> Map.fetch!(:destination)
    |> Ash.Query.filter(id == ^sla_id and org_id == ^org_id)
    |> Ash.read_one(authorize?: false)
  end

  # a ticket starts when it is made
  defp start(%{action_type: :create}), do: DateTime.utc_now(:second)

  defp start(changeset) do
    case StoredRow.value(changeset, :inserted_at) do
      %DateTime{} = at -> DateTime.truncate(at, :second)
      %NaiveDateTime{} = at -> at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)
      nil -> DateTime.utc_now(:second)
    end
  end
end
