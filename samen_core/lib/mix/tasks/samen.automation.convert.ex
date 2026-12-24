defmodule Mix.Tasks.Samen.Automation.Convert do
  @shortdoc "Counts the stored workflows that convert to steps and lists those that do not. Changes nothing."

  @moduledoc """
  `mix samen.automation.convert` reads every stored workflow and says what converting it to the step form (ADR-061) would do
  (`docs/upgrade/from-v0.1.0.md` step D52). It is a dry run: it changes nothing, and it has no option that does.

      mix samen.automation.convert
      mix samen.automation.convert --repo MyApp.Repo --workflow-module MyApp.Automation.Workflow

  It prints the counts, then one line for each workflow that has no step form, and for each action of a kind the app does not
  register. A line holds ids and a reason; names and configured values are not printed. On a release without Mix, call
  `Samen.Automation.Convert.dry_run/1`.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Automation.Convert

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [repo: :string, workflow_module: :string])
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts |> Status.resolve_repo() |> Status.start_repo!()

    case Convert.dry_run(module_opts(opts)) do
      {:ok, report} ->
        Enum.each(format(report), fn line -> Mix.shell().info(line) end)

      {:error, :no_automation_module} ->
        Mix.raise("no workflow resource: set `config :samen_core, Samen.Automation, workflow_module: ...` or pass --workflow-module")
    end
  end

  @doc "The report as lines."
  @spec format(Convert.report()) :: [String.t()]
  def format(%{checked: checked, converts: converts, unknown: unknown, refused: refused}) do
    ["#{checked} workflow(s) checked, #{converts} convert, #{length(refused)} refused; nothing was changed"] ++
      Enum.map(refused, &"refused #{line(&1)}") ++ Enum.map(unknown, &"reported #{line(&1)}")
  end

  defp line(row), do: "workflow #{row.id} org #{row.org_id}: #{row.reason}"

  defp module_opts(opts) do
    case Keyword.get(opts, :workflow_module) do
      nil -> []
      name -> [workflow_module: Module.concat([name])]
    end
  end
end
