defmodule Samen.Automation.DispatchWorker do
  @moduledoc """
  E1 dispatch (ADR-039 §3.3, §4.3) — the fan-out job. Given a trigger envelope, it
  finds the active workflows that match and enqueues one `Samen.Automation.StepWorker`
  per match (Oban-unique on `{workflow_id, event_id}`, the §4.6 tier-1 dedupe: a
  retried DispatchWorker cannot double-enqueue a run).

  Queue `:automation`, `max_attempts 1` — the next event/scan is the retry, not this
  job (ADR-039 §4.3). Enqueued from three sources with the same envelope shape:
  resource-event capture (§4.2), the schedule scan (§4.1), and manual "Run now" (§4.1).

  ## Kill-switch (first of two checks — ADR-039 §8.4)

  Dispatch enqueues NO run for a workflow that is not `status == :active` or has
  `disabled_by_operator_at` set (both switches). This is the "no new runs enqueued"
  half; `Samen.Automation.Engine` re-checks at run start (the already-queued half).

  ## Definition pinning (T162 — ADR-039 §8.5)

  This is the ONE place a run's definition is pinned, because it is the only place
  that holds the matched workflow at the moment the run comes into existence: the
  `steps`/`conditions`/`resource_key` snapshot and its content digest are stamped
  into the `StepWorker` job args here (`Samen.Automation.Definition.put_pin/2`), and
  `RunRecord` copies them onto the Run row from those same args. A tenant edit landing
  after this point — or an Oban retry of the job after one — can no longer change what
  the run executes. Only the DEFINITION is pinned; the kill-switches, the owner and
  the subject stay live-read when the run executes.

  ## Loop + depth guards (ADR-039 §4.7 guards 1-2)

  A candidate workflow whose id already appears in the envelope `chain` is skipped
  (`:loop` — a workflow can never re-fire itself transitively); an envelope past the
  `automation_max_depth` cap is skipped (`:depth_exceeded`). T39 records these as
  no-enqueue skips; T42 makes them visible Run rows.
  """
  use Oban.Worker, queue: :automation, max_attempts: 1

  require Logger
  import Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{Definition, RunRecord, Steps, StepWorker}

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    workflow_mod = Automation.workflow_module()

    cond do
      # what happened while Automation is off (`Samen.Suites`) starts no workflow, not later either
      not Samen.Suites.on?(:automation) -> {:cancel, :suite_off}
      is_nil(workflow_mod) -> :ok
      true -> dispatch(workflow_mod, args)
    end
  end

  defp dispatch(workflow_mod, args) do
    trigger_kind = args["trigger_kind"] || "resource_event"

    workflow_mod
    |> matching_workflows(args, trigger_kind)
    |> Enum.each(fn wf -> maybe_enqueue_run(wf, args) end)

    :ok
  rescue
    e ->
      Logger.warning("[Automation.DispatchWorker] dispatch raised: #{Exception.message(e)}")
      {:error, e}
  end

  # resource_event: match the org's active workflows for this resource_key + event.
  # The workflow and the queued event may each carry the resource's current or former name.
  defp matching_workflows(mod, args, "resource_event") do
    resource_keys = Samen.Suite.Names.names_of(args["resource_key"] || "")

    mod
    |> filter(org_id == ^args["org_id"])
    |> filter(resource_key in ^resource_keys)
    |> filter(trigger_kind == :resource_event)
    |> filter(event == ^event_atom(args["event"]))
    |> filter(status == :active)
    |> filter(is_nil(disabled_by_operator_at))
    |> pinnable()
    |> Ash.read!(authorize?: false)
  end

  # schedule / manual: the envelope names the single workflow directly; still honor
  # the kill-switch at dispatch, and only within the envelope's own organisation.
  defp matching_workflows(mod, args, _schedule_or_manual) do
    case {args["workflow_id"], args["org_id"]} do
      {wid, org_id} when is_nil(wid) or is_nil(org_id) ->
        []

      {wid, org_id} ->
        mod
        |> filter(id == ^wid and org_id == ^org_id)
        |> filter(status == :active)
        |> filter(is_nil(disabled_by_operator_at))
        |> pinnable()
        |> Ash.read!(authorize?: false)
    end
  end

  # T162: the pin is only as complete as the read that feeds it — select the
  # definition fields (and `org_id`, which is not selected by default) explicitly
  # rather than relying on the default selection staying what it is today.
  defp pinnable(query) do
    Ash.Query.ensure_selected(query, [:actions, :conditions, :resource_key, :event, :steps, :steps_from_digest, :org_id])
  end

  defp maybe_enqueue_run(wf, args) do
    chain = List.wrap(args["chain"] || [])
    depth = args["depth"] || 0

    cond do
      to_string(wf.id) in Enum.map(chain, &to_string/1) ->
        # :loop — a workflow cannot re-fire itself transitively. No run
        # job is ever enqueued for this guard, so record the skip directly
        # (ADR-039 §8.1 "T39 records these as no-enqueue skips; T42 makes them
        # visible Run rows").
        record_no_enqueue_skip(wf, args, :loop)

      depth > Automation.max_depth() ->
        # :depth_exceeded — bounded cascades only.
        record_no_enqueue_skip(wf, args, :depth_exceeded)

      true ->
        run_args =
          args
          |> Map.put("workflow_id", to_string(wf.id))
          |> Map.put_new("event_id", Ecto.UUID.generate())
          # T162 — PIN THE DEFINITION HERE, the one place that holds the matched
          # rule at the moment the run comes into existence. Before this, the job
          # carried only `workflow_id` and the worker re-read the rule at perform
          # time, so a tenant edit (or a retry after one) changed what an
          # already-triggered run executed. The snapshot travels in the args, so
          # every attempt of this job — first try and every retry — executes the
          # same definition. `Samen.Automation.RunRecord` copies it onto the Run
          # row from these same args, which is what makes the historical row
          # interpretable. Only the DEFINITION is pinned: the kill-switches, the
          # owner and the subject stay live-read at perform (ADR-039 §8.4/§4.5).
          |> Definition.put_pin(wf)

        case Oban.insert(StepWorker.new(run_args, queue: queue(run_args))) do
          {:ok, _job} -> :ok
          {:error, reason} -> enqueue_failed(args, reason)
        end
    end
  end

  defp queue(run_args), do: run_args |> Map.fetch!(Definition.pin_key()) |> Definition.with_steps() |> Map.get("steps") |> Steps.queue()

  @doc false
  # `Oban.insert/1` answered `{:error, changeset}`: the changeset's `changes.args` is the whole job envelope, including the
  # pinned definition. Reported by NAME (the cause modules), with the org, never the value: and a write that did not happen is a write failure.
  def enqueue_failed(args, reason) do
    Samen.Observability.Failure.report_write(:automation_run_enqueue, args["org_id"], reason)
  end

  # No run job exists for these guards (the loop/depth cap fires BEFORE
  # enqueue) — write the terminal Run row directly. `event_id` defaults exactly
  # like the enqueue path so the dispatch_key is stable/reproducible.
  defp record_no_enqueue_skip(wf, args, reason) do
    args =
      args
      |> Map.put_new("event_id", Ecto.UUID.generate())
      # T162: these rows execute nothing, but they are still Run rows — pin the
      # definition that WOULD have run so every row in the log is interpretable
      # by the same rule, with no "except these two reasons" carve-out.
      |> Definition.put_pin(wf)

    run = RunRecord.open!(wf, args)
    RunRecord.skip!(run, reason)
    :ok
  end

  defp event_atom("created"), do: :created
  defp event_atom("updated"), do: :updated
  defp event_atom("destroyed"), do: :destroyed
  defp event_atom(e) when is_atom(e), do: e

  # An event that is not one of the three (and not an existing atom) RAISES here and `perform/1` answers
  # `{:error, e}`: it used to read as `:created`, dispatching the created-workflows for an event that never was.
  defp event_atom(other), do: String.to_existing_atom(other)
end
