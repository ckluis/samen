defmodule Samen.Automation.Engine do
  @moduledoc false
  # The one engine that executes workflow runs (ADR-039 §3.3, §4.4-§4.6; ADR-061 §5). `Samen.Automation.StepWorker` calls it
  # for every run this release starts, `Samen.Automation.RunWorker` for the jobs an earlier release left in the queue.
  #
  # `start/2` takes the dispatch of an event:
  #
  #   1. **Kill-switch** (§8.4) - a run of a paused or stopped workflow ends `:skipped`.
  #   2. **Steps** - a definition the engine cannot follow ends the run `:skipped`, `:invalid_definition`. It never runs as a
  #      workflow that does nothing.
  #   3. **Owner** (§4.5) - the run acts as the workflow's owner, with the role that person has now.
  #   4. **Record** - read again, in the workflow's organisation, projected to the condition-eligible attributes (INV-1).
  #   5. **Conditions** (§4.4) - unmet or unreadable conditions end the run `:skipped`.
  #   6. **The first move** (`Samen.Automation.Advance`) - one job wins it, and that job runs the first step (§4.6).
  #
  # A step then runs its actions (`Samen.Automation.Compile`) or judges its conditions, and its outcome is the next move. When
  # that leads to another step, the move puts the job for it in the queue, in the same transaction. `continue/2` takes that
  # job. It reads the switches, the owner and the record again: a run does not go on with rights somebody lost.
  #
  # ## The definition is pinned, the guards are live (ADR-039 §8.5)
  #
  # What a run executes was fixed when its event was dispatched (`Samen.Automation.Definition`); an edit since then does not
  # change it. Whether it may run is read from the workflow as it is now.
  #
  # ## A step runs once
  #
  # A step that began has a lease (`lease_until`). A job that is delivered again finds it and repeats nothing: which actions
  # happened is not known, so the run ends `:failed`, `:internal_error`. A failed READ before the actions is another matter:
  # the job is retried, and its last attempt ends the run.
  #
  # ## A run that waits, and a run that is held
  #
  # At a `wait` step the run is a row with a time (`wake_at`) and no job. The `:step_due` scan calls `wake/1` each minute for
  # the runs whose time has come. A wait for a date of the record reads the record when the step is entered and again when it
  # comes due, so a date that was moved to later is waited for.
  #
  # A run that is between two steps, or due, while its workflow is paused or stopped or its owner has left is held: it stays
  # where it is (`held_at`) until the workflow is started again (`Samen.Automation.ReleaseHeld`). A run that has not begun is
  # skipped, `:killed`, as before.
  #
  # A host without a run log has no row to move. There one job walks the steps, on Oban's uniqueness alone.

  require Logger
  import Ash.Query

  alias Samen.Automation

  alias Samen.Automation.{
    Advance,
    AskWorker,
    Breaker,
    Compile,
    Condition,
    Context,
    Definition,
    Emails,
    EmailWorker,
    NonPiiPredicates,
    Envelope,
    Notices,
    RunRecord,
    Runs,
    StepWorker,
    Steps
  }

  @doc "Start the run of one dispatch and run its first step. `args` is the dispatch envelope with the pinned definition."
  @spec start(map(), %Oban.Job{}) :: :ok | {:error, term()}
  def start(args, job) do
    case Automation.workflow_module() do
      nil -> :ok
      workflow_mod -> run(workflow_mod, Definition.taken_over(args), job)
    end
  end

  @doc "Run the step a run has moved to. `args` is the envelope with `run_id` and `seq`, the move that led to the step."
  @spec continue(map(), %Oban.Job{}) :: :ok | {:snooze, pos_integer()} | {:error, term()}
  def continue(%{"run_id" => run_id, "seq" => seq} = args, job) do
    case RunRecord.fetch(run_id, args["org_id"]) do
      {:ok, %{state: :running, step_seq: ^seq, lease_until: nil, held_at: nil} = run_row} -> go_on(run_row, args, job)
      {:ok, %{state: :running, step_seq: ^seq} = run_row} when job.attempt > 1 -> interrupted(run_row, args["org_id"])
      # The run has moved on or ended, or another job is at this step.
      {:ok, _moved_on_or_gone} -> :ok
      {:error, :unavailable} = error -> error
    end
  end

  defp go_on(run_row, args, job) do
    definition = Definition.with_steps(run_row.definition || %{})
    fail = fn reason -> RunRecord.fail!(run_row, [], reason) end

    with {:ok, wf} <- load_workflow(Automation.workflow_module(), args["workflow_id"], args["org_id"]),
         :ok <- kill_switch(wf),
         :ok <- followable(definition, run_row),
         {:ok, owner} <- owner_actor(wf),
         {:ok, subject_map, args} <- subject_now(run_row, definition, args, wf.org_id),
         {:ok, run_row} <- RunRecord.begin_step(run_row, lease()) do
      run_step(wf, definition, subject_map, owner, args, run_row)
    else
      {:skip, :workflow_gone} -> fail.(:killed)
      {:skip, reason} when reason in [:killed, :owner_unavailable] -> hold(run_row)
      {:skip, reason} -> fail.(reason)
      {:error, :already_started} -> :ok
      _unreadable when job.attempt < job.max_attempts -> {:error, :unavailable}
      _unreadable -> fail.(:internal_error)
    end
  end

  # The record as it is now. One that is gone is no error for a run that waited for its deletion: it goes on without it, like
  # a run a deletion started.
  defp subject_now(run_row, definition, args, org_id) do
    with {:skip, :no_subject_record} = gone <- reread_subject(definition, args, org_id) do
      if saw_deletion?(run_row, definition), do: {:ok, %{}, %{args | "event" => "destroyed"}}, else: gone
    else
      {:ok, subject_map} -> {:ok, subject_map, args}
      other -> other
    end
  end

  defp saw_deletion?(run_row, definition) do
    case for(%{"key" => key, "config" => %{"mode" => "event", "event" => "destroyed"}} <- definition["steps"], do: key) do
      [] ->
        false

      keys ->
        Automation.transition_module()
        |> filter(org_id == ^run_row.org_id and run_id == ^run_row.id and cause == :event and from_step in ^keys)
        |> Ash.exists?(authorize?: false)
    end
  end

  @doc """
  The event a waiting run waits for has come (`Samen.Automation.EventWorker`). That is stored first, so it counts also when
  the workflow is stopped; then the run goes on. It takes over the depth and the chain of the write, so what it writes from
  now on does not wake the workflows that led to that write.
  """
  @spec event(struct(), map()) :: :ok | {:error, :unavailable}
  def event(run_row, args) do
    chain = Enum.uniq(List.wrap(run_row.chain) ++ List.wrap(args["chain"]))
    depth = max(run_row.depth || 0, args["depth"] || 0)

    case run_row |> Ash.Changeset.for_update(:event_seen, %{chain: chain, depth: depth}, authorize?: false) |> Ash.update(authorize?: false) do
      {:ok, %{held_at: nil} = seen} -> wake(seen)
      result -> written(result, run_row, :automation_run_event)
    end
  end

  @doc """
  A waiting run whose time has come: it goes on, is held, or waits for the date its record has now. `{:error, _}` when that
  could not be decided or written; the run stays due.
  """
  @spec wake(struct()) :: :ok | {:error, :unavailable}
  def wake(run) do
    # authz-scope: the scan's own run, by its id; the scan reads neither the organisation nor the definition
    case Ash.load(run, [:org_id, :definition, :outcome, :state, :step_seq, :inserted_at], authorize?: false) do
      {:ok, %{state: :waiting} = run_row} -> time_has_come(run_row)
      {:ok, _moved_on} -> :ok

      {:error, reason} ->
        Samen.Observability.Failure.report(:automation_run_wake, nil, reason)
        {:error, :unavailable}
    end
  end

  defp time_has_come(run_row) do
    args = Envelope.of_run(run_row)
    definition = Definition.with_steps(run_row.definition || %{})
    step = step(definition, run_row.current_step)

    with {:ok, wf} <- load_workflow(Automation.workflow_module(), run_row.workflow_id, run_row.org_id),
         :ok <- kill_switch(wf),
         :now <- still_later(step, definition, args),
         {:ok, {outcome, cause}} <- outcome_of_wait(step, run_row) do
      move(run_row, outcome, cause, [], definition, args)
    else
      {:skip, :workflow_gone} -> RunRecord.fail!(run_row, [], :killed)
      {:skip, _stopped} -> with {:snooze, _started_again} <- hold(run_row), do: :ok
      {:later, wake_at} -> postpone(run_row, wake_at)
      {:refused, reason} -> RunRecord.fail!(run_row, [], reason)
      _unreadable -> {:error, :unavailable}
    end
  end

  # A run that has seen its event waits for no record any more.
  defp outcome_of_wait(%{"config" => %{"mode" => "event"}}, %{wait_record_id: nil}), do: {:ok, {"done", :event}}

  # The mailbox tells of a reply when it reads it (`Emails.reply_came/2`). When the time is up it is asked once more.
  defp outcome_of_wait(%{"config" => %{"event" => "replied"}}, run_row) do
    with {:ok, replied?} <- Emails.replied?(run_row), do: {:ok, if(replied?, do: {"done", :event}, else: {"timeout", :clock})}
  end

  # A step that also waits for somebody or something says where to go when its time is up; a plain wait is done.
  defp outcome_of_wait(step, _run_row), do: {:ok, timed_out(step)}

  defp timed_out(step), do: {if(Enum.any?(step["outcomes"], &(&1["key"] == "timeout")), do: "timeout", else: "done"), :clock}

  defp still_later(%{"config" => %{"mode" => "until"} = config}, definition, args) do
    with {:ok, wake_at} <- wake_at(config, definition, args) do
      if DateTime.compare(wake_at, DateTime.utc_now()) == :gt, do: {:later, wake_at}, else: :now
    end
  end

  # An email has a job, which moves the run. The time is that of the next look: a job that was lost is written again.
  defp still_later(%{"kind" => "email"}, definition, args) do
    with :ok <- EmailWorker.again(definition, args), do: {:later, EmailWorker.next_look()}
  end

  defp still_later(_step, _definition, _args), do: :now

  defp postpone(run_row, wake_at) do
    result = run_row |> Ash.Changeset.for_update(:postpone, %{wake_at: wake_at}, authorize?: false) |> Ash.update(authorize?: false)
    written(result, run_row, :automation_run_postpone)
  end

  defp written({:ok, _run}, _run_row, _name), do: :ok

  defp written({:error, reason}, run_row, name) do
    if RunRecord.stale?(reason) do
      :ok
    else
      Samen.Observability.Failure.report_write(name, run_row.org_id, reason)
      {:error, :unavailable}
    end
  end

  @doc """
  Whether the email of a run may go now: its workflow is neither paused nor stopped, its owner is an active member, and neither Automation nor
  the Outreach that sends it is off.
  """
  @spec may_send(struct()) :: :ok | {:error, :held | :unavailable}
  def may_send(run_row) do
    with {:ok, wf} <- load_workflow(Automation.workflow_module(), run_row.workflow_id, run_row.org_id), :ok <- kill_switch(wf), :ok <- sends?(run_row), {:ok, _owner} <- owner_actor(wf) do
      :ok
    else
      {:skip, _stopped_or_gone} -> {:error, :held}
      _unreadable -> {:error, :unavailable}
    end
  end

  @doc "Hold a run whose email may not go now. It goes on when its workflow is started again (`Samen.Automation.ReleaseHeld`)."
  @spec hold_email(struct()) :: :ok | {:snooze, pos_integer()} | {:error, :unavailable}
  def hold_email(run_row), do: hold(run_row)

  # The workflow row is locked while the run is held, and read again under that lock. Whoever starts the workflow writes the
  # same row and releases its held runs in the same transaction, so a run is never held after the release that was meant for
  # it. When the workflow was started in between, the run is not held: its job comes back at once.
  defp hold(run_row) do
    held =
      Automation.repo().transaction(fn ->
        case stopped(run_row) do
          {:ok, wf, reason} ->
            result = run_row |> Ash.Changeset.for_update(:hold, %{}, authorize?: false) |> Ash.update(authorize?: false)
            {written(result, run_row, :automation_run_hold), wf, reason}

          :started_again ->
            :started_again
        end
      end)

    case held do
      {:ok, {:ok, wf, :owner_unavailable}} -> first_held(run_row, wf)
      {:ok, {result, _wf, _killed}} -> result
      {:ok, :started_again} -> {:snooze, 1}
      {:error, _rolled_back} -> {:error, :unavailable}
    end
  end

  defp stopped(run_row) do
    # authz-scope: the workflow of the run the engine executes, by its id
    wf =
      Automation.workflow_module()
      |> filter(id == ^run_row.workflow_id)
      |> Ash.Query.ensure_selected([:org_id])
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one!(authorize?: false)

    with :ok <- if(wf, do: kill_switch(wf), else: :started_again), :ok <- sends?(run_row), {:ok, _owner} <- owner_actor(wf) do
      :started_again
    else
      {:skip, reason} -> {:ok, wf, reason}
      _gone_or_unknown -> :started_again
    end
  end

  # The admins hear once that the owner has left, not once for each run.
  defp first_held(run_row, wf) do
    case Automation.run_module() |> filter(workflow_id == ^wf.id and not is_nil(held_at) and id != ^run_row.id) |> Ash.exists(authorize?: false) do
      {:ok, true} -> :ok
      _first_or_unknown -> Notices.tell_admins(wf, "workflow_owner_left")
    end
  end

  defp interrupted(run_row, org_id) do
    Samen.Observability.Failure.report_write(:run_worker_interrupted, org_id, :stopped_part_way)
    RunRecord.fail!(run_row, [], :internal_error)
  end

  # Until when a step that has begun counts as alive. `Samen.Automation.RunRecoveryWorker` ends the run after that.
  defp lease, do: DateTime.add(DateTime.utc_now(), 2 * Samen.Jobs.rescue_after(), :millisecond)

  defp run(workflow_mod, args, job) do
    case load_workflow(workflow_mod, args["workflow_id"], args["org_id"]) do
      {:ok, wf} ->
        # T162. The workflow row is still loaded — but ONLY for the live checks
        # (kill-switch, owner, org). What this run EXECUTES is the definition
        # pinned into the job args at enqueue, so an edit landing in the queue (or
        # between retries of this same job) cannot change it.
        {_source, definition} = Definition.resolve(args, wf)

        run_row = RunRecord.open!(wf, args)

        case start_or_leave(wf, definition, args, run_row, job) do
          {:retry, reason} ->
            retry_or_finalize(run_row, reason, job)

          :left ->
            :ok

          result ->
            Breaker.check!(wf)
            result
        end

      {:skip, reason} ->
        # No workflow context to attribute a Run row to (missing id / already
        # deleted) — not in the ADR-039 §8.1 bounded reason set, so this stays
        # a log line only, exactly as before T42.
        Logger.debug("[Automation.RunWorker] workflow #{args["workflow_id"]} skipped: #{reason}")
        :ok

      {:error, reason} ->
        # A workflow row that could not be READ is not "nothing to run": the job errors (Oban backoff + retry;
        # a job that exhausts its attempts is discarded, visibly) instead of finishing as if the automation ran.
        Samen.Observability.Failure.report(:run_worker_load_workflow, args["org_id"], reason)
        {:error, :unavailable}
    end
  end

  # One execution for each dispatch (ADR-039 §4.6). The run row decides, not the job: Oban may deliver a dispatch
  # again (a retry, a duplicate after its unique window), and only a run that is still `:queued` is executed.
  #
  #   * no row although the host has a run log: whether this dispatch already ran is unknown, so the job errors and
  #     is retried. A host without a run log has no row to ask and runs on Oban's uniqueness alone.
  #   * finished: nothing to do.
  #   * `:running` on a first attempt: another job is executing it. On a later attempt this job's own earlier attempt
  #     stopped part way; which actions happened is unknown, so none is repeated and the run ends `:failed`.
  defp start_or_leave(wf, definition, args, nil, _job) do
    if Automation.run_module(), do: {:error, :unavailable}, else: execute(wf, definition, args, nil)
  end

  defp start_or_leave(wf, definition, args, %{state: :queued} = run_row, _job), do: execute(wf, definition, args, run_row)

  # At its first step only: a run that has moved on since is in the hands of the job of its next step.
  defp start_or_leave(wf, _definition, _args, %{state: :running, step_seq: seq} = run_row, %Oban.Job{attempt: attempt}) when attempt > 1 and seq <= 1 do
    interrupted(run_row, wf.org_id)
    :left
  end

  defp start_or_leave(_wf, _definition, _args, _started_or_finished, _job), do: :left

  # A subject read that FAILED (`{:error, :unavailable}`) is not a verdict on the run: while Oban still has attempts
  # the job errors (backoff + retry; the Run row stays queued and the retry upserts onto it by `dispatch_key`).
  # Only the LAST attempt finalizes the run, skipped `:internal_error`, so it never stays queued forever.
  defp retry_or_finalize(run_row, reason, %Oban.Job{attempt: attempt, max_attempts: max}) do
    if attempt < max do
      {:error, reason}
    else
      RunRecord.skip!(run_row, :internal_error)
      :ok
    end
  end

  # `wf` is the LIVE row (kill-switch, owner, org — ADR-039 §8.4/§4.5); `definition`
  # is the PINNED rule (conditions + actions + resource_key — T162). Keeping them as
  # two separate arguments is deliberate: it is what stops a later edit here from
  # quietly reading `wf.actions` again.
  defp execute(wf, definition, args, run_row) do
    with :ok <- kill_switch(wf),
         :ok <- followable(definition, run_row),
         {:ok, owner} <- owner_actor(wf),
         {:ok, subject_map} <- reread_subject(definition, args, wf.org_id),
         :ok <- conditions_gate(definition, subject_map, args),
         {:ok, run_row} <- enter(run_row, definition, wf, args) do
      run_step(wf, definition, subject_map, owner, args, run_row)
    else
      # Another job claimed the run between this job's read and its claim: the run is that job's.
      {:error, :already_started} ->
        :left

      {:error, :unavailable} ->
        {:retry, :unavailable}

      {:retry, _reason} = retry ->
        retry

      # `RunRecord.skip!/2` degrades any reason not in Run's bounded
      # `error_kind` set to `:action_failed` defensively.
      {:skip, reason} ->
        RunRecord.skip!(run_row, reason)
        Logger.debug("[Automation.RunWorker] workflow #{args["workflow_id"]} skipped: #{reason}")
        :ok
    end
  end

  # The first move of a run. The pinned definition the row holds may be a list of actions; the run follows its step form,
  # and the row keeps what was pinned.
  defp enter(nil, definition, _wf, _args), do: walk(definition, nil, Advance.start(), 0)

  defp enter(run_row, definition, wf, args) do
    run_row = %{run_row | definition: definition, org_id: wf.org_id}

    with {:ok, key} <- one_of_its_record(definition, wf, args),
         {:ok, waits} <- waits(run_row, Advance.start(), definition, args) do
      waits = if match?({:ok, {:waiting, _key}}, Advance.target(run_row, Advance.start())), do: waits, else: Map.put(waits, :lease_until, lease())
      run_row |> advance(Advance.start(), :engine, [next_job: &ask_job/1, waits: waits, open_key: key], args) |> entered(run_row)
    else
      {:refused, reason} -> {:skip, reason}
      refusal -> refusal
    end
  end

  # A workflow whose runs can wait has one open run for each record, and not without limit.
  defp one_of_its_record(definition, wf, args) do
    if Steps.can_wait?(definition["steps"]) do
      with :ok <- Runs.room(wf.id, wf.org_id), :ok <- not_enrolled(definition, wf, args), do: {:ok, Runs.open_key(wf.id, args["record_id"])}
    else
      {:ok, nil}
    end
  end

  # The person may still be in the sequence the workflow was made of. They get its emails to the end, and not these as well.
  defp not_enrolled(definition, wf, args) do
    with true <- Steps.sends_email?(definition["steps"]),
         %{} = mount <- Emails.mount_of(Definition.resource_key(definition)),
         {:ok, true} <- Emails.enrolled?(mount, wf.org_id, wf.id, args["record_id"]) do
      {:skip, :already_open}
    else
      {:error, :unavailable} = error -> error
      _not_enrolled -> :ok
    end
  end

  defp entered(answer, run_row) do
    case answer do
      {:ok, run_row} -> {:ok, tap(run_row, &seen_at_once/1)}
      {:error, :already_open} -> {:skip, :already_open}
      {:error, moved} when moved in [:stale_step, :finished] -> {:error, :already_started}
      {:error, :not_configured} -> not_configured(run_row)
      {:error, _unavailable} -> {:error, :unavailable}
    end
  end

  # The first step waits for an event that had come before the run got to it. A wake that fails is made by the scan.
  defp seen_at_once(%{state: :waiting, wait_record_id: nil} = run_row) do
    if step(run_row.definition, run_row.current_step)["config"]["mode"] == "event", do: wake(run_row)
  end

  defp seen_at_once(_run_row), do: :ok

  # A run log without the history of its moves (upgrade step D53) cannot move a run. Said by name; the run is retried.
  defp not_configured(run_row) do
    Samen.Observability.Failure.report_write(:automation_transition_module, run_row.org_id, :not_configured)
    {:error, :unavailable}
  end

  # The position of a run without a row: what `Advance` reads of a run, and nothing that is stored.
  defp walk(definition, step, outcome, seq) do
    state = if step, do: :running, else: :queued

    with {:ok, {:running, key}} <- Advance.target(%{state: state, current_step: step, definition: definition}, outcome),
         do: {:ok, %{current_step: key, step_seq: seq + 1}}
  end

  # A run without a row cannot wait at all.
  defp followable(definition, run_row) do
    steps = definition["steps"]
    if Steps.runnable?(steps) and (run_row != nil or not Steps.can_wait?(steps)), do: :ok, else: {:skip, :invalid_definition}
  end

  defp step(definition, key), do: Enum.find(definition["steps"] || [], &(&1["key"] == key))

  @doc "Whether a waiting run may go on now: its workflow is neither paused nor stopped."
  @spec may_go_on(struct()) :: :ok | {:error, :held | :unavailable}
  def may_go_on(run_row) do
    with {:ok, wf} <- load_workflow(Automation.workflow_module(), run_row.workflow_id, run_row.org_id), :ok <- kill_switch(wf) do
      :ok
    else
      {:skip, _stopped_or_gone} ->
        {:error, :held}

      {:error, reason} ->
        Samen.Observability.Failure.report(:automation_decide_workflow, run_row.org_id, reason)
        {:error, :unavailable}
    end
  end

  @doc """
  The move a person's choice is. Who may choose is judged before (`Samen.Automation.Decide`); `opts` are `:actor_id` and `:note`. A
  choice that leads to a step the run cannot wait at is taken and recorded, and the run fails with the reason.
  """
  @spec click(struct(), String.t(), keyword()) :: {:ok, struct()} | {:error, Advance.reason()}
  def click(run_row, choice, opts), do: leave_by(run_row, choice, :click, opts)

  @doc "The move that follows the email of the step a run is at: `sent`, `replied`, `refused` or `unknown` (`Samen.Automation.EmailWorker`)."
  @spec emailed(struct(), String.t()) :: {:ok, struct()} | {:error, Advance.reason()}
  def emailed(run_row, outcome), do: leave_by(run_row, outcome, :engine, [])

  defp leave_by(run_row, outcome, cause, opts) do
    args = Envelope.of_run(run_row)
    definition = Definition.with_steps(run_row.definition || %{})

    more =
      case waits(run_row, outcome, definition, args) do
        {:ok, waits} -> [waits: waits]
        {:refused, reason} -> [refused: reason]
      end

    advance(run_row, outcome, cause, [next_job: &next_job(&1, args)] ++ more ++ opts, args)
  end

  # What the step that `outcome` leads to waits for. A step that runs waits for nothing, but when an event may end the step
  # after it, the run holds the record already, so an event that comes meanwhile finds it.
  defp waits(run_row, outcome, definition, args) do
    case Advance.target(run_row, outcome) do
      {:ok, {:waiting, key}} -> definition |> step(key) |> wait_at(definition, args)
      {:ok, {:running, key}} -> {:ok, if(before_event?(definition, key), do: record_of(definition, args), else: %{})}
      _ends -> {:ok, %{}}
    end
  end

  defp wait_at(%{"kind" => "email"}, definition, args) do
    if is_map_key(record_of(definition, args), :wait_record_id), do: {:ok, %{wake_at: EmailWorker.next_look()}}, else: {:refused, :no_subject_record}
  end

  defp wait_at(%{"config" => config}, definition, args), do: wait(config, definition, args)

  # A reply is no event of the record. The column has no name for it, so a release that does not know this wait reads the run and no more.
  defp wait(%{"event" => "replied"} = config, definition, args) do
    with {:ok, waits} <- wait(%{config | "event" => "updated"}, definition, args), do: {:ok, %{waits | wait_event: nil}}
  end

  defp wait(%{"mode" => "event", "event" => event, "timeout_minutes" => minutes}, definition, args) do
    case record_of(definition, args) do
      %{wait_record_id: _} = record -> {:ok, Map.merge(record, %{wait_event: safe_atom(event), wake_at: DateTime.add(now(), minutes * 60)})}
      _no_record -> {:refused, :no_subject_record}
    end
  end

  # A decision waits for a person, and for a time only when it has a limit.
  defp wait(%{"role" => role} = config, _definition, _args), do: {:ok, Map.put(limit(config), :assignee_role, safe_atom(role))}
  defp wait(%{"user_id" => id} = config, _definition, _args), do: {:ok, Map.put(limit(config), :assignee_id, id)}

  defp wait(config, definition, args) do
    case wake_at(config, definition, args) do
      {:ok, at} -> {:ok, %{wake_at: Enum.max([at, now()], DateTime)}}
      # The date could not be read. The scan reads it again: a run that is due and finds a later date waits for it.
      {:retry, _unavailable} -> {:ok, %{wake_at: now()}}
      refused -> refused
    end
  end

  defp limit(%{"timeout_minutes" => minutes}), do: %{wake_at: DateTime.add(now(), minutes * 60)}
  defp limit(_none), do: %{}

  defp before_event?(definition, key) do
    Enum.any?(step(definition, key)["outcomes"], &match?(%{"config" => %{"mode" => "event"}}, step(definition, &1["to"])))
  end

  defp record_of(definition, args) do
    with resource_key when is_binary(resource_key) <- args["resource_key"] || Definition.resource_key(definition),
         {:ok, record_id} <- Ecto.UUID.cast(args["record_id"]) do
      %{wait_resource: resource_key, wait_record_id: record_id}
    else
      _none -> %{}
    end
  end

  # A move. When the run begins to wait for its record's events with it, the record is locked while the move is written: a
  # write that is under way has then either ended, or it finds the run waiting.
  defp advance(%{wait_record_id: nil} = run_row, outcome, cause, [_ | _] = opts, args) do
    repo = Automation.repo()

    if repo && opts[:waits][:wait_record_id] do
      repo.transaction(fn ->
        changed_at = lock_record(opts[:waits], run_row.org_id)
        opts = if outcome == Advance.start() and since?(changed_at, args["at"]) and opts[:waits][:wait_event] == :updated, do: Keyword.put(opts, :waits, %{wake_at: now()}), else: opts

        case Advance.take(run_row, run_row.step_seq, outcome, cause, opts) do
          {:ok, moved} -> moved
          {:error, reason} -> repo.rollback(reason)
        end
      end)
    else
      Advance.take(run_row, run_row.step_seq, outcome, cause, opts)
    end
  rescue
    e ->
      Samen.Observability.Failure.report(:automation_record_lock, run_row.org_id, e)
      {:error, :unavailable}
  end

  defp advance(run_row, outcome, cause, opts, _args), do: Advance.take(run_row, run_row.step_seq, outcome, cause, opts)

  defp lock_record(%{wait_resource: resource_key, wait_record_id: record_id}, org_id) do
    {:ok, resource} = resolve_resource(resource_key)

    resource
    |> filter(id == ^record_id and org_id == ^org_id)
    |> Ash.Query.select([:id, :updated_at])
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read_one!(authorize?: false)
    |> then(&moment(&1 && &1.updated_at))
  end

  # Whether the record was changed after the event that started the run. Records keep their time to the second.
  defp since?(changed_at, at) do
    case DateTime.from_iso8601(at || "") do
      {:ok, at, _offset} -> changed_at != nil and DateTime.compare(changed_at, DateTime.truncate(at, :second)) == :gt
      _unknown -> false
    end
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  @doc false
  # The moment a field of a record stands for. A day is the day in UTC, from its first moment.
  @spec moment(term()) :: DateTime.t() | nil
  def moment(%DateTime{} = at), do: DateTime.truncate(at, :second)
  def moment(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)
  def moment(%Date{} = day), do: DateTime.new!(day, ~T[00:00:00])
  def moment(_none), do: nil

  # A record without the date, or with one more than a year away, is no wait.
  @longest_wait 365 * 24 * 60 * 60

  defp wake_at(%{"mode" => "for", "minutes" => minutes}, _definition, _args), do: {:ok, DateTime.add(now(), minutes * 60)}

  defp wake_at(%{"mode" => "until", "attribute" => name}, definition, args) do
    with {:ok, record} <- reread_subject(definition, args, args["org_id"]) do
      at = record |> Map.get(safe_atom(name)) |> moment()
      if at && DateTime.diff(at, now()) <= @longest_wait, do: {:ok, at}, else: {:refused, :invalid_at_attribute}
    else
      {:skip, reason} -> {:refused, reason}
      retry -> retry
    end
  end

  # ---------------------------------------------------------------------------

  # The workflow is read in the organisation the job was started for: a job that names another organisation's workflow
  # finds none.
  defp load_workflow(_mod, wid, org_id) when is_nil(wid) or is_nil(org_id), do: {:skip, :no_workflow_id}

  defp load_workflow(mod, wid, org_id) do
    mod
    |> filter(id == ^wid and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.read!(authorize?: false)
    |> case do
      [wf | _] -> {:ok, wf}
      [] -> {:skip, :workflow_gone}
    end
  rescue
    e -> {:error, e}
  end

  # ADR-039 §8.4 double-check: active AND not operator-killed. While Automation is off (`Samen.Suites`) every workflow counts as stopped:
  # none starts, and a run that is under way is held until a person releases it.
  defp kill_switch(%{status: :active, disabled_by_operator_at: nil}), do: if(Samen.Suites.on?(:automation), do: :ok, else: {:skip, :killed})
  defp kill_switch(_wf), do: {:skip, :killed}

  # An email goes out through the Outreach of its contact, so a run that is at one stops while that is off as well.
  defp sends?(run_row) do
    definition = Definition.with_steps(run_row.definition || %{})

    with %{"kind" => "email"} <- step(definition, run_row.current_step),
         %{step_send: step_send} <- Emails.mount_of(Definition.resource_key(definition)),
         false <- Samen.Suites.on?(step_send) do
      {:skip, :killed}
    else
      _on_or_no_email -> :ok
    end
  end

  defp owner_actor(%{owner_id: nil}), do: {:skip, :owner_unavailable}

  # ADR-039 §4.5. The run acts AS the owner, with the role the owner holds in this org NOW: the host's real membership
  # row, resolved through the one shared membership seam (`Samen.Identity.ActiveMember.resolve/2`: the same lookup that
  # resolves who approves an agent's write, `Samen.Auth.OrgActor.active_membership/3`). An owner with no active
  # membership here (removed, suspended, never a member) is `:owner_unavailable`, never re-attributed and never run as
  # a default `:member`. A seam that is unwired or failed cannot say who the owner is: the run is retried, and on its
  # last attempt finalizes skipped `:internal_error`, so nothing executes under a role nobody verified.
  defp owner_actor(%{owner_id: owner_id, org_id: org_id}) do
    case Samen.Identity.ActiveMember.resolve(to_string(owner_id), to_string(org_id)) do
      {:ok, %Samen.Scope{} = scope} ->
        {:ok, scope}

      {:error, :not_authorized} ->
        {:skip, :owner_unavailable}

      {:error, _unresolvable} ->
        Samen.Observability.Failure.report(:run_worker_owner_membership, org_id, :membership_unresolvable)
        {:retry, :unavailable}
    end
  end

  # Governed re-read, projected to condition-eligible attributes ONLY. A schedule /
  # manual trigger with no subject record yields an empty subject map.
  defp reread_subject(definition, args, org_id) do
    record_id = args["record_id"]
    resource_key = args["resource_key"] || Definition.resource_key(definition)

    cond do
      is_nil(record_id) or is_nil(resource_key) ->
        {:ok, %{}}

      true ->
        with {:ok, resource} <- resolve_resource(resource_key),
             {:ok, eligible} <- NonPiiPredicates.eligible_names(resource_key) do
          resource
          |> load_eligible(record_id, eligible, org_id)
          |> absent_subject(definition, args)
        else
          # An unresolvable resource or an unclassifiable one (`eligible_names/1` answered its default-deny) is not an
          # empty subject: `neq` / `not_in` / `is_nil` gates all pass against one. Skip, exactly as `load_eligible/3`.
          other ->
            Samen.Observability.Failure.report(:run_worker_reread_subject, nil, reread_reason(other))
            {:skip, :internal_error}
        end
    end
  end

  # A value-free atom for the report (the `eligible_names/1` tuple carries free text; the report names only a kind).
  defp reread_reason(:error), do: :unresolvable_resource
  defp reread_reason({:error, _kind, _key, _msg}), do: :unclassifiable_resource

  # `:gone` is the ONLY definite "the record is not there". By event:
  #   * `destroyed` -- a real destroy removes the row, so absence is expected. The envelope is values-free (INV-1)
  #     and carries no snapshot, so there is nothing to evaluate gates against: a workflow with NO conditions still
  #     fires (its actions need no subject values); conditions that read only event metadata (`changed`) are judged
  #     as usual; one that reads an attribute value is skipped `:no_subject_record` (an empty subject passes every
  #     `neq` / `not_in` / `is_nil` gate, so judging them would be a guess).
  #   * anything else (`created` / `updated` / manual) -- the subject was deleted between the event and this run:
  #     fail closed, skipped `:no_subject_record`, never executed against nothing.
  defp absent_subject(:gone, definition, %{"event" => "destroyed"}) do
    conditions = Definition.conditions(definition)

    # Conditions that read only event metadata (`changed`, e.g. an archive's `archived_at`) need no record and are
    # judged by the gate as usual; one that reads an attribute value cannot be judged without it (fail closed).
    if Condition.valid?(conditions) and not Enum.any?(Condition.parse(conditions), &Condition.needs_subject_values?/1),
      do: {:ok, %{}},
      else: {:skip, :no_subject_record}
  end

  defp absent_subject(:gone, _definition, _args), do: {:skip, :no_subject_record}
  defp absent_subject(other, _definition, _args), do: other

  defp load_eligible(resource, record_id, eligible, org_id) do
    case Ecto.UUID.cast(record_id) do
      {:ok, _} -> read_eligible(resource, record_id, eligible, org_id)
      # A malformed id can never name a row, however often it is retried: definite, terminal.
      :error ->
        Samen.Observability.Failure.report(:run_worker_load_eligible, nil, :malformed_record_id)
        {:skip, :internal_error}
    end
  end

  # Pinned to the workflow's organisation: a record of another one is not there for this run (`:gone`).
  defp read_eligible(resource, record_id, eligible, org_id) do
    eligible_atoms =
      eligible
      |> MapSet.to_list()
      |> Enum.map(&safe_atom/1)
      |> Enum.reject(&is_nil/1)

    resource
    |> filter(id == ^record_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected(eligible_atoms)
    |> Ash.read!(authorize?: false)
    |> case do
      [record | _] -> {:ok, Map.take(record, eligible_atoms)}
      [] -> :gone
    end
  rescue
    e ->
      # A subject that could not be READ is not an empty subject (every `neq` / `not_in` / `is_nil` gate passes
      # against one) and not a final answer either: reported, and retried while attempts remain.
      Samen.Observability.Failure.report(:run_worker_load_eligible, nil, e)
      {:retry, :unavailable}
  end

  defp conditions_gate(definition, subject_map, args) do
    conditions = Definition.conditions(definition)

    cond do
      not Condition.valid?(conditions) ->
        # A stored condition failed to parse — never fire on fewer gates than authored.
        {:skip, :invalid_conditions}

      Condition.all_match?(Condition.parse(conditions), subject_map, args["changed"] || []) ->
        :ok

      true ->
        {:skip, :conditions_unmet}
    end
  end

  # One step, then its outcome as the next move. A run whose first step waits has none to run.
  defp run_step(_wf, _definition, _subject_map, _owner, _args, %{state: :waiting}), do: :ok

  defp run_step(wf, definition, subject_map, owner, args, run_row) do
    case Enum.find(definition["steps"], &(&1["key"] == run_row.current_step)) do
      %{"kind" => "actions", "config" => %{"actions" => actions}} = step ->
        {outcome, outcomes, error_kind} = fire(actions, wf, definition, subject_map, owner, args, run_row, step["title"])
        leave(run_row, outcome, [outcomes: outcomes, error_kind: error_kind], wf, definition, subject_map, owner, args)

      %{"kind" => "condition", "config" => %{"conditions" => conditions}} ->
        case judge(conditions, subject_map, args) do
          {:ok, outcome} -> leave(run_row, outcome, [], wf, definition, subject_map, owner, args)
          {:error, reason} -> stop(run_row, reason)
        end
    end
  end

  # A condition step of a run whose record is gone (a `destroyed` event) is not judged against nothing.
  defp judge(conditions, subject_map, args) do
    gone? = subject_map == %{} and args["event"] == "destroyed"

    cond do
      not Condition.valid?(conditions) -> {:error, :invalid_conditions}
      gone? and Enum.any?(Condition.parse(conditions), &Condition.needs_subject_values?/1) -> {:error, :no_subject_record}
      Condition.all_match?(Condition.parse(conditions), subject_map, args["changed"] || []) -> {:ok, "true"}
      true -> {:ok, "false"}
    end
  end

  # The step has happened, so whatever becomes of the move, the job does not run it again. A move that could not be written
  # is reported by `Advance`, and the run stays at the step until `Samen.Automation.RunRecoveryWorker` ends it.
  defp leave(%{id: _} = run_row, outcome, result, _wf, definition, _subject_map, _owner, args) do
    _moved_or_reported = move(run_row, outcome, :engine, result, definition, args)
    :ok
  end

  defp leave(position, outcome, _result, wf, definition, subject_map, owner, args) do
    case walk(definition, position.current_step, outcome, position.step_seq) do
      {:ok, %{current_step: _} = next} -> run_step(wf, definition, subject_map, owner, args, next)
      _ended -> :ok
    end
  end

  defp move(run_row, outcome, cause, result, definition, args) do
    with {:ok, waits} <- waits(run_row, outcome, definition, args),
         {:ok, _moved} <- advance(run_row, outcome, cause, [next_job: &next_job(&1, args), waits: waits] ++ result, args) do
      :ok
    else
      {:refused, reason} -> RunRecord.fail!(run_row, result[:outcomes] || [], reason)
      {:error, reason} when reason in [:invalid_definition, :unknown_outcome] -> RunRecord.fail!(run_row, result[:outcomes] || [], :invalid_definition)
      {:error, reason} when reason in [:stale_step, :finished] -> :ok
      {:error, _unavailable} -> {:error, :unavailable}
    end
  end

  defp stop(%{id: _} = run_row, reason), do: RunRecord.fail!(run_row, [], reason)
  defp stop(_position, _reason), do: :ok

  defp next_job(%{state: :running} = run_row, args) do
    args
    |> Map.drop([Definition.pin_key(), Definition.digest_key()])
    |> Map.merge(%{"run_id" => run_row.id, "seq" => run_row.step_seq, "org_id" => run_row.org_id})
    |> StepWorker.new(queue: queue(run_row))
  end

  defp next_job(run_row, _args), do: ask_job(run_row)

  defp queue(run_row), do: run_row.definition |> Definition.with_steps() |> Map.get("steps") |> Steps.queue()

  # A run that begins to wait for a person says so to those who can decide. One that gets to an email gets its row and its job.
  defp ask_job(%{state: :waiting, assignee_id: nil, assignee_role: nil} = run_row) do
    with %{"kind" => "email"} <- step(Definition.with_steps(run_row.definition), run_row.current_step), do: EmailWorker.first(run_row), else: (_wait -> nil)
  end

  defp ask_job(%{state: :waiting} = run_row),
    do: AskWorker.new(%{"run_id" => run_row.id, "seq" => run_row.step_seq, "org_id" => run_row.org_id}, queue: queue(run_row))

  defp ask_job(_runs_or_ended), do: nil

  defp fire(actions, wf, definition, subject_map, owner, args, run_row, title) do
    ctx = %Context{
      org_id: wf.org_id,
      workflow_id: to_string(wf.id),
      subject_ref: args["subject_ref"] || derive_ref(wf, args),
      subject: subject_map,
      actor: owner,
      event: args["event"],
      # T40 additions: the record-mutation family locates + re-fetches the
      # SUBJECT via resource_key/record_id (never the envelope's values — there
      # are none); the webhook action signs with webhook_secret and stamps a
      # stable delivery_id from event_id. All four are read-only carries, never
      # re-derived or bypassed downstream.
      resource_key: args["resource_key"] || Definition.resource_key(definition),
      record_id: args["record_id"],
      event_id: args["event_id"],
      visit: run_row.step_seq,
      # A host without a run log has no run to name.
      run_id: Map.get(run_row, :id),
      workflow_name: wf.name,
      step_title: title,
      webhook_secret: Map.get(wf, :webhook_secret),
      webhook_addresses: Definition.webhook_addresses(wf),
      depth: args["depth"] || 0,
      chain: List.wrap(args["chain"] || [])
    }

    # T162: the PINNED actions, never `wf.actions` — `wf` is the row as it looks
    # NOW, which is exactly what must not decide what an already-triggered run does.
    case Compile.run(actions, ctx) do
      {:ok, outcomes} ->
        Logger.debug("[Automation.RunWorker] workflow #{wf.id} fired: #{inspect(outcomes)}")
        {"ok", outcomes, nil}

      {:error, reason} ->
        {outcomes, error_kind} = extract_failure(reason)
        # Bounded error_kind ONLY, the SAME value the Run row stores: the raw reason is Reactor's error, whose step
        # arguments carry the whole Context (the webhook secret, the actor, the subject values), and a host action may
        # answer a non-atom kind (a tuple or string carrying a value), which must neither be interpolated (it raises, and
        # Oban retries the job, re-running the actions) nor printed.
        bounded = RunRecord.safe_error_kind(error_kind || :action_failed)
        Logger.warning("[Automation.RunWorker] workflow #{wf.id} action(s) failed: error_kind=#{bounded}")
        {"failed", outcomes, error_kind}
    end
  end

  # `Compile.run/2` deliberately does not commit to one error shape (it passes
  # Reactor's own step-error propagation through verbatim — LIVE-CONFIRMED
  # shape: `%Reactor.Error.Invalid{errors: [%Reactor.Error.Invalid.RunStepError{
  # error: <the bounded map ActionStep returned>, step: %Reactor.Step{arguments:
  # [... the FULL Context, including webhook_secret ...]}}]}`). This extraction
  # is DEFENSIVE and conservative by construction: it targets the two Reactor
  # structs BY NAME to reach ONLY their known-safe `.error`/`.errors` field
  # (exactly what `ActionStep.run/3` returned) — it NEVER touches `.step`
  # (which carries the raw step arguments, including `ctx`/`webhook_secret`),
  # never `inspect/1`s or `Exception.message/1`s an unrecognized value into the
  # Run log (that would be exactly the freeform-text leak
  # `Samen.Automation.RunRecord.bounded_outcomes/1` exists to prevent) — any
  # shape this doesn't recognize degrades to `{[], :action_failed}`.
  # `extract_failure/1` is the proof surface for the shapes Reactor produces that a test cannot provoke end to end.
  @doc false
  def failure_summary(reason), do: extract_failure(reason)

  defp extract_failure(%Reactor.Error.Invalid{errors: errors}) when is_list(errors) do
    errors
    |> Enum.map(&extract_failure/1)
    |> Enum.reduce({[], nil}, fn {outs, kind}, {acc_outs, acc_kind} ->
      {acc_outs ++ outs, acc_kind || kind}
    end)
    |> case do
      {outs, nil} -> {outs, :action_failed}
      {outs, kind} -> {outs, kind}
    end
  end

  defp extract_failure(%Reactor.Error.Invalid.RunStepError{error: inner}), do: extract_failure(inner)

  # A compensation that FAILED (`ActionStep.undo/4` -> `{:error, bounded outcome}`): its outcome is stamped on the
  # run (status `:compensation_failed`) without taking over the run's own `error_kind` (the action that failed).
  defp extract_failure(%Reactor.Error.Invalid.UndoStepError{error: %{status: :compensation_failed} = outcome}) do
    if plain_map?(outcome), do: {[outcome], nil}, else: {[], nil}
  end

  # Any OTHER undo failure (Reactor-internal, not our bounded map) carries no outcome and no kind of its own: it must not
  # fall to the catch-all and override the failing action's `error_kind` with `:action_failed`.
  defp extract_failure(%Reactor.Error.Invalid.UndoStepError{}), do: {[], nil}

  defp extract_failure({%{} = failed, completed}) when is_list(completed) do
    {Enum.filter(completed, &plain_map?/1) ++ [failed], Map.get(failed, :error_kind, :action_failed)}
  end

  defp extract_failure(%{error_kind: kind} = outcome) when is_map(outcome) do
    if plain_map?(outcome), do: {[outcome], kind}, else: {[], :action_failed}
  end

  defp extract_failure(outcomes) when is_list(outcomes) do
    maps = Enum.filter(outcomes, &plain_map?/1)

    kind =
      case maps do
        [%{error_kind: k} | _] -> k
        _ -> :action_failed
      end

    {maps, kind}
  end

  defp extract_failure(_other), do: {[], :action_failed}

  defp plain_map?(%{__struct__: _}), do: false
  defp plain_map?(m) when is_map(m), do: true
  defp plain_map?(_), do: false

  # ---------------------------------------------------------------------------

  defp resolve_resource(name), do: Samen.Suite.Names.resolve(name)

  defp safe_atom(name), do: Samen.Automation.Actions.Support.safe_atom(name)

  defp derive_ref(wf, args) do
    "samen:workflow:#{wf.id}:#{args["event_id"]}"
  end
end
