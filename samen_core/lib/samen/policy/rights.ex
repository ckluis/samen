defmodule Samen.Policy.Rights do
  @moduledoc """
  The lowest role that may run each action of a resource, read from its compiled policies. A list a person can check, and a test can hold.

  The answer is a floor, not a promise: a check on something other than the role (the organization, the owner, the row) counts as
  passed, so an actor of the role may still be refused. An actor is a signed-in person: the framework's own ways in (a signal of
  another resource, an AshOban job, the operator console) count as closed.

    * `:any`: also an actor without a role;
    * `:viewer`, `:member`, `:admin`, `:owner`: that role and every higher one;
    * `:nobody`: no actor, so only the framework's own code (`authorize?: false`).
  """

  alias Samen.Scope.Role

  @type floor :: :any | :viewer | :member | :admin | :owner | :nobody

  @roles [{:any, nil}, {:viewer, :viewer}, {:member, :member}, {:admin, :admin}, {:owner, :owner}]

  # What no signed-in person of a tenant has.
  @framework_only [
    Samen.Policy.ApiKeyScopeRefused,
    Samen.Policy.OperatorFieldRefused,
    Samen.Policy.OperatorConsoleWrite,
    Samen.Policy.SuiteOff,
    Samen.Policy.AggregateActorOnly,
    AshOban.Checks.AshObanInteraction,
    Ash.Policy.Check.SignalIn
  ]

  @doc "Every action of `resource` as `{name, type, floor}`, by name."
  @spec table(module()) :: [{atom(), atom(), floor()}]
  def table(resource), do: for(action <- Enum.sort_by(Ash.Resource.Info.actions(resource), & &1.name), do: {action.name, action.type, floor(resource, action)})

  @doc """
  What `table/1` says as text, one block per resource and keyed by its name: a line per role with the actions it is the lowest for, and
  a line per state field with the actions that may take it (`Samen.Info.owned_fields/1`). An app mounts a blueprint under a name of its
  own, so the key is the last part of the module (`Page`, `Page.Version`); a resource of the kernel keeps its whole name, and a table of
  the operator plane is one of the fleet's (`Fleet.App`): a line of its own says that no person of an organization reaches it.
  """
  @spec blocks([module()]) :: [{String.t(), String.t()}]
  def blocks(resources), do: for(resource <- resources, do: {key(resource), block(resource)}) |> Enum.uniq() |> Enum.sort()

  @doc "The list of the framework's own resources that ships with samen_core (`priv/suite_rights.txt`), as `blocks/1` gives it."
  @spec listed() :: [{String.t(), String.t()}]
  def listed do
    [_head | blocks] = :samen_core |> :code.priv_dir() |> Path.join("suite_rights.txt") |> File.read!() |> String.split(~r/^== /m)
    for block <- blocks, [key, text] = String.split(block, "\n", parts: 2), do: {key, String.trim_trailing(text)}
  end

  @doc "The resources of the framework among the modules of `apps`, the tables of the operator plane included."
  @spec mounted([atom()]) :: [module()]
  def mounted(apps) do
    for app <- apps, module <- modules(app), Spark.Dsl.is?(module, Ash.Resource), Samen.Info.framework?(module) or Samen.Info.operator_plane?(module), do: module
  end

  defp modules(app) do
    case :application.get_key(app, :modules) do
      {:ok, modules} -> Enum.filter(modules, &Code.ensure_loaded?/1)
      :undefined -> []
    end
  end

  defp block(resource) do
    if Samen.Info.operator_plane?(resource), do: operator_block(resource), else: suite_block(resource)
  end

  # whatever a policy of such a table says further on, no person of an organization passes the first one
  defp operator_block(resource) do
    if Enum.all?(table(resource), &(elem(&1, 2) == :nobody)),
      do: "  operator plane only: #{Enum.map_join(table(resource), " ", &elem(&1, 0))}",
      else: suite_block(resource)
  end

  defp suite_block(resource) do
    by = Enum.group_by(table(resource), &elem(&1, 2), &elem(&1, 0))
    roles = for floor <- [:any, :viewer, :member, :admin, :owner, :nobody], names = by[floor], do: "  #{floor}: #{Enum.join(names, " ")}"
    owned = for {field, owners} <- Samen.Info.owned_fields(resource), do: "  #{field} by: #{if owners == [], do: "the framework", else: Enum.join(owners, " ")}"
    Enum.join(roles ++ owned, "\n")
  end

  defp key(resource) do
    if Samen.Info.operator_plane?(resource), do: "Fleet." <> last(resource), else: suite_key(resource)
  end

  defp last(resource), do: resource |> Module.split() |> List.last()

  defp suite_key(resource) do
    case resource |> Module.split() |> Enum.reverse() do
      ["Version", source | _] -> source <> ".Version"
      [name | _] = parts -> if List.last(parts) == "Samen" and Enum.at(parts, -2) != "WebTest", do: inspect(resource), else: name
    end
  end

  @doc "The lowest role that may run `action` of `resource`."
  @spec floor(module(), Ash.Resource.Actions.action()) :: floor()
  def floor(resource, action) do
    policies = Ash.Policy.Info.policies(Ash.Resource.Info.domain(resource), resource)
    Enum.find_value(@roles, :nobody, fn {floor, role} -> if allowed?(policies, resource, action, role), do: floor end)
  end

  # Ash's reading of a policy list: a bypass that authorizes ends it; every other policy that applies has to authorize; with none, no.
  defp allowed?(policies, resource, action, role) do
    policies
    |> Enum.filter(fn policy -> policy.condition |> List.wrap() |> Enum.all?(&true?(&1, resource, action, role)) end)
    |> Enum.reduce_while(:none, fn policy, acc ->
      case {authorizes?(policy, resource, action, role), policy.bypass?} do
        {true, true} -> {:halt, acc != false}
        {false, true} -> {:cont, acc}
        {result, _policy} -> {:cont, acc != false and result}
      end
    end)
    |> Kernel.==(true)
  end

  defp authorizes?(policy, resource, action, role) do
    Enum.reduce_while(policy.policies, false, fn check, _acc ->
      true? = true?({check.check_module, check.check_opts}, resource, action, role)

      case {check.type, true?} do
        {:authorize_if, true} -> {:halt, true}
        {:authorize_unless, false} -> {:halt, true}
        {:forbid_if, true} -> {:halt, false}
        {:forbid_unless, false} -> {:halt, false}
        _undecided -> {:cont, false}
      end
    end)
  end

  defp true?({module, _opts}, _resource, _action, _role) when module in @framework_only, do: false
  defp true?({Ash.Policy.Check.Static, opts}, _resource, _action, _role), do: opts[:result]
  defp true?({Ash.Policy.Check.Action, opts}, _resource, action, _role), do: action.name in List.wrap(opts[:action])
  defp true?({Ash.Policy.Check.ActionType, opts}, _resource, action, _role), do: action.type in List.wrap(opts[:type])
  defp true?({Samen.Policy.RoleAtLeast, opts}, _resource, _action, role), do: Role.at_least?(role, opts[:role])

  defp true?({Ash.Policy.Check.ActorAttributeEquals, opts}, _resource, _action, role) when is_list(opts),
    do: if(opts[:attribute] == :role, do: opts[:value] == role, else: true)

  defp true?({Samen.Policy.BelowWriteFloor, opts}, resource, action, role) do
    {:ok, result} = Samen.Policy.BelowWriteFloor.match?(%{role: role}, %{resource: resource, action: action}, opts)
    result
  end

  defp true?({Samen.Policy.BelowReadFloor, opts}, resource, action, role) do
    {:ok, result} = Samen.Policy.BelowReadFloor.match?(%{role: role}, %{resource: resource, action: action}, opts)
    result
  end

  defp true?({_module, _opts}, _resource, _action, _role), do: true
end
