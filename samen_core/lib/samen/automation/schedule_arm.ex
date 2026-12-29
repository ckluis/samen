defmodule Samen.Automation.ScheduleArm do
  @moduledoc false
  # Gives a saved schedule its next fire time (ADR-039 §4.1). The scan finds a workflow by `next_fire_at`, so a schedule
  # without one would never run.
  #
  # On a create or update of a workflow whose trigger is a schedule, the time is computed from `schedule_cron`:
  #
  #   * when it has none, or the cron expression, its zone or the trigger changed;
  #   * when the workflow becomes active and its stored time has passed: a pause skips what fell due during it.
  #
  # A caller that sets `next_fire_at` itself is left alone. A new or changed expression that cannot be read is refused, as is
  # an active schedule without one: neither has a next time. On the operator's `:drop_held` the time always moves on.
  #
  # The expression is read in the workflow's `schedule_time_zone`, and in UTC when it has none (ADR-065). A workflow that becomes a schedule
  # and names no zone gets the default of its organization; from then on the zone is the workflow's own.
  use Ash.Resource.Change

  alias Samen.Automation.NextFire
  alias Samen.Identity.TimeZone
  alias Samen.TimeZones

  @utc "Etc/UTC"

  @impl true
  def change(changeset, _opts, _context) do
    changeset = zoned(changeset)

    cond do
      changeset.action.name == :drop_held -> arm(changeset)
      Ash.Changeset.get_attribute(changeset, :trigger_kind) != :schedule -> changeset
      Ash.Changeset.changing_attribute?(changeset, :next_fire_at) -> changeset
      rearm?(changeset) -> arm(changeset)
      true -> changeset
    end
  end

  @doc """
  The next time the schedule of a workflow names after `now`, whole seconds, UTC; `nil` when the expression cannot be read or never matches.
  A stored zone that the database of the zones no longer knows is read as UTC, and reported.
  """
  @spec next_fire(term(), term(), DateTime.t()) :: DateTime.t() | nil
  def next_fire(cron, time_zone, now \\ DateTime.utc_now()), do: NextFire.at(cron, zone(time_zone), now)

  defp zone(nil), do: @utc

  defp zone(time_zone) do
    if TimeZones.known?(time_zone) do
      time_zone
    else
      Samen.Observability.Failure.report(:schedule_time_zone, nil, :unknown_time_zone)
      @utc
    end
  end

  defp zoned(changeset) do
    if new_schedule?(changeset) and is_nil(Ash.Changeset.get_attribute(changeset, :schedule_time_zone)),
      do: Ash.Changeset.force_change_attribute(changeset, :schedule_time_zone, TimeZone.of_recipient(Ash.Changeset.get_attribute(changeset, :org_id))),
      else: changeset
  end

  defp new_schedule?(changeset),
    do: Ash.Changeset.get_attribute(changeset, :trigger_kind) == :schedule and (changeset.action.type == :create or Ash.Changeset.changing_attribute?(changeset, :trigger_kind))

  defp rearm?(changeset) do
    changed? = Enum.any?([:schedule_cron, :schedule_time_zone, :trigger_kind], &Ash.Changeset.changing_attribute?(changeset, &1))
    next = Ash.Changeset.get_attribute(changeset, :next_fire_at)
    changed? or is_nil(next) or (activated?(changeset) and DateTime.compare(next, DateTime.utc_now()) == :lt)
  end

  defp activated?(changeset),
    do: Ash.Changeset.changing_attribute?(changeset, :status) and Ash.Changeset.get_attribute(changeset, :status) == :active

  defp arm(changeset) do
    cron = Ash.Changeset.get_attribute(changeset, :schedule_cron)

    case next_fire(cron, Ash.Changeset.get_attribute(changeset, :schedule_time_zone)) do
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
