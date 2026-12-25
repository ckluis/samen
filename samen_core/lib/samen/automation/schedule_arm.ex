defmodule Samen.Automation.ScheduleArm do
  @moduledoc false
  # Gives a saved schedule its next fire time (ADR-039 §4.1). The scan finds a workflow by `next_fire_at`, so a schedule
  # without one would never run.
  #
  # On a create or update of a workflow whose trigger is a schedule, the time is computed from `schedule_cron`:
  #
  #   * when it has none, or the cron expression or the trigger changed;
  #   * when the workflow becomes active and its stored time has passed: a pause skips what fell due during it.
  #
  # A caller that sets `next_fire_at` itself is left alone. A new or changed expression that cannot be read is refused, as is
  # an active schedule without one: neither has a next time. On the operator's `:drop_held` the time always moves on.
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      changeset.action.name == :drop_held -> arm(changeset)
      Ash.Changeset.get_attribute(changeset, :trigger_kind) != :schedule -> changeset
      Ash.Changeset.changing_attribute?(changeset, :next_fire_at) -> changeset
      rearm?(changeset) -> arm(changeset)
      true -> changeset
    end
  end

  @doc "The next time `cron` names after `now`, whole seconds, UTC; `nil` when the expression cannot be read or never matches."
  @spec next_fire(term(), DateTime.t()) :: DateTime.t() | nil
  def next_fire(cron, now \\ DateTime.utc_now())

  def next_fire(cron, now) when is_binary(cron) do
    with {:ok, expression} <- Oban.Cron.Expression.parse(cron),
         %DateTime{} = next <- Oban.Cron.Expression.next_at(expression, now) do
      DateTime.truncate(next, :second)
    else
      _unreadable -> nil
    end
  end

  def next_fire(_none, _now), do: nil

  defp rearm?(changeset) do
    changed? = Enum.any?([:schedule_cron, :trigger_kind], &Ash.Changeset.changing_attribute?(changeset, &1))
    next = Ash.Changeset.get_attribute(changeset, :next_fire_at)
    changed? or is_nil(next) or (activated?(changeset) and DateTime.compare(next, DateTime.utc_now()) == :lt)
  end

  defp activated?(changeset),
    do: Ash.Changeset.changing_attribute?(changeset, :status) and Ash.Changeset.get_attribute(changeset, :status) == :active

  defp arm(changeset) do
    cron = Ash.Changeset.get_attribute(changeset, :schedule_cron)

    case next_fire(cron) do
      %DateTime{} = next ->
        Ash.Changeset.force_change_attribute(changeset, :next_fire_at, next)

      nil ->
        if refusable?(changeset, cron),
          do: Ash.Changeset.add_error(changeset, field: :schedule_cron, message: "this is not a schedule: use five cron fields, such as 0 9 * * 1"),
          else: changeset
    end
  end

  # A draft may still lack its schedule. A stored expression that cannot be read does not stop a rename or a pause.
  defp refusable?(changeset, cron) when cron in [nil, ""], do: Ash.Changeset.get_attribute(changeset, :status) == :active
  defp refusable?(changeset, _cron), do: changeset.action.type == :create or Ash.Changeset.changing_attribute?(changeset, :schedule_cron) or activated?(changeset)
end
