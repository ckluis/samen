defmodule Samen.Automation.RunHold do
  @moduledoc false
  # The body of `Automation.Run`'s `:hold`, `:release`, `:postpone` and `:event_seen` actions (ADR-061 §6): a run between two
  # steps stops where it is, goes on from there, waits for a later time, or has seen the event it waits for. No step is passed,
  # so none of them is a move.
  #
  # Each applies only while the stored run is in the state and at the move the caller saw, and no job has begun its step. A
  # release also needs the hold the caller saw. A run whose time came while it was held falls due at its release.
  #
  # A run that has seen its event is due and waits for no record any more. That is stored, so an event that comes while the
  # workflow is stopped still ends the wait when it is started again.
  use Ash.Resource.Change

  require Ash.Expr

  alias Samen.Automation.RunStateGuard

  @impl true
  def change(changeset, [do: what], context) do
    changeset = changeset |> RunStateGuard.guard() |> RunStateGuard.change([unbegun: true], context)
    held_at = Ash.Changeset.get_data(changeset, :held_at)

    case what do
      :release when is_nil(held_at) ->
        Ash.Changeset.add_error(changeset, field: :held_at, message: "this run is not held")

      :release ->
        changeset
        |> Ash.Changeset.filter(Ash.Expr.expr(held_at == ^held_at))
        |> Ash.Changeset.force_change_attributes(%{held_at: nil, wake_at: wake_at(Ash.Changeset.get_data(changeset, :wake_at))})

      :hold ->
        changeset |> free() |> Ash.Changeset.force_change_attribute(:held_at, DateTime.utc_now())

      :postpone ->
        free(changeset)

      :event_seen ->
        changeset
        |> Ash.Changeset.filter(Ash.Expr.expr(not is_nil(wait_record_id)))
        |> Ash.Changeset.force_change_attributes(%{wake_at: DateTime.utc_now(), wait_resource: nil, wait_record_id: nil, wait_event: nil})
    end
  end

  defp free(changeset), do: Ash.Changeset.filter(changeset, Ash.Expr.expr(is_nil(held_at)))

  defp wake_at(nil), do: nil
  defp wake_at(wake_at), do: Enum.max([wake_at, DateTime.truncate(DateTime.utc_now(), :second)], DateTime)
end
