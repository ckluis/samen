defmodule Samen.Suites.Plan do
  @moduledoc false
  # What would stop if a suite of this app were switched off (`Samen.Suites`). It reads and changes nothing; `mix samen.suites --plan off
  # <id>` prints it, and a release without Mix calls it in the running app:
  #
  #     Samen.Suites.Plan.off(:outreach, MyApp.Repo) |> Samen.Suites.Plan.lines() |> Enum.each(&IO.puts/1)

  import Ecto.Query, only: [from: 2]

  alias Samen.Jobs.{Overdue, Triggers}
  alias Samen.Suites

  # the framework's own workers of a suite; the workers of its scans are found from its resources
  @workers %{
    marketing: [Samen.Marketing.CampaignWorker, Samen.Scopes.Marketing.SendWorker],
    outreach: [Samen.Sequences.SendWorker],
    automation: [
      Samen.Automation.AskWorker,
      Samen.Automation.DispatchWorker,
      Samen.Automation.EmailWorker,
      Samen.Automation.EventWorker,
      Samen.Automation.RunRecoveryWorker,
      Samen.Automation.RunWorker,
      Samen.Automation.StepWorker
    ],
    support: [Samen.Scopes.Support.SlaBreachWorker]
  }

  @doc false
  # Every framework worker of a suite. `Samen.Lint.SuiteGates` holds the ones of no suite.
  def workers, do: @workers

  @waiting ~w(available scheduled retryable)

  @type t :: %{
          suite: Suites.id(),
          present: boolean(),
          on: boolean(),
          with: [Suites.id()],
          operator_goes_on: boolean(),
          resources: [module()],
          api_types: [String.t()],
          actions: [String.t()],
          scans: [%{resource: module(), trigger: atom(), due: non_neg_integer(), held: non_neg_integer()}],
          jobs: %{String.t() => pos_integer()},
          linked: [{module(), atom(), Suites.id()}]
        }

  @doc """
  What switching off `id` stops now: `with` are the suites of the app that need it and have to be off too, and everything else is of `id`
  alone. `jobs` are the jobs that wait in the queue, by worker. Raises `ArgumentError` for a suite that cannot be off.
  """
  @spec off(Suites.id(), Ecto.Repo.t()) :: t()
  def off(id, repo) do
    state = Enum.find(Suites.status(), &(&1.id == id and not &1.always_on)) || raise(ArgumentError, "no suite #{inspect(id)} can be off: #{inspect(Suites.ids())}")
    domains = Enum.filter(Samen.HostDomains.registry(), &(Suites.id_of(&1) == id))
    resources = Enum.flat_map(domains, &Ash.Domain.Info.resources/1)

    %{
      suite: id,
      present: state.present,
      on: state.on,
      with: for(%{id: other, on: true} <- Suites.status(), other in state.needed_by, do: other),
      operator_goes_on: Suites.operator_side?(id),
      resources: resources,
      actions: for({kind, module} <- Enum.sort(Samen.Automation.Action.registry()), Samen.Automation.Action.suite_of(module) == id, do: kind),
      api_types: resources |> Enum.map(&Samen.Scope.ApiKey.json_api_type/1) |> Enum.reject(&is_nil/1) |> Enum.sort(),
      scans: domains |> Triggers.scans() |> Overdue.report(),
      jobs: if(state.present, do: jobs(repo, workers(id, resources)), else: %{}),
      linked: Suites.linked([id])
    }
  end

  defp workers(id, resources) do
    scans = for resource <- resources, AshOban in Spark.extensions(resource), trigger <- AshOban.Info.oban_triggers(resource), do: trigger.worker
    Enum.map(Map.get(@workers, id, []) ++ scans, &Oban.Worker.to_string/1)
  end

  defp jobs(repo, workers) do
    repo.all(from(j in Oban.Job, where: j.worker in ^workers and j.state in @waiting, group_by: j.worker, select: {j.worker, count(j.id)})) |> Map.new()
  end

  @doc "The plan as lines of text: names and counts, no content."
  @spec lines(t()) :: [String.t()]
  def lines(%{present: false} = plan), do: ["#{inspect(plan.suite)}: this app does not list it, so there is nothing to switch off"]

  def lines(plan) do
    [
      "#{inspect(plan.suite)} is #{if plan.on, do: "on", else: "off already"}. To switch it off: config :samen_core, Samen.Suites, off: #{inspect(Suites.off() ++ ([plan.suite | plan.with] -- Suites.off()))}",
      if(plan.with != [], do: "off with it, because they need it: #{Enum.map_join(plan.with, ", ", &inspect/1)} (plan them too)"),
      if(plan.operator_goes_on, do: "the operator organisation goes on with it"),
      "refused to everybody else: #{length(plan.resources)} resources",
      "its pages answer 404 and leave the menus",
      if(plan.api_types != [], do: "API types refused: #{Enum.join(plan.api_types, ", ")}"),
      if(plan.actions != [], do: "no longer offered to workflows and agents: #{Enum.join(plan.actions, ", ")}"),
      if(plan.suite == :automation, do: "runs that are under way are held, also after it is on again, until a person lets them go on; a late ticket of Support is marked, and nobody is told")
    ]
    |> Enum.concat(for scan <- plan.scans, do: "no longer scanned: #{inspect(scan.resource)} #{scan.trigger}, #{scan.due} due now, #{scan.held} held")
    |> Enum.concat(for {worker, count} <- Enum.sort(plan.jobs), do: "waiting jobs that will do nothing: #{count} of #{worker}")
    |> Enum.concat(for {resource, relationship, _id} <- plan.linked, do: "cannot be loaded: #{inspect(resource)}.#{relationship}")
    |> Enum.concat(["the tables and rows stay; export, erasure and retention go on"])
    |> Enum.reject(&is_nil/1)
  end
end
