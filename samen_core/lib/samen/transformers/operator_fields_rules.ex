defmodule Samen.Transformers.OperatorFieldsRules do
  @moduledoc false
  # Holds the writes of a resource to what its operator fields declare (`Samen.OperatorFields`).
  #
  # For a resource with a field that only the operator writes, this puts ahead of the policies the resource declares:
  #
  #     policy Samen.Policy.OperatorFieldRefused do
  #       forbid_if always()
  #     end
  #
  # The condition is true only for a write that sets such a field without the operator's authority, so the policy forbids that
  # write and applies to no other. It never authorizes. It comes before every policy of the resource, so a `bypass` cannot skip it.
  # A resource without `Ash.Policy.Authorizer` has nothing that tells the operator from anybody else, so it takes no such field.
  #
  # For a resource with a required field it adds `Samen.OperatorFields.Required` to every create and update.
  use Spark.Dsl.Transformer

  alias Samen.OperatorFields
  alias Spark.Dsl.Transformer

  @impl true
  def after?(other), do: other == Samen.Transformers.OperatorFields

  @impl true
  def transform(dsl_state) do
    with {:ok, dsl_state} <- writer(dsl_state, OperatorFields.operator_written(dsl_state)), do: required(dsl_state, OperatorFields.required(dsl_state))
  end

  defp writer(dsl_state, []), do: {:ok, dsl_state}

  defp writer(dsl_state, [name | _]) do
    if Ash.Policy.Authorizer in Transformer.get_persisted(dsl_state, :spark_extensions, []) do
      {:ok, forbid} = Transformer.build_entity(Ash.Policy.Authorizer, [:policies, :policy], :forbid_if, check: Ash.Policy.Check.Builtins.always())

      {:ok, policy} =
        Transformer.build_entity(Ash.Policy.Authorizer, [:policies], :policy,
          condition: {Samen.Policy.OperatorFieldRefused, []},
          description: "only the operator writes this field",
          policies: [forbid]
        )

      {:ok, Transformer.add_entity(dsl_state, [:policies], policy)}
    else
      {:error,
       Spark.Error.DslError.exception(
         module: Transformer.get_persisted(dsl_state, :module),
         path: [:attributes, name],
         message:
           "only the operator writes this field, and this resource has no policies to hold anybody to that. Use " <>
             "`authorizers: [Ash.Policy.Authorizer]`, or declare the field `written_by: :tenant`."
       )}
    end
  end

  defp required(dsl_state, []), do: {:ok, dsl_state}

  defp required(dsl_state, _names) do
    {:ok, change} = Ash.Resource.Builder.build_change(OperatorFields.Required, on: [:create, :update])
    {:ok, Transformer.add_entity(dsl_state, [:changes], change)}
  end
end
