defmodule Samen.Automation.StepWorker do
  @moduledoc """
  The job that runs one step of a workflow run (`Samen.Automation.Engine`), on the queue `:automation_steps`.

  The first job of a run holds the dispatch: the event, ids and the pinned definition. A later one also holds `run_id` and
  `seq`, the move that led to its step, and finds the definition on the run.

  The queue is its own because, while an upgrade replaces the application, the release before this one may still be
  running. It does not know the queue, so it never takes a job whose steps it would not understand.

  Jobs are unique by workflow and event, and a later job by its run and move as well (ADR-039 §4.6).
  """
  use Oban.Worker,
    queue: :automation_steps,
    max_attempts: 3,
    unique: [keys: [:workflow_id, :event_id, :run_id, :seq], period: 300, states: Oban.Job.states()]

  alias Samen.Automation.Engine

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => _} = args} = job), do: Engine.continue(args, job)
  def perform(%Oban.Job{args: args} = job), do: Engine.start(args, job)
end
