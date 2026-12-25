defmodule Samen.Jobs.OverdueHold do
  @moduledoc false
  # A scan leaves alone what fell due more than a day ago.
  #
  # A reminder, an escalation step, a sequence email or a schedule that is a day late is news to nobody: the clocks were off,
  # or the app was down. Sending it by itself would surprise the people who get it, and when many have piled up they would all
  # go out in the same minute. So a scan's read carries this preparation, and its rows older than `hold_after_seconds/0` wait
  # until a person releases or drops them (`Samen.Jobs.Overdue`, `mix samen.jobs.overdue`).
  #
  #     read :due_scan do
  #       pagination(keyset?: true, required?: false)
  #       prepare({Samen.Jobs.OverdueHold, due: :remind_at})
  #     end
  #
  # Nothing is stored: a row is held because of its own due time, for the scheduler and for the job it enqueued alike. The
  # resource also has the two update actions a person's answer runs, `:release_held` and `:drop_held`.
  #
  # `except_state:` names a state whose rows are never held. An agent's lapsed proposal uses it: ending it late does nothing
  # outside the app, and leaving it would keep it open to a decision.
  use Ash.Resource.Preparation

  require Ash.Query
  import Ash.Expr

  @hold_after_seconds 24 * 60 * 60

  @doc "How late, in seconds, a row may be and still run by itself: one day."
  @spec hold_after_seconds() :: pos_integer()
  def hold_after_seconds, do: @hold_after_seconds

  @doc "The latest due time that is held at `now`."
  @spec cutoff(DateTime.t()) :: DateTime.t()
  def cutoff(now \\ DateTime.utc_now()), do: DateTime.add(now, -@hold_after_seconds, :second)

  @impl true
  def prepare(query, opts, _context) do
    due = Keyword.fetch!(opts, :due)

    case opts[:except_state] do
      nil -> Ash.Query.filter(query, ^ref(due) > ^cutoff())
      state -> Ash.Query.filter(query, ^ref(due) > ^cutoff() or ^ref(:state) == ^state)
    end
  end

  @doc "Keep only the held rows: the opposite of what `prepare/3` keeps."
  @spec held(Ash.Query.t(), module()) :: Ash.Query.t()
  def held(query, resource) do
    opts = options(resource)
    query = Ash.Query.filter(query, ^ref(opts[:due]) <= ^cutoff())
    if opts[:except_state], do: Ash.Query.filter(query, ^ref(:state) != ^opts[:except_state]), else: query
  end

  @doc "The due-time attribute of a resource whose scan holds overdue rows, `nil` for any other resource."
  @spec due_attribute(module()) :: atom() | nil
  def due_attribute(resource), do: options(resource)[:due]

  defp options(resource) do
    resource
    |> Ash.Resource.Info.actions()
    |> Enum.filter(&(&1.type == :read))
    |> Enum.flat_map(& &1.preparations)
    |> Enum.find_value([], fn
      %{preparation: {__MODULE__, opts}} -> opts
      _other -> nil
    end)
  end
end
