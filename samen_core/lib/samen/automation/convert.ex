defmodule Samen.Automation.Convert do
  @moduledoc """
  What converting the stored workflows to steps (ADR-061 §4) would do, read across organisations and written to nothing
  (`mix samen.automation.convert`).
  """

  alias Samen.Automation.{SavedCheck, Steps}

  @type row :: %{id: String.t(), org_id: String.t(), reason: String.t()}
  @type report :: %{checked: non_neg_integer(), converts: non_neg_integer(), unknown: [row()], refused: [row()]}

  @doc """
  `{:ok, report}`, or `{:error, :no_automation_module}` when the app has no workflow resource configured. `opts` takes
  `:workflow_module`.

    * `converts` counts the workflows whose step form is complete and valid in shape;
    * `unknown` lists those among them with an action of a kind this app does not register. The action is kept; a run of it
      fails, as it does today;
    * `refused` lists the workflows that have no step form. They would be left as they are.

  Rows carry ids and a reason, no names and no configuration.
  """
  @spec dry_run(keyword()) :: {:ok, report()} | {:error, :no_automation_module}
  def dry_run(opts \\ []) do
    case Samen.Automation.workflow_module(opts) do
      nil -> {:error, :no_automation_module}
      workflow_module -> {:ok, workflow_module |> SavedCheck.stored() |> Enum.reduce(empty(), &count/2) |> ordered()}
    end
  end

  defp empty, do: %{checked: 0, converts: 0, unknown: [], refused: []}
  defp ordered(report), do: %{report | unknown: Enum.reverse(report.unknown), refused: Enum.reverse(report.refused)}

  defp count(workflow, report) do
    report = %{report | checked: report.checked + 1}

    with {:ok, %{steps: steps, unknown: unknown}} <- form(workflow),
         :ok <- Steps.Validate.shape(steps) do
      rows = for %{position: position} <- unknown, do: row(workflow, "action #{position} is of a kind this app does not register; it is kept")
      %{report | converts: report.converts + 1, unknown: Enum.reverse(rows) ++ report.unknown}
    else
      {:error, [problem | _]} -> %{report | refused: [row(workflow, Steps.Validate.message(problem)) | report.refused]}
      {:error, reason} -> %{report | refused: [row(workflow, to_string(reason)) | report.refused]}
    end
  end

  # A workflow of several steps has its form already; its list of actions only stands for it.
  defp form(workflow) do
    if Steps.mirror_of_steps() in List.wrap(workflow.actions),
      do: with({:ok, steps} <- Steps.of_workflow(workflow), do: {:ok, %{steps: steps, unknown: []}}),
      else: Steps.from_flat(workflow)
  end

  defp row(workflow, reason), do: %{id: workflow.id, org_id: workflow.org_id, reason: reason}
end
