defmodule Samen.Automation.Migration do
  @moduledoc """
  The columns the automation resources gain after an app has mounted them. The tables belong to the app and carry its
  prefixes, so the names are derived from the resource; the app adds one migration that calls the function.

      defmodule MyApp.Repo.Migrations.AutomationWorkflowSteps do
        use Samen.Migration

        def up, do: Samen.Automation.Migration.add_steps(__MODULE__, MyApp.Automation.Workflow)
        def down, do: Samen.Automation.Migration.remove_steps(MyApp.Automation.Workflow)
      end
  """

  import Ecto.Migration

  @steps [:steps, :steps_from_digest]

  @doc "Add the workflow's `steps` and `steps_from_digest` columns (both empty) and their catalog rows. `caller` is the migration."
  @spec add_steps(module(), module()) :: :ok
  def add_steps(caller, workflow) do
    alter table(AshPostgres.DataLayer.Info.table(workflow)) do
      add(column(workflow, :steps), :map)
      add(column(workflow, :steps_from_digest), :text)
    end

    Samen.Migration.__catalog_sync__(caller, [workflow], only: @steps)
  end

  @doc "Remove what `add_steps/2` added."
  @spec remove_steps(module()) :: :ok
  def remove_steps(workflow) do
    Samen.Migration.__catalog_sync_down__([workflow], only: @steps)

    alter table(AshPostgres.DataLayer.Info.table(workflow)) do
      for name <- @steps, do: remove(column(workflow, name))
    end

    :ok
  end

  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source
end
