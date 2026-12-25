defmodule Samen.ResourceGovernance do
  @moduledoc false
  # What every Ash resource of an app must carry so that the framework's guarantees reach it (`mix samen.verify.resources`).
  #
  # A plain `use Ash.Resource`, or a resource without policies, compiles and works, and every other gate step looks at what is
  # registered and extended, so it would not see one. For each resource module of the app, `problems/2` checks that it:
  #
  #   1. is registered in a domain of `:ash_domains` (an unregistered one is invisible to the other steps), or is the app's
  #      approvals table, which `config :samen_core, Samen.Approvals, approval_resource:` names;
  #   2. is declared with `use Samen.Resource` (`Samen.Extension`: prefixed columns, `org_id`, catalog, vault routing);
  #   3. has the policy authorizer and at least one policy;
  #   4. when it has an `org_id`, narrows EVERY read, create, update and destroy by a known tenant policy (below);
  #   5. when it declares a JSON:API type, starts its policies with the API-key scope check
  #      (`Samen.ApiKeyScopeGuard.guarded?/1`).
  #
  # ## What counts as narrowed
  #
  # An action is narrowed when a policy that always applies to it (its condition names only actions or action types, or is
  # `always()`) admits nobody but through a tenant check: `Samen.Policy.OrgScope`, `OrgIsSelf`, `OwnerOnly`, `RecipientOnly`,
  # `AggregateActorOnly`, `FilesUnderActorOrg`, `OperatorAccountTarget`, `OperatorAdminOnly`, `FleetAdminOnly`,
  # `FleetIngressOnly` or `FleetOwnAppOnly`. A policy that admits nobody counts too, and so does one that admits only the
  # job runner (`AshOban.Checks.AshObanInteraction`), which no request can be. `authorize_if OrgScope` followed by `authorize_if always()` in ONE policy does not: checks of a policy are
  # alternatives. An unconditional `bypass` that admits everybody opens the action again. An app's own check module is
  # accepted when the app names it in `config :samen_core, :tenant_policy_checks, [MyApp.Policy.InMyClinic]`.
  #
  # Not judged: a `bypass` under a condition on the actor, what a check module does inside, and generic actions
  # (`action :name`): they load no rows of the resource by themselves, and the read-scope check judges the calls in their code.
  #
  # ## Actions that are open on purpose
  #
  # A policy that lets everybody through says why, where it stands, in a `description` that starts with `open:`:
  #
  #     bypass action(:read_public) do
  #       description "open: the public help pages have no actor; the action itself returns published posts only"
  #       authorize_if always()
  #     end
  #
  # The gate prints each one. An `open:` policy that opens nothing fails.
  #
  # ## Exceptions
  #
  #     config :samen_core, :ungoverned_resources, %{MyApp.Import.Row => "staging table, read by one job, no HTTP surface"}
  #
  # The gate prints each exception with its reason. One without a reason, for a module that is no resource of the app, or for
  # a resource with no problem left, fails.

  alias Ash.Policy.Check.{Action, ActionType, Static}

  @tenant_checks [
    Samen.Policy.OrgScope,
    Samen.Policy.OrgIsSelf,
    Samen.Policy.OwnerOnly,
    Samen.Policy.RecipientOnly,
    Samen.Policy.AggregateActorOnly,
    Samen.Policy.FilesUnderActorOrg,
    Samen.Policy.OperatorAccountTarget,
    Samen.Policy.OperatorAdminOnly,
    Samen.Policy.FleetAdminOnly,
    Samen.Policy.FleetIngressOnly,
    Samen.Policy.FleetOwnAppOnly
  ]

  # Checks that only the framework's own machinery passes, never a request.
  @system_checks [AshOban.Checks.AshObanInteraction]

  @type report :: %{
          checked: non_neg_integer(),
          open: [{module(), [atom()], String.t()}],
          violations: [String.t()],
          exceptions: [{module(), String.t()}]
        }

  @doc "The policy checks that count as tenant narrowing: the framework's, and the app's own from `:tenant_policy_checks`."
  @spec tenant_checks() :: [module()]
  def tenant_checks, do: @tenant_checks ++ Application.get_env(:samen_core, :tenant_policy_checks, [])

  @doc """
  Judge `resources` (every Ash resource module of the app) against the registered `domains` and the written `exceptions`.
  """
  @spec report([module()], [module()], %{module() => String.t()}) :: report()
  def report(resources, domains, exceptions \\ %{}) do
    registered = domains |> Enum.flat_map(&Ash.Domain.Info.resources/1) |> MapSet.new() |> MapSet.put(approvals_table())
    found = Map.new(resources, &{&1, problems(&1, registered)})

    open = for {r, problems} <- found, problems != [], not Map.has_key?(exceptions, r), p <- problems, do: "#{inspect(r)}: #{p}"

    {valid, bad} =
      exceptions
      |> Enum.sort()
      |> Enum.split_with(fn {r, why} -> reason?(why) and Map.get(found, r, []) != [] end)

    %{
      checked: length(resources),
      open: for(r <- Enum.sort(resources), {_, [_ | _] = names, why} <- open_policies(r), do: {r, names, why}),
      violations: Enum.sort(open) ++ Enum.map(bad, &bad_exception(&1, found)),
      exceptions: valid
    }
  end

  @doc "The problems of one resource, each with its fix. `registered` is the set of resources the app's domains list."
  @spec problems(module(), MapSet.t(module())) :: [String.t()]
  def problems(resource, registered) do
    extensions = Spark.extensions(resource)

    List.flatten([
      unless(resource in registered, do: registration(resource)),
      unless(Samen.Extension in extensions,
        do:
          "is not declared with `use Samen.Resource`, so it has no `org_id`, no prefixed columns, no catalog row and no vault " <>
            "routing — declare it with `use Samen.Resource` (or run `mix samen.gen.resource`)"
      ),
      policy_problems(resource),
      idle_open_policies(resource),
      exposure_problem(resource)
    ])
    |> Enum.reject(&is_nil/1)
  end

  # The approvals engine finds its table through its own config; the table's domain stays out of `:ash_domains` on purpose.
  defp approvals_table, do: Keyword.get(Application.get_env(:samen_core, Samen.Approvals, []), :approval_resource)

  defp registration(resource) do
    case Ash.Resource.Info.domain(resource) do
      nil -> "belongs to no domain, so no other gate step sees it — give it a `domain:` that `:ash_domains` lists"
      domain -> "is not listed by a domain in `:ash_domains` — add it to the `resources` of #{inspect(domain)} and that domain to the config"
    end
  end

  defp policy_problems(resource) do
    cond do
      Ash.Policy.Authorizer not in Ash.Resource.Info.authorizers(resource) ->
        "has no policy authorizer, so every caller may do everything — add `authorizers: [Ash.Policy.Authorizer]` and policies"

      policies(resource) == [] ->
        "has the policy authorizer but no policy — write its policies, starting with `authorize_if Samen.Policy.OrgScope`"

      Ash.Resource.Info.attribute(resource, :org_id) == nil ->
        nil

      true ->
        case for(a <- judged(resource), not narrowed?(resource, a), not opened?(resource, a), do: a.name) do
          [] ->
            nil

          names ->
            "has an `org_id`, but no tenant policy always narrows #{Enum.map_join(names, ", ", &inspect/1)} — add " <>
              "`policy always() do authorize_if Samen.Policy.OrgScope end` (one check per policy: checks in one policy are alternatives), or say why it is open: `description \"open: <why>\"` in its policy"
        end
    end
  end

  defp judged(resource), do: resource |> Ash.Resource.Info.actions() |> Enum.reject(&(&1.type == :action))

  defp opened?(resource, action), do: Enum.any?(open_policies(resource), fn {_, names, _} -> action.name in names end)

  # Each policy with an `open: <why>` description, the actions it leaves open, and the reason.
  defp open_policies(resource) do
    if Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource) and Ash.Resource.Info.attribute(resource, :org_id) != nil do
      for %{description: "open:" <> why} = policy <- policies(resource), String.trim(why) != "" do
        names = for a <- judged(resource), applies(policy, a) == :always, not narrowed?(resource, a), do: a.name
        {policy, names, String.trim(why)}
      end
    else
      []
    end
  end

  defp idle_open_policies(resource) do
    for {_, [], why} <- open_policies(resource),
        do: "has a policy described as \"open: #{why}\" that opens no action — remove the description"
  end

  defp exposure_problem(resource) do
    if Samen.Scope.ApiKey.json_api_type(resource) != nil and not guarded?(resource) do
      "is served over JSON:API, but its first policy is not the API-key scope check, so a key's scopes do not bound it — " <>
        "declare it with `use Samen.Resource` and keep a domain-level `bypass` off it"
    end
  end

  defp guarded?(resource) do
    Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource) and Samen.ApiKeyScopeGuard.guarded?(resource)
  end

  @doc "Does a tenant policy always narrow `action` of `resource`?"
  @spec narrowed?(module(), struct()) :: boolean()
  def narrowed?(resource, action) do
    applying = Enum.filter(policies(resource), &(applies(&1, action) == :always))
    {bypasses, policies} = Enum.split_with(applying, & &1.bypass?)
    tenant = tenant_checks() ++ @system_checks

    Enum.any?(policies, &admits_only_tenant?(&1.policies, tenant)) and
      Enum.all?(bypasses, &admits_only_tenant?(&1.policies, tenant))
  end

  defp policies(resource) do
    case Ash.Resource.Info.domain(resource) do
      nil -> Ash.Policy.Info.policies(resource)
      domain -> Ash.Policy.Info.policies(domain, resource)
    end
  end

  # :always — the condition holds for every request of this action; :never — it cannot; :maybe — it depends on the request.
  defp applies(%{condition: condition}, action) do
    condition
    |> List.wrap()
    |> Enum.map(fn
      {Static, opts} -> if opts[:result], do: :always, else: :never
      {ActionType, opts} -> if action.type in List.wrap(opts[:type]), do: :always, else: :never
      {Action, opts} -> if action.name in List.wrap(opts[:action]), do: :always, else: :never
      _ -> :maybe
    end)
    |> Enum.reduce(:always, fn
      :never, _ -> :never
      _, :never -> :never
      :maybe, _ -> :maybe
      _, acc -> acc
    end)
  end

  # The checks of a policy run in order and the first that decides wins: the policy admits only through a tenant check when
  # no other check can authorize before a tenant check has refused.
  defp admits_only_tenant?([], _tenant), do: true

  defp admits_only_tenant?([check | rest], tenant) do
    tenant? = check.check_module in tenant

    case check.type do
      :forbid_unless when tenant? -> true
      :forbid_if when check.check_module == Static -> if check.check_opts[:result], do: true, else: admits_only_tenant?(rest, tenant)
      :authorize_if when tenant? -> admits_only_tenant?(rest, tenant)
      :authorize_if when check.check_module == Static -> if check.check_opts[:result], do: false, else: admits_only_tenant?(rest, tenant)
      type when type in [:authorize_if, :authorize_unless] -> false
      _ -> admits_only_tenant?(rest, tenant)
    end
  end

  defp reason?(why), do: is_binary(why) and String.trim(why) != ""

  defp bad_exception({resource, why}, found) do
    head = "config :ungoverned_resources names #{inspect(resource)}"

    cond do
      not Map.has_key?(found, resource) -> "#{head}, which is no resource of this app — remove the entry"
      not reason?(why) -> "#{head} without a reason — write why it is safe"
      true -> "#{head}, but it has no problem any more — remove the entry"
    end
  end
end
