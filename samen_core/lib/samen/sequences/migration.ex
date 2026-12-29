defmodule Samen.Sequences.Migration do
  @moduledoc """
  What the Outreach resources gain after an app has mounted them. The tables belong to the app and carry its prefixes, so the names are
  derived from the resources; the app adds one migration that calls the function.

      defmodule MyApp.Repo.Migrations.SequenceEmailClaim do
        use Samen.Migration

        def up, do: Samen.Sequences.Migration.add_claim(__MODULE__, MyApp.Outreach)
        def down, do: Samen.Sequences.Migration.remove_claim(MyApp.Outreach)
      end

  A second one, `add_runs/2` and `remove_runs/1`, is written in the same way.
  """

  import Ecto.Migration

  alias Samen.Schema.{EarlierEngines, OpenWork}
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

  @of_a_run [:run_id, :visit, :person_id]

  @doc """
  What an email of a workflow run needs (ADR-061 §9): the run, the move that led to its step and the person on the row, which then has no
  enrollment; one email for each such move, held by an index; and the workflow a sequence has become. All empty. No stored row is changed,
  and a release that does not know the columns runs on.
  """
  @spec add_runs(module(), module()) :: :ok
  def add_runs(caller, domain) do
    {:ok, %{step_send: step_send, sequence: sequence}} = Mount.fetch(domain)

    alter table(table_of(step_send)) do
      add(column(step_send, :run_id), :uuid)
      add(column(step_send, :visit), :integer)
      add(column(step_send, :person_id), :uuid)
      modify(column(step_send, :enrollment_id), :uuid, null: true, from: {:uuid, null: false})
    end

    alter(table(table_of(sequence)), do: add(column(sequence, :workflow_id), :uuid))
    create(run_index(step_send))
    create(workflow_index(sequence))
    Samen.Migration.__catalog_sync__(caller, [step_send], only: @of_a_run)
    Samen.Migration.__catalog_sync__(caller, [sequence], only: [:workflow_id])
    :ok
  end

  @doc """
  Remove what `add_runs/2` added. The database refuses it while an email of a run is stored: such a row has no enrollment. A release that
  does not know the columns needs no removal.
  """
  @spec remove_runs(module()) :: :ok
  def remove_runs(domain) do
    {:ok, %{step_send: step_send, sequence: sequence}} = Mount.fetch(domain)
    Samen.Migration.__catalog_sync_down__([sequence], only: [:workflow_id])
    Samen.Migration.__catalog_sync_down__([step_send], only: @of_a_run)
    drop(workflow_index(sequence))
    drop(run_index(step_send))
    alter(table(table_of(sequence)), do: remove(column(sequence, :workflow_id)))

    alter table(table_of(step_send)) do
      for name <- @of_a_run, do: remove(column(step_send, name))
      modify(column(step_send, :enrollment_id), :uuid, null: false, from: {:uuid, null: true})
    end

    :ok
  end

  @doc """
  Raise `Samen.Schema.OpenWork` while the tables of `domain` hold work that only release 0.9.0 can finish: an open enrollment, or a sequence
  whose emails no workflow sends. It changes nothing. An app that lists the framework's domain has this from `Samen.Schema` and does not call it.

      def up, do: Samen.Sequences.Migration.finish_sequences(repo(), MyApp.Outreach)
  """
  @spec finish_sequences(module(), module()) :: :ok
  def finish_sequences(repo, domain) do
    flush()
    {:ok, mount} = Mount.fetch(domain)

    case EarlierEngines.work(repo, :outreach, Map.new([:sequence, :enrollment], &{&1, prefix(mount[&1])})) do
      [] -> :ok
      open -> raise OpenWork, work: open
    end
  end

  defp prefix(resource), do: resource |> column(:id) |> to_string() |> String.replace_suffix("_id", "")

  defp run_index(step_send),
    do: unique_index(table_of(step_send), [column(step_send, :run_id), column(step_send, :visit)], name: "#{table_of(step_send)}_run_index")

  defp workflow_index(sequence), do: unique_index(table_of(sequence), [column(sequence, :workflow_id)], name: "#{table_of(sequence)}_workflow_index")

  # The last emails of an organization, which decide whether the next ones wait for the provider.
  defp taken_index(step_send),
    do: index(table_of(step_send), [column(step_send, :org_id), column(step_send, :taken_at)], name: "#{table_of(step_send)}_taken_index")

  defp table_of(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source
end
