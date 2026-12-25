defmodule Samen.Automation.Convert do
  @moduledoc """
  The stored workflows and the two releases (ADR-061 §4), for the person who runs the app: `mix samen.automation.convert`,
  or on a release without Mix these functions in the running app.

    * `dry_run/1` says what converting the stored workflows to steps would do, and changes nothing.
    * `convert/1` does it. A workflow is changed only in the two columns the release before does not read.
    * `back/1` prepares the way back to that release: it pauses the workflows it cannot run and parks the runs it cannot
      read. `back_dry_run/1` lists them and changes nothing. `convert/1` takes the parked runs out again.

  No run depends on the conversion: a workflow that has no steps yet is read as the one step it is
  (`Samen.Automation.Steps.of_workflow/1`). Each function can be called again; what is done already is left alone.

  They read and write across organisations. No tenant surface calls them. A report holds counts, ids and reasons, no names
  and no configuration. `opts` takes `:workflow_module`, `:run_module` and `:repo`.
  """

  require Ash.Expr
  require Ash.Query
  import Ecto.Query, only: [from: 2]

  alias Samen.Automation
  alias Samen.Automation.{RunPark, SavedCheck, Steps}

  @batch 500

  @type row :: %{id: String.t(), org_id: String.t(), reason: String.t()}
  @type report :: %{
          checked: non_neg_integer(),
          converts: non_neg_integer(),
          current: non_neg_integer(),
          unknown: [row()],
          escalations: [row()],
          refused: [row()]
        }
  @type done :: %{converted: non_neg_integer(), restored: non_neg_integer(), report: report(), failed: [row()]}
  @type back :: %{pauses: [row()], parks: non_neg_integer(), at_work: non_neg_integer(), failed: [row()]}

  @doc """
  `{:ok, report}`, or `{:error, :no_automation_module}` when the app has no workflow resource configured.

    * `converts` counts the workflows whose step form is complete and valid in shape, `current` those among them that hold
      it already;
    * `unknown` lists those among them with an action of a kind this app does not register. The action is kept; a run of it
      fails, as it does today;
    * `escalations` lists the workflows with an `escalate` action that hold it still: most become a wait and a notice
      (`Samen.Automation.Steps.Unfold`), and the reason says so; the others keep it until an admin changes them;
    * `refused` lists the workflows that have no step form. They are left as they are.
  """
  @spec dry_run(keyword()) :: {:ok, report()} | {:error, :no_automation_module}
  def dry_run(opts \\ []) do
    with {:ok, workflows} <- workflows(opts), do: {:ok, report(workflows)}
  end

  @doc """
  Convert every stored workflow that is not `current`, and take every parked run out again. `converted` and `restored`
  count them, `report` is the one of `dry_run/1` from before, and `failed` lists what was not changed: a workflow somebody
  saved in the meantime is one, and the next call converts it.
  """
  @spec convert(keyword()) :: {:ok, done()} | {:error, :no_automation_module}
  def convert(opts \\ []) do
    with {:ok, workflows} <- workflows(opts) do
      stale = for workflow <- workflows, {:ok, %{steps: steps}} <- [form(workflow)], not current?(workflow, steps), do: workflow
      failed = for workflow <- stale, {:error, _} <- [store(workflow)], do: row(workflow, "the workflow was not changed")
      {restored, lost} = each_run(opts, :unpark, &Ash.Query.filter(&1, not is_nil(parked_state)))
      {:ok, %{converted: length(stale) - length(failed), restored: restored, report: report(workflows), failed: failed ++ lost}}
    end
  end

  @doc "What `back/1` would do. Changes nothing."
  @spec back_dry_run(keyword()) :: {:ok, back()} | {:error, :no_automation_module}
  def back_dry_run(opts \\ []) do
    with {:ok, workflows} <- workflows(opts) do
      pauses = for workflow <- foreign(workflows), do: row(workflow, "the release before cannot run its steps")
      {:ok, %{pauses: pauses, parks: count(opts, &unreadable/1), at_work: at_work(opts), failed: []}}
    end
  end

  @doc """
  Prepare the way back. `pauses` lists the active workflows the release before cannot run, now paused; they stay paused until
  an admin activates them. `parks` counts the runs that were parked. `at_work` counts the
  jobs of runs that are not finished: call again until it is 0 before the release before starts, because it does not take them. A workflow of one step
  needs no change and gets none.
  """
  @spec back(keyword()) :: {:ok, back()} | {:error, :no_automation_module}
  def back(opts \\ []) do
    with {:ok, %{pauses: rows}} <- back_dry_run(opts), {:ok, workflows} <- workflows(opts) do
      ids = Enum.map(rows, & &1.id)
      failed = for workflow <- workflows, workflow.id in ids, {:error, _} <- [pause(workflow, opts)], do: row(workflow, "the workflow was not paused")
      {parked, lost} = each_run(opts, :park, &unreadable/1)
      failed_ids = Enum.map(failed, & &1.id)
      {:ok, %{pauses: Enum.reject(rows, &(&1.id in failed_ids)), parks: parked, at_work: at_work(opts), failed: failed ++ lost}}
    end
  end

  # ── workflows ───────────────────────────────────────────────────────────────────────────────────────────────────

  defp workflows(opts) do
    case Automation.workflow_module(opts) do
      nil -> {:error, :no_automation_module}
      workflow_module -> {:ok, SavedCheck.stored(workflow_module)}
    end
  end

  defp report(workflows) do
    report = Enum.reduce(workflows, %{checked: 0, converts: 0, current: 0, unknown: [], escalations: [], refused: []}, &count_in/2)
    %{report | unknown: Enum.reverse(report.unknown), escalations: Enum.reverse(report.escalations), refused: Enum.reverse(report.refused)}
  end

  defp count_in(workflow, report) do
    report = %{report | checked: report.checked + 1}

    case form(workflow) do
      {:ok, %{steps: steps, unknown: unknown}} ->
        rows = for %{position: position} <- unknown, do: row(workflow, "action #{position} is of a kind this app does not register; it is kept")
        current = if current?(workflow, steps), do: 1, else: 0
        %{report | converts: report.converts + 1, current: report.current + current, unknown: Enum.reverse(rows) ++ report.unknown, escalations: escalations(workflow, steps) ++ report.escalations}

      {:error, reason} ->
        %{report | refused: [row(workflow, reason) | report.refused]}
    end
  end

  @alone "its escalation becomes a wait and a notice"
  @beside "its escalation becomes a wait and a notice; while a run waits, another start for the same record is skipped, with the other actions of the workflow"
  @kept "an escalation runs beside the steps after it and stays; an admin replaces it by a wait and a notice"

  # What the conversion does to an escalation, for each workflow whose stored form has one.
  defp escalations(workflow, steps) do
    cond do
      Enum.any?(steps, &Steps.Unfold.escalates?/1) -> [row(workflow, @kept)]
      current?(workflow, steps) or not Steps.Unfold.of_list?(steps, workflow.actions) -> []
      length(workflow.actions) == 1 -> [row(workflow, @alone)]
      true -> [row(workflow, @beside)]
    end
  end

  defp form(workflow) do
    with {:ok, %{steps: steps} = form} <- read_form(workflow),
         :ok <- Steps.Validate.shape(steps) do
      {:ok, form}
    else
      {:error, [problem | _]} -> {:error, Steps.Validate.message(problem)}
      {:error, reason} -> {:error, to_string(reason)}
    end
  end

  # A workflow of several steps has its form already; its list of actions only stands for it.
  defp read_form(workflow) do
    if foreign?(workflow) do
      with {:ok, steps} <- Steps.of_workflow(workflow), do: {:ok, %{steps: steps, unknown: []}}
    else
      with {:ok, %{steps: steps} = form} <- Steps.from_flat(workflow),
           do: {:ok, %{form | steps: Steps.Save.steps_for(workflow.actions || [], workflow.steps) || steps}}
    end
  end

  defp current?(workflow, steps), do: workflow.steps == steps and workflow.steps_from_digest == Steps.flat_digest(workflow)

  # Written only while the row has the digest that was read, which every save of this release changes. A save of the release
  # before leaves it, and its list is then newer than these steps, so the list is what runs (`Steps.of_workflow/1`). The row
  # keeps its time of change, because nothing an author wrote has changed.
  defp store(workflow) do
    {:ok, %{steps: steps}} = form(workflow)
    digest = workflow.steps_from_digest

    changeset =
      workflow
      |> Ash.Changeset.for_update(:update, %{}, authorize?: false)
      |> Ash.Changeset.force_change_attributes(%{steps: steps, steps_from_digest: Steps.flat_digest(workflow)})
      |> Ash.Changeset.atomic_update(:updated_at, Ash.Expr.expr(updated_at))

    changeset =
      if digest,
        do: Ash.Changeset.filter(changeset, Ash.Expr.expr(steps_from_digest == ^digest)),
        else: Ash.Changeset.filter(changeset, Ash.Expr.expr(is_nil(steps_from_digest)))

    write(changeset, :automation_convert, workflow.org_id)
  end

  defp foreign(workflows), do: Enum.filter(workflows, &(&1.status == :active and foreign?(&1)))
  defp foreign?(workflow), do: Steps.mirror_of_steps() in List.wrap(workflow.actions)

  defp pause(workflow, opts) do
    result = workflow |> Ash.Changeset.for_update(:update, %{status: :paused}, authorize?: false) |> write(:automation_back_pause, workflow.org_id)
    with {:ok, _} <- result, do: audit(workflow, "automation.workflow.paused_for_release_before", opts)
    result
  end

  # ── runs ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp unreadable(query) do
    kinds = RunPark.unreadable_kinds()
    Ash.Query.filter(query, is_nil(parked_state) and (state == :waiting or (state == :running and not is_nil(held_at)) or error_kind in ^kinds))
  end

  @unfinished ~w(available scheduled executing retryable suspended)

  # The release before has neither queue: a job in it stays there until this release is back.
  defp at_work(opts) do
    repo = Automation.repo(opts) || raise ArgumentError, "name the repo of Automation (config :samen_core, Samen.Automation, repo: ...)"
    repo.aggregate(from(j in Oban.Job, where: j.queue in ["automation_steps", "automation_emails"] and j.state in ^@unfinished), :count)
  end

  defp count(opts, narrow) do
    case Automation.run_module(opts) do
      nil -> 0
      # authz-scope: the operator's count over every organisation
      run_module -> run_module |> Ash.Query.new() |> narrow.() |> Ash.count!(authorize?: false)
    end
  end

  # A run that was written no longer matches, so the next batch is new. A batch with a failure ends the walk.
  defp each_run(opts, action, narrow, done \\ 0) do
    runs = opts |> Automation.run_module() |> batch(narrow)
    failed = for run <- runs, {:error, _} <- [write_run(run, action, opts)], do: row(run, "the run was not changed")
    done = done + length(runs) - length(failed)

    if runs == [] or failed != [], do: {done, failed}, else: each_run(opts, action, narrow, done)
  end

  defp batch(nil, _narrow), do: []

  defp batch(run_module, narrow) do
    run_module
    |> Ash.Query.new()
    |> narrow.()
    |> Ash.Query.ensure_selected([:org_id, :outcome])
    |> Ash.Query.sort(:id)
    |> Ash.Query.limit(@batch)
    # authz-scope: the operator's walk over every organisation; each run is written by its own id
    |> Ash.read!(authorize?: false)
  end

  defp write_run(run, action, opts) do
    result = run |> Ash.Changeset.for_update(action, %{}, authorize?: false) |> write(:automation_run_park, run.org_id)
    with {:ok, _} <- result, do: audit(run, "automation.run.#{action}ed", opts)
    result
  end

  # ── both ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp write(changeset, name, org_id) do
    result = Ash.update(changeset, authorize?: false)
    with {:error, reason} <- result, do: Samen.Observability.Failure.report_write(name, org_id, reason)
    result
  end

  defp audit(record, detail, opts) do
    repo = Automation.repo(opts)
    if repo, do: Samen.AuditEvent.insert(repo, %{event_type: "system", subject_id: record.id, actor_id: nil, correlation_id: record.org_id, detail: detail})
  end

  defp row(record, reason), do: %{id: record.id, org_id: record.org_id, reason: reason}
end
