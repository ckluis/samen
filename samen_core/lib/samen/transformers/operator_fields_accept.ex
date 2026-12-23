defmodule Samen.Transformers.OperatorFieldsAccept do
  @moduledoc """
  The primary create and update of a resource accept its operator fields (`Samen.OperatorFields`). The fields are not public, so
  `accept: :*` does not name them. An action that accepts nothing keeps accepting nothing.

  It runs after Ash has expanded each action's `accept`.
  """
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def after?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def after?(Ash.Resource.Transformers.DefaultAccept), do: true
  def after?(_), do: false

  @impl true
  def transform(dsl_state) do
    names = Enum.map(Samen.Info.operator_fields(dsl_state), & &1.name)

    actions =
      for %{type: type, primary?: true, accept: [_ | _]} = action <- Transformer.get_entities(dsl_state, [:actions]), type in [:create, :update], do: action

    {:ok,
     Enum.reduce(actions, dsl_state, fn action, dsl_state ->
       Transformer.replace_entity(dsl_state, [:actions], %{action | accept: action.accept ++ names}, &(&1.name == action.name and &1.type == action.type))
     end)}
  end
end
