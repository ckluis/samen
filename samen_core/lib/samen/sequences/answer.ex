defmodule Samen.Sequences.Answer do
  @moduledoc false
  # A person decides about an email whose fate is not known: the provider gave an error that may hide an accepted email, or the worker died
  # after it took the email. The enrollment is paused at that step (`Samen.Sequences.ask/1`).
  #
  #   * `answer: :go_on` leaves the email as it is and goes on to the next step.
  #   * `answer: :send_again` writes a new email for the step. The contact may then get it twice, which is why no machine does this.
  #
  # It is refused when there is nothing to decide, and when somebody else decided first. An archived sequence sends nothing again either.
  use Ash.Resource.Change

  alias Samen.Sequences
  alias Samen.Sequences.Mount

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      mount = Mount.of(changeset.resource)
      seen = changeset.data
      enrollment = Sequences.lock(mount, seen.id, seen.org_id)

      with %{status: :paused} <- enrollment,
           # the answer is about the step the person saw
           true <- seen.status == :paused and seen.current_step == enrollment.current_step,
           {:ok, rows} <- Sequences.step_sends(mount.step_send, enrollment),
           true <- Sequences.undecided?(rows),
           {:ok, sequence} <- Sequences.fetch(mount.sequence, enrollment.sequence_id, enrollment.org_id),
           # an archived sequence sends nothing, also not again
           {:send, true} <- {:send, opts[:answer] == :go_on or not Sequences.archived?(sequence)},
           {:ok, attrs} <- answer(opts[:answer], mount, enrollment, sequence) do
        Ash.Changeset.force_change_attributes(changeset, Map.put(attrs, :paused_reason, nil))
      else
        {:send, false} ->
          Ash.Changeset.add_error(changeset, field: :status, message: Sequences.archived_message())

        _nothing_to_decide ->
          Ash.Changeset.add_error(changeset, field: :status, message: "there is no email here that waits for a decision")
      end
    end)
  end

  defp answer(:go_on, _mount, enrollment, sequence), do: {:ok, Sequences.next(%{enrollment | status: :active}, sequence)}

  defp answer(:send_again, mount, enrollment, _sequence) do
    with {:ok, _row} <- Sequences.create_step_send(mount.step_send, enrollment),
         do: {:ok, %{status: :active, next_send_at: DateTime.truncate(DateTime.utc_now(), :second)}}
  end
end
