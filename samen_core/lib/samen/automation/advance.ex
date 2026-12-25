defmodule Samen.Automation.Advance do
  @moduledoc """
  The one way a workflow run moves from step to step (ADR-061 §6).

  `take/5` does the whole move in one transaction, or none of it:

    1. the run, only while it is still in the state and at the number of moves (`step_seq`) the caller saw;
    2. its history row (`Automation.Transition`), one for each run and move;
    3. the audit entry, with ids, step keys and closed lists only;
    4. the job that goes on with the run.

  Two callers that saw the same run cannot both move it: the second gets `{:error, :stale_step}` and nothing of its move is
  written. So a click, a timer and a retry may all try the same move, and one of them makes it.

  Where the run goes is read from the definition it is pinned to, never from the workflow as it is today. An `actions` or
  a `condition` step runs, a `wait`, a `person` or an `email` step waits, `end` succeeds and `end_failed` fails. A run that has made 200
  moves and is not at its end fails, `:too_many_moves`: only a loop with a wait on it gets there.

  `cancel/3` ends an open run wherever it is, in the same way: of a cancel and a timer that saw the same run, one wins.
  """

  alias Samen.Automation
  alias Samen.Automation.{Decide, ErrorKind, RunRecord, Steps}

  @states [:queued, :running, :succeeded, :failed, :skipped, :waiting, :cancelled]
  @open [:queued, :running, :waiting]
  @causes [:click, :clock, :event, :engine]
  @max_moves 200

  # What a run waits for belongs to one step. A move clears it, so nothing of the step before wakes the next one.
  @waits %{
    wake_at: nil,
    lease_until: nil,
    assignee_id: nil,
    assignee_role: nil,
    wait_resource: nil,
    wait_record_id: nil,
    wait_event: nil
  }

  @type cause :: :click | :clock | :event | :engine
  @type reason :: :already_open | :stale_step | :finished | :unknown_outcome | :invalid_definition | :not_configured | :unavailable

  @doc "The states of a run."
  @spec states() :: [atom()]
  def states, do: @states

  @doc "What can move a run."
  @spec causes() :: [cause()]
  def causes, do: @causes

  @doc "The outcome that takes a queued run to its first step."
  @spec start() :: String.t()
  def start, do: "start"

  @doc """
  Move `run` along `outcome`, as seen at move number `seq`.

  `outcome` is the key of an outcome of the step the run is at, or `start/0` for a queued run. `cause` is what moves it.

  Options:

    * `:next_job` (required) - a function from the moved run to the `Oban.Job` changeset that goes on with it, or to `nil`
      when no job does. The job is inserted in the same transaction.
    * `:actor_id` - the person who moves the run.
    * `:note` - what that person wrote. It is stored in the vault, on the history row, and nowhere else.
    * `:waits` - what the step it goes to waits for: any of `wake_at`, `lease_until`, `assignee_id`, `assignee_role`,
      `wait_resource`, `wait_record_id`, `wait_event`. What is not given is empty.
    * `:open_key` - the key under which this is the one open run (`Samen.Automation.Runs.open_key/2`). It is cleared when the
      run ends.
    * `:outcomes` - the outcomes of the actions the step ran; they are added to the run's.
    * `:refused` - why the run cannot wait at the step it goes to: the move is made and the run fails with that kind.
    * `:error_kind` - why a run fails (`Samen.Automation.ErrorKind`); `:action_failed` when it is not given.
    * `:run_module`, `:transition_module`, `:repo` - instead of the configured ones.

  Answers `{:ok, run}`, or why nothing happened:

    * `:stale_step` - the run has moved on since the caller saw it.
    * `:already_open` - another run is open under the same `:open_key`.
    * `:finished` - the run has ended.
    * `:unknown_outcome` - the step the run is at has no such outcome.
    * `:invalid_definition` - the pinned definition has no steps, or the outcome leads to a step it does not have.
    * `:not_configured` - the app names no `transition_module` or `repo` for `Samen.Automation`.
    * `:unavailable` - the move could not be written; reported by name.
  """
  @spec take(struct(), non_neg_integer(), String.t(), cause(), keyword()) :: {:ok, struct()} | {:error, reason()}
  def take(run, seq, outcome, cause, opts) when is_integer(seq) and is_binary(outcome) and cause in @causes do
    next_job = Keyword.fetch!(opts, :next_job)
    known_waits!(opts[:waits] || %{})

    with {:ok, wiring} <- wiring(opts),
         :ok <- seen(run, seq),
         {:ok, run} <- loaded(run),
         {:ok, target} <- target(run, outcome) do
      {target, opts} = within_limit(target, seq + 1, opts)
      move(wiring, run, %{seq: seq, outcome: outcome, cause: cause, target: target, next_job: next_job, opts: opts})
    end
  end

  defp within_limit({state, _step}, moves, opts) when state in @open and moves >= @max_moves,
    do: {{:failed, nil}, Keyword.put(opts, :error_kind, :too_many_moves)}

  defp within_limit(target, _moves, opts) do
    case opts[:refused] do
      nil -> {target, opts}
      reason -> {{:failed, nil}, Keyword.put(opts, :error_kind, reason)}
    end
  end

  @doc """
  End an open run as cancelled, as seen at move number `seq`. Options and answers are those of `take/5`. A step that is
  running at that moment finishes its actions; its own move is then `:stale_step`, so nothing after it starts.
  """
  @spec cancel(struct(), non_neg_integer(), keyword()) :: {:ok, struct()} | {:error, reason()}
  def cancel(run, seq, opts \\ []) do
    with {:ok, wiring} <- wiring(opts),
         :ok <- seen(run, seq),
         {:ok, run} <- loaded(run) do
      move(wiring, run, %{seq: seq, outcome: "cancel", cause: :click, target: {:cancelled, nil}, next_job: fn _run -> nil end, opts: opts})
    end
  end

  # ---------------------------------------------------------------------------

  # A misspelt name would leave the run waiting for nothing.
  defp known_waits!(waits) do
    case Map.keys(Map.new(waits)) -- Map.keys(@waits) do
      [] -> :ok
      unknown -> raise ArgumentError, "a run does not wait for #{inspect(unknown)}; it waits for #{inspect(Map.keys(@waits))}"
    end
  end

  defp wiring(opts) do
    transition = Automation.transition_module(opts)
    repo = Automation.repo(opts)
    if transition && repo, do: {:ok, %{transition: transition, repo: repo}}, else: {:error, :not_configured}
  end

  defp seen(%{step_seq: seq, state: state}, seq) when state in @open, do: :ok
  defp seen(%{step_seq: seq}, seq), do: {:error, :finished}
  defp seen(_run, _seq), do: {:error, :stale_step}

  # The organisation and the pinned definition never change, so they may be read later than the rest of the caller's copy.
  # The organisation is not in a default read of a run.
  defp loaded(run) do
    if Enum.any?([run.org_id, run.definition], &is_struct(&1, Ash.NotLoaded)) do
      # authz-scope: the engine's own read of the run it moves, by its id
      case Ash.get(run.__struct__, run.id, load: [:org_id, :definition], authorize?: false) do
        {:ok, row} -> {:ok, %{run | org_id: row.org_id, definition: row.definition}}
        {:error, reason} -> refused(run, reason)
      end
    else
      {:ok, run}
    end
  end

  @doc false
  # Where `outcome` leads a run at `run.current_step`. Public for a host without a run log, whose runs have no row to move.
  @spec target(map(), String.t()) :: {:ok, {atom(), String.t() | nil}} | {:error, :unknown_outcome | :invalid_definition}
  def target(run, outcome) do
    with {:ok, steps} <- Steps.of_definition(run.definition), do: lead(run, steps, outcome)
  end

  defp lead(%{state: :queued, current_step: nil}, [first | _], outcome) do
    if outcome == start(), do: at(first), else: {:error, :unknown_outcome}
  end

  defp lead(run, steps, outcome) do
    step = Enum.find(steps, &(&1["key"] == run.current_step)) || %{}

    case Enum.find(List.wrap(step["outcomes"]), &(&1["key"] == outcome)) do
      nil -> {:error, :unknown_outcome}
      %{"to" => "end"} -> {:ok, {:succeeded, nil}}
      %{"to" => "end_failed"} -> {:ok, {:failed, nil}}
      %{"to" => key} -> steps |> Enum.find(&(&1["key"] == key)) |> at()
      _no_target -> {:error, :invalid_definition}
    end
  end

  defp at(%{"key" => key, "kind" => kind}) when kind in ["actions", "condition"], do: {:ok, {:running, key}}
  defp at(%{"key" => key, "kind" => kind}) when kind in ["wait", "person", "email"], do: {:ok, {:waiting, key}}
  defp at(_step), do: {:error, :invalid_definition}

  defp move(%{repo: repo} = wiring, run, move) do
    repo.transaction(fn ->
      with {:ok, moved} <- update_run(run, move),
           {:ok, _transition} <- record(wiring, run, moved, move),
           {:ok, _audit} <- audit(repo, run, moved, move),
           :ok <- Decide.withdraw(run, move.opts[:actor_id]),
           {:ok, _job} <- enqueue(move.next_job.(moved)) do
        moved
      else
        {:error, reason} -> repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, moved} -> {:ok, moved}
      {:error, reason} -> refused(run, reason)
    end
  rescue
    e -> refused(run, e)
  end

  # A failed Ash write rolls the transaction back itself, so its error arrives here. The run's row matched nothing: it has
  # moved on. Anything else is reported by name, without its values: an Ash error prints what it was writing.
  defp refused(run, reason) do
    cond do
      RunRecord.stale?(reason) ->
        {:error, :stale_step}

      key_taken?(reason) ->
        {:error, :already_open}

      true ->
        Samen.Observability.Failure.report_write(:automation_run_advance, run, reason)
        {:error, :unavailable}
    end
  end

  defp key_taken?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &match?(%{field: :open_key}, &1))
  defp key_taken?(_other), do: false

  defp update_run(run, %{target: {state, step}, opts: opts} = move) do
    params =
      state
      |> waits(opts)
      |> Map.merge(%{
        seq: move.seq,
        to: state,
        current_step: step,
        outcome: List.wrap(run.outcome) ++ RunRecord.bounded_outcomes(opts[:outcomes] || []),
        error_kind: if(state == :failed, do: ErrorKind.bound(opts[:error_kind] || :action_failed))
      })
      |> Map.merge(if(opts[:open_key], do: %{open_key: opts[:open_key]}, else: %{}))

    run
    |> Ash.Changeset.for_update(:advance, params)
    |> Ash.update(authorize?: false)
    |> with_org(run)
  end

  defp with_org({:ok, moved}, run), do: {:ok, %{moved | org_id: run.org_id}}
  defp with_org(error, _run), do: error

  defp waits(state, opts) when state in @open, do: Map.merge(@waits, Map.new(opts[:waits] || %{}))
  defp waits(_ended, _opts), do: @waits

  defp record(%{transition: transition}, run, moved, move) do
    transition
    |> Ash.Changeset.for_create(
      :record,
      %{
        org_id: run.org_id,
        run_id: run.id,
        seq: moved.step_seq,
        from_state: run.state,
        to_state: moved.state,
        from_step: run.current_step,
        to_step: moved.current_step,
        outcome: move.outcome,
        cause: move.cause,
        actor_id: move.opts[:actor_id],
        note: move.opts[:note]
      }
    )
    |> Ash.create(authorize?: false)
  end

  defp audit(repo, run, moved, move) do
    Samen.AuditEvent.insert(repo, %{
      event_type: "system",
      subject_id: run.id,
      actor_id: move.opts[:actor_id],
      correlation_id: run.org_id,
      detail:
        "automation.run.moved workflow=#{run.workflow_id} seq=#{moved.step_seq} from=#{run.current_step} " <>
          "to=#{moved.current_step} outcome=#{move.outcome} cause=#{move.cause} state=#{moved.state}"
    })
  end

  defp enqueue(nil), do: {:ok, nil}
  defp enqueue(job), do: Oban.insert(job)
end
