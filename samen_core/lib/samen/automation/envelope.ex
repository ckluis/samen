defmodule Samen.Automation.Envelope do
  @moduledoc false
  # The arguments of a step's job, from the run alone (ADR-061 §6). While a run waits it has no job, so what started it is read
  # back from its row: ids, the event and the depth, as `Samen.Automation.EventCapture` wrote them. The names of the changed
  # fields belong to the moment of the event and are not kept: after a wait nothing counts as changed.

  @doc "The arguments of the job that runs the step `run` is at. The run needs its `org_id` and `definition`."
  @spec of_run(struct()) :: map()
  def of_run(run) do
    definition = run.definition || %{}
    trigger = to_string(run.trigger_kind || :resource_event)

    %{
      "org_id" => run.org_id,
      "workflow_id" => run.workflow_id,
      "run_id" => run.id,
      "seq" => run.step_seq,
      "resource_key" => definition["resource_key"],
      "record_id" => record_id(trigger, run.subject_ref),
      "subject_ref" => run.subject_ref,
      "trigger_kind" => trigger,
      "event" => if(trigger == "resource_event", do: definition["event"], else: trigger),
      # Stable for the run, so the ids of its messages stay the same when a job is delivered again.
      "event_id" => run.dispatch_key,
      "changed" => [],
      "depth" => run.depth || 0,
      "chain" => run.chain || []
    }
  end

  # `samen:<kind>:<id>`. A run by the clock or by hand that has no record names its workflow there.
  defp record_id(trigger, "samen:workflow:" <> _id) when trigger != "resource_event", do: nil

  defp record_id(_trigger, "samen:" <> rest) do
    case rest |> String.split(":") |> List.last() |> Ecto.UUID.cast() do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp record_id(_trigger, _none), do: nil
end
