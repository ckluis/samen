defmodule Mix.Tasks.Samen.Automation.Check do
  @shortdoc "Lists stored workflows with an action that a save would refuse. Changes nothing."

  @moduledoc """
  `mix samen.automation.check` lists every stored workflow action that `Samen.Automation.SavedCheck` would refuse if it
  were saved today (`docs/upgrade/from-v0.1.0.md` step D50). It reads the database and changes nothing.

  Such a workflow keeps its place: it can be renamed, paused and run, and a run records the failing action. Its author
  repairs or removes the action the next time they edit it.

      mix samen.automation.check
      mix samen.automation.check --repo MyApp.Repo --workflow-module MyApp.Automation.Workflow

  One line for each action: the workflow's id, the organisation's id, the action's position, its kind and the reason.
  Names and configured values are not printed. On a release without Mix, call `Samen.Automation.SavedCheck.run/1`.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Automation.SavedCheck

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [repo: :string, workflow_module: :string])
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts |> Status.resolve_repo() |> Status.start_repo!()

    case SavedCheck.run(module_opts(opts)) do
      {:ok, report} ->
        Enum.each(format(report), fn line -> Mix.shell().info(line) end)

      {:error, :no_automation_module} ->
        Mix.raise("no workflow resource: list Samen.Scopes.Automation in :host_domains, set `config :samen_core, Samen.Automation, workflow_module: ...` or pass --workflow-module")
    end
  end

  @doc "The report as lines."
  @spec format(%{checked: non_neg_integer(), refused: [map()]}) :: [String.t()]
  def format(%{checked: checked, refused: refused}) do
    ids = refused |> Enum.uniq_by(& &1.id) |> length()

    Enum.map(refused, fn r ->
      "workflow #{r.id} org #{r.org_id} action #{r.position} (#{r.kind || "no registered kind"}): #{r.reason}"
    end) ++ ["#{checked} workflow(s) checked, #{ids} with an action a save would refuse"]
  end

  defp module_opts(opts) do
    case Keyword.get(opts, :workflow_module) do
      nil -> []
      name -> [workflow_module: Module.concat([name])]
    end
  end
end
