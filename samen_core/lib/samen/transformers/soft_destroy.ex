defmodule Samen.Transformers.SoftDestroy do
  @moduledoc false
  # Every soft destroy of an archivable resource does what `:archive` does (ADR-040 §5.2).
  #
  # ash_archival turns each destroy action of an archivable resource into a soft one: it stamps `archived_at` and keeps the row. This
  # transformer gives those actions the other half of `:archive` as well: the change `Samen.Archival.Archive` (the `record_archived`
  # audit event, and the original instant on a second call) and the `:archived` signal of `archival_signals:`, which takes the parts of a
  # composition along (ADR-040 §5.4). So `Ash.destroy(ticket)` and `Samen.Archival.archive(ticket)` have the same result.
  #
  # An action the resource's `archive` section excludes stays as it is: `:destroy_permanently` deletes the row. So does an action that
  # already carries `Samen.Archival.Archive`.
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def before?(AshArchival.Resource.Transformers.SetupArchival), do: true
  def before?(_), do: false

  @impl true
  # the default actions exist and the `emit`s of `:archive` are changes
  def after?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def after?(_), do: false

  @impl true
  def transform(dsl) do
    destroys = dsl |> Transformer.get_entities([:actions]) |> Enum.filter(&(&1.type == :destroy))
    archive = Enum.find(destroys, &(&1.name == :archive))

    if Transformer.get_option(dsl, [:samen], :archivable, false) && archive do
      excluded = Transformer.get_option(dsl, [:archive], :exclude_destroy_actions, [])

      destroys
      |> Enum.reject(&(&1.name in excluded or archives?(&1)))
      |> Enum.reduce(dsl, fn action, dsl ->
        same = %{action | changes: action.changes ++ archive.changes, emits: action.emits ++ archive.emits, require_atomic?: false}
        Transformer.replace_entity(dsl, [:actions], same, &(&1.name == action.name))
      end)
      |> then(&{:ok, &1})
    else
      {:ok, dsl}
    end
  end

  defp archives?(action), do: Enum.any?(action.changes, &match?(%{change: {Samen.Archival.Archive, _}}, &1))
end
