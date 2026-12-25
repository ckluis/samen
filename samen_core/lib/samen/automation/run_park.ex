defmodule Samen.Automation.RunPark do
  @moduledoc false
  # The body of `Automation.Run`'s `:park` and `:unpark` actions: puts a run into a form the release before reads, and takes
  # it out again with nothing lost (ADR-061 §4).
  #
  # A run that waits, or is held between two steps, is parked as skipped, `:killed`. A run that ended with an error kind that release has no name for
  # (`unreadable_kinds/0`) keeps its state and shows `:action_failed`; its own kind stands as the last entry of its outcome.
  # `parked_state` holds the state before. An open run comes back held.
  #
  # Both apply only while the stored run is as the caller read it. A run there is nothing to park of, or that is not parked, is
  # refused.
  use Ash.Resource.Change

  alias Samen.Automation.RunStateGuard

  @unreadable [:invalid_definition, :recipient_unresolved, :socket_closed_remotely, :already_open, :too_many_open_runs, :too_many_moves]

  @doc "The error kinds the release before cannot read."
  @spec unreadable_kinds() :: [atom()]
  def unreadable_kinds, do: @unreadable

  @impl true
  def change(changeset, opts, _context) do
    run = changeset.data
    changes = if opts[:restore], do: restored(run), else: parked(run)

    case changes do
      {:refused, message} -> Ash.Changeset.add_error(changeset, field: :parked_state, message: message)
      changes -> changeset |> Ash.Changeset.force_change_attributes(changes) |> RunStateGuard.guard() |> as_read(run.parked_state)
    end
  end

  defp as_read(changeset, nil), do: Ash.Changeset.filter(changeset, Ash.Expr.expr(is_nil(parked_state)))
  defp as_read(changeset, parked), do: Ash.Changeset.filter(changeset, Ash.Expr.expr(parked_state == ^parked))

  defp parked(%{state: state}) when state in [:waiting, :running], do: %{parked_state: state, state: :skipped, error_kind: :killed}

  defp parked(%{error_kind: kind} = run) when kind in @unreadable do
    entry = %{"status" => "parked", "error_kind" => Atom.to_string(kind)}
    %{parked_state: run.state, error_kind: :action_failed, outcome: List.wrap(run.outcome) ++ [entry]}
  end

  defp parked(_run), do: {:refused, "the release before can read this run as it is"}

  defp restored(%{parked_state: nil}), do: {:refused, "this run is not parked"}

  defp restored(%{parked_state: state}) when state in [:waiting, :running],
    do: %{parked_state: nil, state: state, error_kind: nil, held_at: DateTime.utc_now()}

  defp restored(run) do
    {%{"error_kind" => kind}, outcome} = List.pop_at(run.outcome, -1)
    %{parked_state: nil, error_kind: Enum.find(@unreadable, &(Atom.to_string(&1) == kind)), outcome: outcome}
  end
end
