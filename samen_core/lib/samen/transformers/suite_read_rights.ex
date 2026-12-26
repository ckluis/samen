defmodule Samen.Transformers.SuiteReadRights do
  @moduledoc false
  # Who may read a resource the framework declares, by construction, next to who may write it (`Samen.Transformers.SuiteWriteRights`).
  # An app's own resource keeps its own policies.
  #
  # A read or a generic action of a resource marked `framework: true` needs at least the viewer role, a reveal action at least the
  # member role next to its grant. One policy, placed ahead of those the resource declares:
  #
  #     policy {Samen.Policy.BelowReadFloor, role: :viewer, reveals: [...], open: [...]} do
  #       forbid_if always()
  #     end
  #
  # A resource that holds what people wrote to each other, or what an agent did, asks for more; one that answers without a role says
  # why:
  #
  #     samen do
  #       read_role(:member)
  #       open_reads(read_public: "the public help pages have no actor")
  #     end
  #
  # A resource marked `operator_plane: true` (the fleet's tables) belongs to no organization: `Samen.Policy.OutsideOperatorPlane`
  # refuses every person of one, for every action. Neither policy authorizes: the resource's own policies still decide.
  #
  # `Samen.Policy.Rights` reads the result back.
  use Spark.Dsl.Transformer

  alias Samen.Info
  alias Spark.Dsl.Transformer

  @impl true
  # the reveal markers and the actions are complete once Ash has filled its defaults
  def after?(other), do: other in [Ash.Resource.Transformers.DefaultAccept, Samen.Transformers.SuiteWriteRights]

  @impl true
  # the policy of the API key's scopes stays the first of the list
  def before?(other), do: other == Samen.Transformers.ApiKeyScopePolicy

  @impl true
  def transform(dsl_state) do
    framework? = Transformer.get_option(dsl_state, [:samen], :framework, false) == true

    cond do
      framework? and Info.operator_plane?(dsl_state) ->
        refuse!(dsl_state, [:samen, :operator_plane], "a table of the operator plane is not a suite resource: `framework: true` and `operator_plane: true` exclude each other")

      Info.operator_plane?(dsl_state) ->
        need_policies!(dsl_state)
        {:ok, forbid(dsl_state, Samen.Policy.OutsideOperatorPlane, "the operator plane only")}

      framework? ->
        check!(dsl_state)
        {:ok, forbid(dsl_state, {Samen.Policy.BelowReadFloor, asks(dsl_state)}, "a read needs at least the #{Info.read_role(dsl_state)} role, a reveal the member role")}

      true ->
        {:ok, dsl_state}
    end
  end

  defp asks(dsl_state), do: [role: Info.read_role(dsl_state), reveals: reveals(dsl_state), open: Keyword.keys(Info.open_reads(dsl_state))]

  defp reveals(dsl_state), do: for(%Samen.Pii.RevealAction{name: name} <- Transformer.get_entities(dsl_state, [:pii]), do: name)

  defp forbid(dsl_state, condition, description) do
    {:ok, forbid} = Transformer.build_entity(Ash.Policy.Authorizer, [:policies, :policy], :forbid_if, check: Ash.Policy.Check.Builtins.always())
    {:ok, policy} = Transformer.build_entity(Ash.Policy.Authorizer, [:policies], :policy, condition: condition, description: description, policies: [forbid])
    Transformer.add_entity(dsl_state, [:policies], policy)
  end

  # a word that names nothing would leave the rule it stands for unsaid
  defp check!(dsl_state) do
    names = for %{type: type, name: name} <- Transformer.get_entities(dsl_state, [:actions]), type in [:read, :action], do: name

    for {name, reason} <- Info.open_reads(dsl_state), name not in names or not is_binary(reason) or String.trim(reason) == "" do
      refuse!(dsl_state, [:samen, :open_reads], "`open_reads` names a read or a generic action of the resource and says why it answers without a role; got #{inspect({name, reason})}")
    end
  end

  defp need_policies!(dsl_state) do
    unless Ash.Policy.Authorizer in Transformer.get_persisted(dsl_state, :spark_extensions, []) do
      refuse!(dsl_state, [:policies], "a table of the operator plane uses `authorizers: [Ash.Policy.Authorizer]`: who may reach it is a policy")
    end
  end

  defp refuse!(dsl_state, path, message) do
    raise Spark.Error.DslError, module: Transformer.get_persisted(dsl_state, :module), path: path, message: message
  end
end
