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

  @run [
    current_step: :text,
    step_seq: {:integer, null: false, default: 0},
    wake_at: :utc_datetime,
    lease_until: :utc_datetime,
    held_at: :utc_datetime,
    chain: {{:array, :text}, default: []},
    started_by: :uuid,
    assignee_id: :uuid,
    assignee_role: :text,
    wait_resource: :text,
    wait_record_id: :uuid,
    wait_event: :text,
    open_key: :text,
    parked_state: :text
  ]

  @doc """
  Add what a run that moves through steps needs (ADR-061 §6): the columns of the run, all empty or with a default; the
  table of its moves, whose rows the database does not let anybody change; the indexes; and the catalog rows. `caller` is
  the migration.

      def up, do: Samen.Automation.Migration.add_run_states(__MODULE__, MyApp.Automation.Run, MyApp.Automation.Transition)
      def down, do: Samen.Automation.Migration.remove_run_states(MyApp.Automation.Run, MyApp.Automation.Transition)
  """
  @spec add_run_states(module(), module(), module()) :: :ok
  def add_run_states(caller, run, transition) do
    runs = table_of(run)

    alter table(runs) do
      for {name, type} <- @run do
        {type, opts} = if is_tuple(type) and is_list(elem(type, 1)), do: type, else: {type, []}
        add(column(run, name), type, opts)
      end
    end

    # One open run for each key; the runs without a key are not in the index.
    create(unique_index(runs, [column(run, :open_key)], name: "#{runs}_unique_open_key_index", where: present(run, :open_key)))
    # The runs a scan or an event looks for. Each index holds the waiting or leased runs only.
    create(index(runs, [column(run, :wake_at)], name: "#{runs}_wake_at_index", where: present(run, :wake_at)))
    create(index(runs, [column(run, :lease_until)], name: "#{runs}_lease_until_index", where: present(run, :lease_until)))

    create(
      index(runs, [column(run, :org_id), column(run, :wait_record_id)], name: "#{runs}_wait_record_index", where: present(run, :wait_record_id))
    )

    create_transitions(transition)

    Samen.Migration.__catalog_sync__(caller, [run], only: Keyword.keys(@run))
    Samen.Migration.__catalog_sync__(caller, [transition], only: names(transition) -- [:note])
    Samen.Migration.__org_keyset_indexes__(:up, caller, [transition], [])
    :ok
  end

  @doc "Remove what `add_run_states/3` added. The history of the runs goes with it."
  @spec remove_run_states(module(), module()) :: :ok
  def remove_run_states(run, transition) do
    Samen.Migration.__catalog_sync_down__([transition], [])
    Samen.Migration.__catalog_sync_down__([run], only: Keyword.keys(@run))

    moves = table_of(transition)
    drop(table(moves))
    execute("DROP FUNCTION #{moves}_refuse_update()")

    # Dropping a column drops its indexes.
    alter table(table_of(run)) do
      for {name, _type} <- @run, do: remove(column(run, name))
    end

    :ok
  end

  @doc """
  Add the note of a person's decision to the history of the runs: one empty column that holds a vault token, and its catalog row.

      def up, do: Samen.Automation.Migration.add_decision_note(__MODULE__, MyApp.Automation.Transition)
      def down, do: Samen.Automation.Migration.remove_decision_note(MyApp.Automation.Transition)
  """
  @spec add_decision_note(module(), module()) :: :ok
  def add_decision_note(caller, transition) do
    alter(table(table_of(transition)), do: add(column(transition, :note), :text))
    Samen.Migration.__catalog_sync__(caller, [transition], only: [:note])
  end

  @doc "Remove what `add_decision_note/2` added, and the notes with it."
  @spec remove_decision_note(module()) :: :ok
  def remove_decision_note(transition) do
    Samen.Migration.__catalog_sync_down__([transition], only: [:note])
    alter(table(table_of(transition)), do: remove(column(transition, :note)))
    :ok
  end

  defp create_transitions(transition) do
    moves = table_of(transition)

    create table(moves, primary_key: false) do
      add(column(transition, :run_id), :uuid, null: false)
      add(column(transition, :seq), :integer, null: false)
      add(column(transition, :from_state), :text, null: false)
      add(column(transition, :to_state), :text, null: false)
      add(column(transition, :from_step), :text)
      add(column(transition, :to_step), :text)
      add(column(transition, :outcome), :text, null: false)
      add(column(transition, :cause), :text, null: false)
      add(column(transition, :actor_id), :uuid)
      add(column(transition, :id), :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(column(transition, :org_id), :uuid, null: false)
      add(column(transition, :inserted_at), :utc_datetime, null: false)
      add(column(transition, :updated_at), :utc_datetime, null: false)
    end

    create(unique_index(moves, [column(transition, :run_id), column(transition, :seq)], name: "#{moves}_unique_run_seq_index"))

    execute("""
    CREATE FUNCTION #{moves}_refuse_update() RETURNS TRIGGER LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION '#{moves} is append-only: a move of a run is never changed';
    END;
    $$
    """)

    execute("CREATE TRIGGER #{moves}_append_only BEFORE UPDATE ON #{moves} FOR EACH ROW EXECUTE FUNCTION #{moves}_refuse_update()")
  end

  defp names(resource), do: resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
  defp table_of(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp present(resource, name), do: "#{column(resource, name)} IS NOT NULL"

  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source
end
