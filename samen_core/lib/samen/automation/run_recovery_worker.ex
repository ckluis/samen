defmodule Samen.Automation.RunRecoveryWorker do
  @moduledoc """
  Ends the workflow runs whose job never came back (ADR-039 §4.6), every ten minutes from `Samen.Jobs.default_crontab/0`.

  A job whose node died is picked up again after `Samen.Jobs.rescue_after/0` and ends its own run. When its attempts were
  used up there is no such retry, and the run would stay `:running`. This worker ends such a run as failed, `:internal_error`.
  Its actions are not repeated: which of them happened is not known. A run is lost when

    * the lease of the step it began has passed: twice that time, from the step's own start, so a run of many steps is as
      safe as a run of one;
    * an earlier release started it, so it has no step and no lease, and it has been running for twice that time;
    * it moved to a step a day ago, no job has begun it, and it is not held.

  Each ended run is reported by name (`run_recovery_interrupted`) with its organisation. A host without a run log has
  nothing to end, and while Automation is off (`Samen.Suites`) no run is.
  """
  use Oban.Worker, queue: :automation_timers, max_attempts: 3, unique: [period: 60]

  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.RunRecord

  @batch 500

  @impl Oban.Worker
  def perform(_job) do
    if run_module = Samen.Suites.on?(:automation) && Automation.run_module(), do: Enum.each(lost(run_module), &finish/1)
    :ok
  end

  defp lost(run_module) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -2 * Samen.Jobs.rescue_after(), :millisecond)
    never_begun = DateTime.add(now, -1, :day)

    run_module
    |> Ash.Query.filter(
      state == :running and
        (lease_until < ^now or (is_nil(current_step) and started_at < ^cutoff) or
           (not is_nil(current_step) and is_nil(lease_until) and is_nil(held_at) and updated_at < ^never_begun))
    )
    |> Ash.Query.ensure_selected([:org_id, :started_at, :state, :outcome])
    |> Ash.Query.sort(started_at: :asc)
    |> Ash.Query.limit(@batch)
    # authz-scope: the recovery sweep over every organisation; each run is ended by its own id
    |> Ash.read!(authorize?: false)
  end

  defp finish(run) do
    Samen.Observability.Failure.report_write(:run_recovery_interrupted, run.org_id, :stopped_part_way)
    RunRecord.fail!(run, [], :internal_error)
  end
end
