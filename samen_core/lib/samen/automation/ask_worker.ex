defmodule Samen.Automation.AskWorker do
  @moduledoc false
  # The job that tells the people who can decide that a run waits for them (ADR-061 §6). The move that takes the run to its
  # `person` step puts it in the queue in the same transaction, so a run that waits is always announced and one that does not is not.
  # It holds ids only.
  #
  # A run that has moved on by then is announced to nobody.
  use Oban.Worker, queue: :automation_steps, max_attempts: 3

  alias Samen.Automation.{Notices, RunRecord}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id, "org_id" => org_id, "seq" => seq}}) do
    case RunRecord.fetch(run_id, org_id) do
      # nobody can decide while Automation is off (`Samen.Suites`); "My decisions" has the question when it is on again
      {:ok, %{state: :waiting, step_seq: ^seq} = run} -> if(Samen.Suites.on?(:automation), do: Notices.ask(run), else: {:cancel, :suite_off})
      {:ok, _moved_on_or_gone} -> :ok
      {:error, :unavailable} = error -> error
    end
  end
end
