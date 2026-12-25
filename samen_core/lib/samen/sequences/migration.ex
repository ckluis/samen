defmodule Samen.Sequences.Migration do
  @moduledoc """
  What the Outreach resources gain after an app has mounted them. The tables belong to the app and carry its prefixes, so the names are
  derived from the resources; the app adds one migration that calls the function.

      defmodule MyApp.Repo.Migrations.SequenceEmailClaim do
        use Samen.Migration

        def up, do: Samen.Sequences.Migration.add_claim(__MODULE__, MyApp.Outreach)
        def down, do: Samen.Sequences.Migration.remove_claim(MyApp.Outreach)
      end
  """

  import Ecto.Migration

  alias Samen.Sequences.Mount

  @added [:reason, :taken_at]

  @doc """
  Add the two columns that say when a worker took an email and why one did not go, both empty, an index, and the catalog rows. `caller` is the
  migration, `domain` the module that says `use Samen.Scopes.Outreach`. No stored row is changed, and a release that does not know the
  columns runs on.
  """
  @spec add_claim(module(), module()) :: :ok
  def add_claim(caller, domain) do
    {:ok, %{step_send: step_send}} = Mount.fetch(domain)

    alter table(table_of(step_send)) do
      add(column(step_send, :reason), :text)
      add(column(step_send, :taken_at), :utc_datetime)
    end

    create(taken_index(step_send))
    Samen.Migration.__catalog_sync__(caller, [step_send], only: @added)
    :ok
  end

  @doc "Remove what `add_claim/2` added."
  @spec remove_claim(module()) :: :ok
  def remove_claim(domain) do
    {:ok, %{step_send: step_send}} = Mount.fetch(domain)
    Samen.Migration.__catalog_sync_down__([step_send], only: @added)
    drop(taken_index(step_send))
    alter(table(table_of(step_send)), do: for(name <- @added, do: remove(column(step_send, name))))
    :ok
  end

  # The last emails of an organization, which decide whether the next ones wait for the provider.
  defp taken_index(step_send),
    do: index(table_of(step_send), [column(step_send, :org_id), column(step_send, :taken_at)], name: "#{table_of(step_send)}_taken_index")

  defp table_of(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source
end
