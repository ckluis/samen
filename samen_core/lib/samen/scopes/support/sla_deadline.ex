defmodule Samen.Scopes.Support.SlaDeadline do
  @moduledoc """
  Fills the deadline of a ticket (`sla_breach_at`) from its service level: the start of the ticket plus the `resolve_minutes` of the
  level. It runs when a write links a level and the ticket has no deadline; a deadline that is there, or that the write gives, stays.
  A level that is not in use (`enabled: false`) sets none.
  """
  use Ash.Resource.Change

  require Ash.Query

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :sla_id) and is_nil(Ash.Changeset.get_attribute(changeset, :sla_breach_at)),
        do: fill(changeset, Ash.Changeset.get_attribute(changeset, :sla_id)),
        else: changeset
    end)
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

  # the level of the ticket's own organization, read by the framework: whoever may write the ticket gets its deadline
  defp level(changeset, sla_id) do
    org_id = Ash.Changeset.get_attribute(changeset, :org_id)

    changeset.resource
    |> Ash.Resource.Info.relationship(:sla)
    |> Map.fetch!(:destination)
    |> Ash.Query.filter(id == ^sla_id and org_id == ^org_id)
    |> Ash.read_one(authorize?: false)
  end

  defp start(%{action_type: :create}), do: DateTime.truncate(DateTime.utc_now(), :second)
  defp start(%{data: %{inserted_at: %DateTime{} = at}}), do: DateTime.truncate(at, :second)
  defp start(%{data: %{inserted_at: %NaiveDateTime{} = at}}), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)
  defp start(_changeset), do: DateTime.truncate(DateTime.utc_now(), :second)
end
