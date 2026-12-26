defmodule Samen.Automation.EventWorker do
  @moduledoc false
  # The job that ends a wait because its event came (ADR-061 §6). `Samen.Automation.EventCapture` puts it in the queue in the
  # transaction of the write, one for each run that waits for that record. It holds ids, the event, and the depth and chain of
  # the write; no value of the record.
  #
  # An event may come while the run is still at the step before the wait. The job then looks again until that step has ended,
  # and ends the wait that follows it. A run that has moved on in another way is left alone.
  use Oban.Worker, queue: :automation_steps, max_attempts: 3

  alias Samen.Automation.{Emails, Engine, RunRecord}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id, "org_id" => org_id, "seq" => seq, "event" => event} = args}) do
    before? = args["state"] == "running"

    case RunRecord.fetch(run_id, org_id) do
      # a held run stays where it is until somebody releases it
      {:ok, %{state: :running, step_seq: ^seq, held_at: held_at}} when before? -> {:snooze, if(held_at, do: 300, else: 2)}
      {:ok, %{state: :waiting, step_seq: at} = run} when at == seq or (before? and at == seq + 1) -> if waits?(run, args["record_id"], event), do: Engine.event(run, args), else: :ok
      {:ok, _moved_on_or_gone} -> :ok
      {:error, :unavailable} = error -> error
    end
  end

  defp waits?(run, record_id, event), do: run.wait_record_id == record_id and (to_string(run.wait_event) == event or (event == "replied" and Emails.awaits_reply?(run)))
end
