defmodule Samen.Transformers.EventSource do
  @moduledoc false
  # Adds `Samen.Automation.EventCapture` to a resource the app lists in `event_resources` (`Samen.Automation.EventSources`), for
  # creations, changes and deletions. A resource that names the change itself keeps its own.
  #
  # A transformer rather than a `changes` block in the base macro, so it composes with a resource that has such a block.
  use Spark.Dsl.Transformer

  alias Samen.Automation.EventCapture
  alias Spark.Dsl.Transformer

  @impl true
  def transform(dsl_state) do
    if Samen.Info.sends_events?(dsl_state) and not captures?(dsl_state) do
      {:ok, change} = Ash.Resource.Builder.build_change(EventCapture, on: [:create, :update, :destroy])
      {:ok, Transformer.add_entity(dsl_state, [:changes], change)}
    else
      {:ok, dsl_state}
    end
  end

  @doc false
  def captures?(dsl_state), do: dsl_state |> Ash.Resource.Info.changes() |> Enum.any?(&match?(%{change: {EventCapture, _opts}}, &1))
end

defmodule Samen.Transformers.EventSourceOrg do
  @moduledoc false
  # A write of a resource that sends events gives the row back with its organisation, which is not in a default read. The event
  # belongs to that organisation, and after a deletion there is no row left to ask.
  #
  # The other fields each action gives back stay what they are: all that a default read has, or the action's own list.
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  # once the attributes and the actions are all there
  @impl true
  def after?(other),
    do:
      other in [
        Ash.Resource.Transformers.DefaultAccept,
        Ash.Resource.Transformers.SetPrimaryActions,
        Samen.Transformers.ArchivableAttribute,
        Samen.Transformers.EventSource,
        Samen.Transformers.MaterializePii,
        Samen.Transformers.OperatorFields
      ]

  @impl true
  def transform(dsl_state) do
    if Samen.Transformers.EventSource.captures?(dsl_state) and Ash.Resource.Info.attribute(dsl_state, :org_id) do
      default = for attribute <- Ash.Resource.Info.attributes(dsl_state), attribute.select_by_default? || attribute.primary_key?, do: attribute.name
      actions = for action <- Ash.Resource.Info.actions(dsl_state), action.type in [:update, :destroy], do: action

      {:ok,
       Enum.reduce(actions, dsl_state, fn action, dsl_state ->
         Transformer.replace_entity(
           dsl_state,
           [:actions],
           %{action | action_select: Enum.uniq([:org_id | action.action_select || default])},
           &(&1.name == action.name and &1.type == action.type)
         )
       end)}
    else
      {:ok, dsl_state}
    end
  end
end
