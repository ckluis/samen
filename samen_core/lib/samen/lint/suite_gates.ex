defmodule Samen.Lint.SuiteGates do
  @moduledoc false
  # What must ask whether its suite is on, and does (`mix samen.verify.suite_gates`, `Samen.Suites`, ADR-059). Five answers:
  #
  #   1. a resource of the framework that the app lists has the policy `Samen.Policy.SuiteOff` ahead of all its others;
  #   2. a page of the framework that belongs to a suite is served behind a gate that asks: `Samen.Web.TenantAuthz`,
  #      `Samen.Web.Operator.Authz` or `Samen.Web.SuiteGate`, in `on_mount` of its `live_session` or of the page;
  #   3. `Samen.Web.SuiteGate` in an `on_mount` names a suite there is;
  #   4. a JSON:API router that serves a suite stands behind the plug `Samen.Api.SuiteGate` in a module of the app;
  #   5. a worker and an action of the framework name their suite, or that they are of none.
  #
  # Not seen: a page, a job or a tool of the app that works with a suite and does not say so, and what code does with
  # `authorize?: false`. The framework's own calls of that kind are in `samen_core/priv/suites/unauthorized_calls.tsv`.

  alias Samen.Automation.Action
  alias Samen.Lint.ModuleSource
  alias Samen.Suites

  # By name: samen_core does not depend on samen_web, and ash_json_api is optional.
  @web_gate Samen.Web.SuiteGate
  @page_gates [Samen.Web.TenantAuthz, Samen.Web.Operator.Authz, @web_gate]
  @json_api Module.concat(["AshJsonApi", "Resource", "Info"])

  # The workers of no suite. One that belongs to a suite is in `Samen.Suites.Plan.workers/0`, and asks.
  @kernel_workers [
    Samen.AI.Agent.TurnWorker,
    Samen.AI.Embeddings.ReembedWorker,
    Samen.Anchor.SealWorker,
    Samen.AuditChain.VerifyWorker,
    Samen.AuditEvent.PartitionManager,
    Samen.Backup.VerificationWorker,
    # what the app's own company bills
    Samen.Billing.UsageReportWorker,
    Samen.BreakGlass.ReconcileWorker,
    Samen.Delivery.Lifecycle.EmailWorker,
    Samen.Erasure.RequestWorker,
    Samen.Impersonation.ExpireWorker,
    Samen.Jobs.OverdueReportWorker,
    Samen.Jobs.RollupRefreshWorker,
    Samen.Kms.ErasureList.ExportWorker,
    Samen.Notifications.EmailDispatchWorker,
    Samen.Retention.SweepWorker,
    Samen.Reveal.AutoRevokeWorker,
    Samen.Reveal.ExpirySweepWorker,
    Samen.Webhook.DeliveryWorker,
    Samen.Webhook.IngestWorker
  ]

  @doc "The resources of the framework in `domains` whose first policy is not the one of their suite."
  @spec resources([module()], (module() -> boolean())) :: {non_neg_integer(), [String.t()]}
  def resources(domains, framework? \\ &Samen.Info.framework?/1) do
    resources = for domain <- domains, resource <- Ash.Domain.Info.resources(domain), framework?.(resource), do: {domain, resource}

    {length(resources),
     for({domain, resource} <- resources, not asks_first?(domain, resource), do: "#{inspect(resource)} does not ask for its suite before its other policies: `Samen.Policy.SuiteOff` is missing or not the first of them")}
  end

  # the policy of the API key's scopes only refuses, and stays ahead
  defp asks_first?(domain, resource) do
    domain
    |> Ash.Policy.Info.policies(resource)
    |> Enum.map(fn policy -> policy.condition |> List.wrap() |> Enum.map(&elem(&1, 0)) end)
    |> Enum.reject(&(&1 == [Samen.Policy.ApiKeyScopeRefused]))
    |> List.first()
    |> Kernel.==([Samen.Policy.SuiteOff])
  end

  @doc "The routes of `routers` to a page of a suite that no gate asks for, and the gates that name no suite."
  @spec pages([module()]) :: {non_neg_integer(), [String.t()]}
  def pages(routers) do
    routes = for router <- routers, %{metadata: %{phoenix_live_view: {page, _, _, session}}} = route <- router.__routes__(), do: {router, route.path, page, hooks(page, session)}
    of_a_suite = for {router, path, page, hooks} <- routes, ids = suites(page), ids != [], do: {router, path, page, ids, hooks}

    open =
      for {router, path, page, ids, hooks} <- of_a_suite, not Enum.any?(hooks, fn {gate, _} -> gate in @page_gates end) do
        "#{path} (#{inspect(page)}, #{inspect(router)}) is of #{list(ids)}, and nothing in front of it asks whether that is on: mount it with its " <>
          "`samen_*_routes` macro, or put `{Samen.Web.SuiteGate, #{inspect(hd(ids))}}` first in the `on_mount` of its `live_session`"
      end

    unknown =
      for {router, path, page, hooks} <- routes, {@web_gate, id} <- hooks, id not in Suites.ids() do
        "#{path} (#{inspect(page)}, #{inspect(router)}) asks `Samen.Web.SuiteGate` for #{inspect(id)}, which is no suite that can be off: #{list(Suites.ids())}"
      end

    {length(of_a_suite), Enum.uniq(open ++ unknown)}
  end

  defp suites(page), do: if(Code.ensure_loaded?(@web_gate), do: apply(@web_gate, :suites, [page]), else: [])

  defp hooks(page, session) do
    own = if Code.ensure_loaded?(page) and function_exported?(page, :__live__, 0), do: page.__live__() |> Map.get(:lifecycle, %{}) |> Map.get(:mount, []), else: []
    for %{id: {gate, arg}} <- (session |> Map.get(:extra, %{}) |> Map.get(:on_mount, []) |> List.wrap()) ++ own, do: {gate, arg}
  end

  @doc "The JSON:API routers among `modules` that serve a suite and stand behind no `Samen.Api.SuiteGate`."
  @spec api([module()]) :: {non_neg_integer(), [String.t()]}
  def api(modules) do
    serving = for module <- modules, ids = served(module), ids != [], do: {module, ids}
    gated = if serving == [], do: [], else: Enum.flat_map(modules, &gated_routers/1)

    {length(serving),
     for {router, ids} <- serving, router not in gated do
       "#{inspect(router)} serves #{list(ids)}, and no module of the app has `plug Samen.Api.SuiteGate, router: #{inspect(router)}`: put it in the API " <>
         "endpoint after the plug that reads the key"
     end}
  end

  defp served(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :domains, 0) and function_exported?(module, :init, 1) and Code.ensure_loaded?(@json_api) do
      domains = module.domains()

      for(domain <- domains, resource <- Ash.Domain.Info.resources(domain), json_api?(resource), route <- apply(@json_api, :routes, [resource, domains]), of <- Samen.Api.SuiteGate.resources(resource, route), do: Suites.id_of(of))
      |> Enum.uniq()
      |> Enum.filter(&(&1 in Suites.ids()))
    else
      []
    end
  end

  defp json_api?(resource), do: Module.concat(["AshJsonApi", "Resource"]) in Spark.extensions(resource)

  # A compiled plug pipeline does not say what is in it, so the source does.
  defp gated_routers(module) do
    with {:ok, source} <- ModuleSource.read(module) do
      for {:plug, _, [plug, [{_, _} | _] = opts]} <- ModuleSource.top_level(source.ast), ModuleSource.resolve(plug, source.aliases) == Samen.Api.SuiteGate, do: ModuleSource.resolve(opts[:router], source.aliases)
    else
      _ -> []
    end
  end

  @doc "The workers among `modules` that are in neither list, the names in a list that are no worker, and one that is in both."
  @spec workers([module()], %{Suites.id() => [module()]}) :: {non_neg_integer(), [String.t()]}
  def workers(modules, of_a_suite \\ Samen.Suites.Plan.workers()) do
    found = Enum.filter(modules, &worker?/1)
    named = Enum.flat_map(of_a_suite, &elem(&1, 1))

    {length(found),
     for(worker <- found -- (named ++ @kernel_workers), do: "#{inspect(worker)} names no suite: add it to `Samen.Suites.Plan.workers/0` and let it ask, or to the workers of no suite in `Samen.Lint.SuiteGates`") ++
       for(gone <- Enum.uniq(named ++ @kernel_workers) -- found, do: "#{inspect(gone)} is listed as a worker of the framework, and is none") ++
       for(both <- named, both in @kernel_workers, do: "#{inspect(both)} is listed as a worker of a suite and as one of none")}
  end

  defp worker?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__opts__, 0) and function_exported?(module, :perform, 1) and not of_a_scan?(module)

  # AshOban builds two workers for each scan, inside the resource. They are the resource's, and its suite is known.
  defp of_a_scan?(module) do
    resource = module |> Module.split() |> Enum.drop(-1) |> Module.concat()

    Spark.Dsl.is?(resource, Ash.Resource) and AshOban in Spark.extensions(resource) and
      Enum.any?(AshOban.Info.oban_triggers(resource), &(module in [&1.worker_module_name, &1.scheduler_module_name, &1.worker, &1.scheduler]))
  end

  @doc "The actions of the framework that do not say whose they are."
  @spec actions(%{String.t() => module()}) :: {non_neg_integer(), [String.t()]}
  def actions(registry \\ Action.registry()) do
    {own, of_the_app} = Enum.split_with(registry, fn {_kind, module} -> Application.get_application(module) == :samen_core end)

    {length(own),
     for({kind, module} <- own, Action.suite_of(module) not in [:kernel | Suites.ids()], do: "the action #{kind} (#{inspect(module)}) names no suite: `suite/0` answers one of #{list(Suites.ids())}, or `:kernel`") ++
       for({kind, module} <- of_the_app, Action.suite_of(module) not in [nil, :kernel | Suites.ids()], do: "the action #{kind} (#{inspect(module)}) names #{inspect(Action.suite_of(module))}, which is no suite that can be off: #{list(Suites.ids())}")}
  end

  defp list(ids), do: Enum.map_join(ids, ", ", &inspect/1)
end
