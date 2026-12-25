defmodule Samen.Transformers.OperatorFieldsAccept do
  @moduledoc false
  # The primary create and update of a resource accept its operator fields (`Samen.OperatorFields`). A field that is not public is not
  # in `accept: :*`. An action that accepts nothing keeps accepting nothing.
  #
  # It runs after Ash has expanded each action's `accept`.
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  # which itself runs after the primary actions are set
  def after?(other), do: other == Ash.Resource.Transformers.DefaultAccept

  @impl true
  def transform(dsl_state) do
    names = Enum.map(Samen.Info.operator_fields(dsl_state), & &1.name)

    actions =
      for %{type: type, primary?: true, accept: [_ | _]} = action <- Transformer.get_entities(dsl_state, [:actions]), type in [:create, :update], do: action

    {:ok,
     Enum.reduce(actions, dsl_state, fn action, dsl_state ->
       Transformer.replace_entity(dsl_state, [:actions], %{action | accept: Enum.uniq(action.accept ++ names)}, &(&1.name == action.name and &1.type == action.type))
     end)}
  end
end
