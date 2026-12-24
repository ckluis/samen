defmodule Samen.Automation.RunWorker do
  @moduledoc """
  The job an earlier release started a run with, on the queue `:automation`. This release starts its runs with
  `Samen.Automation.StepWorker`; this worker executes the jobs that were in the queue at the upgrade. Their arguments hold a
  list of actions, which `Samen.Automation.Definition.resolve/2` reads as the one step it is, and
  `Samen.Automation.Engine` executes it.
  """
  use Oban.Worker,
    queue: :automation,
    max_attempts: 3,
    unique: [keys: [:workflow_id, :event_id], period: 300, states: Oban.Job.states()]

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job), do: Samen.Automation.Engine.start(args, job)
end
