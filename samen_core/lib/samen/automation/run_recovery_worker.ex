defmodule Samen.Automation.RunRecoveryWorker do
  @moduledoc """
  Ends the workflow runs whose job never came back (ADR-039 §4.6), every ten minutes from `Samen.Jobs.default_crontab/0`.

  A job whose node died is picked up again after `Samen.Jobs.rescue_after/0` and ends its own run. When its attempts were
  used up there is no such retry, and the run would stay `:running`. This worker finds a run that has been running for twice
  that time and ends it as failed, `:internal_error`. Its actions are not repeated: which of them happened is not known.

  Each ended run is reported by name (`run_recovery_interrupted`) with its organisation. A host without a run log has
  nothing to end.
  """
  use Oban.Worker, queue: :automation_timers, max_attempts: 3, unique: [period: 60]

  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.RunRecord

  @batch 500

  @impl Oban.Worker
  def perform(_job) do
    if run_module = Automation.run_module(), do: Enum.each(lost(run_module), &finish/1)
    :ok
  end

  defp lost(run_module) do
    cutoff = DateTime.add(DateTime.utc_now(), -2 * Samen.Jobs.rescue_after(), :millisecond)

    run_module
    |> Ash.Query.filter(state == :running and started_at < ^cutoff)
    |> Ash.Query.ensure_selected([:org_id, :started_at, :state])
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
