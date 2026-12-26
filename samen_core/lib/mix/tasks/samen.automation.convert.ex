defmodule Mix.Tasks.Samen.Automation.Convert do
  @shortdoc "Converts the stored workflows to steps, or prepares the way back; without an option it changes nothing."

  @moduledoc """
  `mix samen.automation.convert` reads every stored workflow and says what converting it to the step form (ADR-061) would do
  (`docs/upgrade/from-v0.1.0.md` steps D52, D54 and D58). Without `--apply` or `--back` it changes nothing.

      mix samen.automation.convert
      mix samen.automation.convert --apply
      mix samen.automation.convert --back --dry-run
      mix samen.automation.convert --back

  `--apply` stores the steps of every workflow that has none or whose list of actions is newer, and takes the runs that
  `--back` parked out again. `--back` prepares the way back to the release before: it pauses the workflows that release cannot
  run and parks the runs it cannot read. `--dry-run` prints what either would do. `--repo` and `--workflow-module` name them
  when the configuration does not.

  It prints the counts, then one line for each workflow that has no step form, for each with an escalation (it becomes a wait and
  a notice, or stays for an admin to replace), and for each action of a kind the app does not register. A line holds ids and a reason; names and configured values are not printed. When something could not be changed the
  task ends with an error, and can be run again. On a release without Mix, call `dry_run/1`, `convert/1`, `back_dry_run/1` and
  `back/1` of `Samen.Automation.Convert`.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Automation.Convert

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [repo: :string, workflow_module: :string, apply: :boolean, back: :boolean, dry_run: :boolean])
    if rest != [], do: Mix.raise("unexpected argument(s) #{inspect(rest)}")
    request = request(opts)
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts |> Status.resolve_repo() |> Status.start_repo!()

    case apply(Convert, request, [module_opts(opts)]) do
      {:ok, answer} ->
        Enum.each(lines(request, answer), fn line -> Mix.shell().info(line) end)
        failed = Map.get(answer, :failed, [])
        if failed != [], do: Mix.raise("#{length(failed)} could not be changed; run the task again:\n" <> Enum.map_join(failed, "\n", &"#{&1.id} org #{&1.org_id}: #{&1.reason}"))

      {:error, :no_automation_module} ->
        Mix.raise("no workflow resource: list Samen.Scopes.Automation in :host_domains, set `config :samen_core, Samen.Automation, workflow_module: ...` or pass --workflow-module")
    end
  end

  # What the options ask for: the function of `Convert`.
  @doc false
  @spec request(keyword()) :: :dry_run | :convert | :back_dry_run | :back
  def request(opts) do
    case {opts[:apply] || false, opts[:back] || false, opts[:dry_run] || false} do
      {true, true, _} -> Mix.raise("pass --apply or --back, not both")
      {_, false, true} -> :dry_run
      {false, false, false} -> :dry_run
      {true, false, false} -> :convert
      {false, true, true} -> :back_dry_run
      {false, true, false} -> :back
    end
  end

  @doc false
  @spec lines(atom(), map()) :: [String.t()]
  def lines(:dry_run, report), do: format(report)

  def lines(:convert, %{report: report} = done) do
    ["#{report.checked} workflow(s) checked, #{done.converted} converted, #{length(report.refused)} refused; #{done.restored} parked run(s) restored, held"] ++ rows(report)
  end

  def lines(:back_dry_run, back), do: ["nothing was changed; --back would pause and park:" | lines(:back, back)]

  def lines(:back, back) do
    ["#{length(back.pauses)} workflow(s) to stay paused, #{back.parks} run(s) parked, #{back.at_work} job(s) of runs still to finish"] ++
      Enum.map(back.pauses, &"paused #{line(&1)}")
  end

  @doc "The report as lines."
  @spec format(Convert.report()) :: [String.t()]
  def format(%{checked: checked, converts: converts, current: current, refused: refused} = report) do
    ["#{checked} workflow(s) checked, #{converts} convert, #{length(refused)} refused; nothing was changed", "#{current} hold their steps already"] ++ rows(report)
  end

  defp rows(%{refused: refused, unknown: unknown, escalations: escalations}),
    do: Enum.map(refused, &"refused #{line(&1)}") ++ Enum.map(escalations, &"escalation #{line(&1)}") ++ Enum.map(unknown, &"reported #{line(&1)}")

  defp line(row), do: "workflow #{row.id} org #{row.org_id}: #{row.reason}"

  defp module_opts(opts) do
    case Keyword.get(opts, :workflow_module) do
      nil -> []
      name -> [workflow_module: Module.concat([name])]
    end
  end
end
