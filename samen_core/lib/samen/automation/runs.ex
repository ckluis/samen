defmodule Samen.Automation.Runs do
  @moduledoc """
  The open runs of a workflow: how many there may be, and what a person does with them (ADR-061 §6).

    * `cancel/3` and `cancel_all/3` end runs. Who may change the workflow may cancel its runs.
    * `release/3` lets the held runs of a workflow go on without a change of the workflow, for example after its owner
      became an active member again.
    * A workflow that can wait has at most 1,000 open runs, and an organisation at most 10,000. A run over that is recorded
      as skipped, `:too_many_open_runs`. Runs that start at the same moment count each other.
  """

  require Ash.Query

  alias Samen.Automation
  alias Samen.Automation.{Advance, Envelope, Steps, StepWorker}

  @open [:queued, :running, :waiting]
  @per_workflow 1_000
  @per_org 10_000

  @type refusal :: :not_found | :forbidden | :finished | :not_configured | :unavailable

  @doc "The key under which a workflow that can wait has one open run for a record; `nil` for a run without a record."
  @spec open_key(term(), term()) :: String.t() | nil
  def open_key(_workflow_id, none) when none in [nil, ""], do: nil
  def open_key(workflow_id, record_id), do: "#{workflow_id}:#{record_id}"

  @doc "Whether one more run fits. The run that asks is stored already and counts itself."
  @spec room(term(), term()) :: :ok | {:skip, :too_many_open_runs} | {:error, :unavailable}
  def room(workflow_id, org_id) do
    with {:ok, of_workflow} <- count(&Ash.Query.filter(&1, workflow_id == ^workflow_id and state in ^@open)),
         {:ok, of_org} <- count(&Ash.Query.filter(&1, org_id == ^org_id and state in ^@open)) do
      if of_workflow > @per_workflow or of_org > @per_org, do: {:skip, :too_many_open_runs}, else: :ok
    end
  end

  @doc "How many runs of a workflow are open, those parked for an earlier release included."
  @spec count_open(term()) :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def count_open(workflow_id), do: count(&Ash.Query.filter(&1, workflow_id == ^workflow_id and (state in ^@open or parked_state in [:running, :waiting])))

  defp count(narrow) do
    case Automation.run_module() do
      nil ->
        {:ok, 0}

      run_module ->
        # authz-scope: a count, of one workflow or one organisation; no row leaves this module
        case run_module |> Ash.Query.new() |> narrow.() |> Ash.count(authorize?: false) do
          {:ok, count} ->
            {:ok, count}

          {:error, reason} ->
            Samen.Observability.Failure.report(:automation_open_runs, nil, reason)
            {:error, :unavailable}
        end
    end
  end

  @doc "Cancel one run. A step that is running finishes, and nothing after it starts."
  @spec cancel(term(), String.t(), keyword()) :: {:ok, struct()} | {:error, refusal()}
  def cancel(scope, run_id, opts \\ []) do
    with {:ok, run} <- find(Automation.run_module(opts), run_id, scope),
         {:ok, _workflow} <- may_change(run.workflow_id, scope, opts),
         do: end_run(run, scope, opts, 5)
  end

  @doc "Cancel every open run of a workflow. `{:ok, cancelled}`, or `{:error, {cancelled, left}}` when some could not be. Pause the workflow first, or it goes on starting new ones."
  @spec cancel_all(term(), String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, refusal() | {non_neg_integer(), pos_integer()}}
  def cancel_all(scope, workflow_id, opts \\ []) do
    with {:ok, workflow} <- may_change(workflow_id, scope, opts) do
      results = for run <- of_workflow(workflow, opts, &Ash.Query.filter(&1, state in ^@open)), do: end_run(run, scope, opts, 5)
      left = Enum.count(results, &(not match?({:ok, _}, &1) and &1 != {:error, :finished}))
      cancelled = Enum.count(results, &match?({:ok, _}, &1))
      if left == 0, do: {:ok, cancelled}, else: {:error, {cancelled, left}}
    end
  end

  # A run that moved between the read and the cancel is read again: the person wants it ended wherever it is.
  defp end_run(_run, _scope, _opts, 0), do: {:error, :unavailable}

  defp end_run(run, scope, opts, tries) do
    case Advance.cancel(run, run.step_seq, Keyword.put(opts, :actor_id, actor(scope)[:id])) do
      {:error, :stale_step} -> with {:ok, run} <- find(run.__struct__, run.id, scope), do: end_run(run, scope, opts, tries - 1)
      answer -> answer
    end
  end

  @doc "Let the held runs of a workflow go on. A run whose workflow is still stopped is held again when its turn comes."
  @spec release(term(), String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, refusal()}
  def release(scope, workflow_id, opts \\ []) do
    with {:ok, workflow} <- may_change(workflow_id, scope, opts), do: release_all(workflow, opts)
  end

  @doc false
  # The engine's own release, in the transaction that starts the workflow again (`Samen.Automation.ReleaseHeld`).
  @spec release_all(struct(), keyword()) :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def release_all(workflow, opts \\ []) do
    workflow
    |> of_workflow(opts, &Ash.Query.filter(&1, not is_nil(held_at) and state in [:running, :waiting]))
    |> Enum.reduce_while({:ok, 0}, fn run, {:ok, released} ->
      case go_on(run) do
        :ok -> {:cont, {:ok, released + 1}}
        :moved -> {:cont, {:ok, released}}
        {:error, :unavailable} = error -> {:halt, error}
      end
    end)
  end

  # A waiting run is found by its time again. One between two steps gets the job of its step anew: the first one ended when it
  # found the workflow stopped, and still counts for the uniqueness of jobs. The run is released with its job or stays held.
  defp go_on(run) do
    Ash.DataLayer.transaction(run.__struct__, fn ->
      released = run |> Ash.Changeset.for_update(:release, %{}, authorize?: false) |> Ash.update(authorize?: false)
      with {:ok, _run} <- released, {:ok, _job} <- job(run), do: :ok, else: ({:error, reason} -> Ash.DataLayer.rollback(run.__struct__, reason))
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> not_released(run, reason)
    end
  rescue
    e -> not_released(run, e)
  end

  defp not_released(run, reason) do
    if Samen.Automation.RunRecord.stale?(reason) do
      :moved
    else
      Samen.Observability.Failure.report_write(:automation_run_release, run.org_id, reason)
      {:error, :unavailable}
    end
  end

  defp job(%{state: :running} = run), do: run |> Envelope.of_run() |> StepWorker.new(unique: nil, queue: queue(run)) |> Oban.insert()
  defp job(_waiting), do: {:ok, nil}

  defp queue(run) do
    case Steps.of_definition(run.definition) do
      {:ok, steps} -> Steps.queue(steps)
      _none -> :automation_steps
    end
  end

  defp of_workflow(workflow, opts, narrow) do
    case Automation.run_module(opts) do
      nil ->
        []

      run_module ->
        run_module
        |> Ash.Query.filter(org_id == ^workflow.org_id and workflow_id == ^workflow.id)
        |> narrow.()
        |> Ash.Query.ensure_selected([:org_id, :definition, :outcome])
        |> Ash.read!(authorize?: false)
    end
  end

  defp may_change(workflow_id, scope, opts) do
    with {:ok, workflow} <- find(Automation.workflow_module(opts), workflow_id, scope) do
      if workflow |> Ash.Changeset.for_update(:update, %{}, scope: scope) |> Ash.can?(actor(scope)), do: {:ok, workflow}, else: {:error, :forbidden}
    end
  end

  @doc false
  # Read as the person: a row of another organisation is not there.
  @spec find(module() | nil, term(), term()) :: {:ok, struct()} | {:error, refusal()}
  def find(nil, _id, _scope), do: {:error, :not_configured}
  def find(resource, id, scope), do: resource |> Ash.Query.new() |> row(id, scope: scope)

  @doc false
  # The run of an approval, in the organisation of the approval.
  @spec find_own(term(), term()) :: {:ok, struct()} | {:error, refusal()}
  def find_own(id, org_id) do
    case Automation.run_module() do
      nil -> {:error, :not_configured}
      run_module -> run_module |> Ash.Query.filter(org_id == ^org_id) |> row(id, authorize?: false)
    end
  end

  defp row(query, id, opts) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %{} = row} <- query |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one(opts) do
      {:ok, row}
    else
      {:error, reason} when not is_struct(reason, Ash.Error.Forbidden) ->
        Samen.Observability.Failure.report(:automation_runs_find, nil, reason)
        {:error, :unavailable}

      _not_there ->
        {:error, :not_found}
    end
  end

  defp actor(%{actor: %{} = actor}), do: actor
  defp actor(actor) when is_map(actor), do: actor
  defp actor(_nobody), do: %{}
end
