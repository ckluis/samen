defmodule Samen.Automation.Migration do
  @moduledoc """
  The tables of the automation resources, and the columns they gain after an app has mounted them. The tables belong to the app and
  carry its prefixes, so the names are derived from the resource; the app adds one migration that calls the function.

  An app that mounts Automation itself now needs one: `create_all/2`, which lays every table as it is today. An app that lists the framework's
  domain has the tables from `Samen.Schema` (`mix samen.gen.scope --workflows` writes that). An app that mounted it earlier has the tables and adds what is new.

      defmodule MyApp.Repo.Migrations.AutomationWorkflowSteps do
        use Samen.Migration

        def up, do: Samen.Automation.Migration.add_steps(__MODULE__, MyApp.Automation.Workflow)
        def down, do: Samen.Automation.Migration.remove_steps(MyApp.Automation.Workflow)
      end

  A migration of an app that came through 0.9.0 still adds the columns that release read, and `finish_steps/2` removes them.

  Such a migration stays as it is when the app moves Automation into the framework's suite (ADR-058): the names of its own modules mean
  the suite's resources from then on.
  """

  import Ecto.Migration

  alias Samen.Schema.{EarlierEngines, OpenWork}
  alias Samen.Suite.Names

  @steps [:steps]
  @resources [:Workflow, :Reminder, :Escalation, :Run, :Transition]

  # The columns of a run that moves through steps.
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
    open_key: :text
  ]

  # The empty list as a column's default.
  @json_list {:fragment, "'[]'::jsonb"}

  @doc """
  Create the five tables of the Automation scope mounted as `namespace`, with their indexes and catalog rows, as they are today.
  `caller` is the migration.

      def up, do: Samen.Automation.Migration.create_all(__MODULE__, MyApp.Automation)
      def down, do: Samen.Automation.Migration.drop_all(MyApp.Automation)
  """
  @spec create_all(module(), module()) :: :ok
  def create_all(caller, namespace) do
    [workflow, reminder, escalation, run, transition] = all = resources(namespace)

    create_table(workflow,
      name: {:text, null: false},
      status: {:text, default: "draft"},
      trigger_kind: {:text, default: "resource_event"},
      resource_key: :text,
      event: :text,
      schedule_cron: :text,
      schedule_time_zone: :text,
      next_fire_at: :utc_datetime,
      conditions: {:map, default: @json_list},
      owner_id: :uuid,
      disabled_by_operator_at: :utc_datetime,
      disabled_reason: :text,
      webhook_secret: :text
    )

    create_table(reminder,
      recipient_id: {:uuid, null: false},
      subject_ref: {:text, null: false},
      remind_at: {:utc_datetime, null: false},
      note: :text,
      source: {:text, default: "user"},
      state: {:text, null: false, default: "scheduled"},
      sent_at: :utc_datetime
    )

    create_table(escalation,
      kind: {:text, null: false},
      dedupe_key: {:text, null: false},
      subject_ref: {:text, null: false},
      deadline_at: {:utc_datetime, null: false},
      chain: {:map, default: @json_list},
      current_step: {:integer, default: 0},
      next_action_at: :utc_datetime,
      resolved_at: :utc_datetime,
      state: {:text, null: false, default: "open"}
    )

    create_table(run,
      workflow_id: {:uuid, null: false},
      dispatch_key: {:text, null: false},
      trigger_kind: :text,
      subject_ref: :text,
      depth: {:integer, default: 0},
      outcome: {:map, default: @json_list},
      started_at: :utc_datetime,
      finished_at: :utc_datetime,
      duration_ms: :integer,
      error_kind: :text,
      state: {:text, null: false, default: "queued"},
      definition: :map,
      definition_digest: :text
    )

    for resource <- [workflow, reminder, escalation], do: index_on(resource, [:org_id], "org_idx")
    # What the scans look for: the reminders and escalations that are due.
    index_on(reminder, [:state, :remind_at], "due_scan_idx")
    index_on(escalation, [:state, :next_action_at], "due_scan_idx")
    # One open escalation for each kind and key of an organisation, and one run for each dispatch.
    index_on(escalation, [:org_id, :kind, :dedupe_key], "active_dedupe_idx", unique: true, where: "#{column(escalation, :state)} IN ('open', 'escalating')")
    index_on(run, [:dispatch_key], "dispatch_key_idx", unique: true)
    index_on(run, [:org_id, :workflow_id], "org_workflow_idx")

    Samen.Migration.__catalog_sync__(caller, [reminder, escalation], [])
    Samen.Migration.__catalog_sync__(caller, [workflow], only: names(workflow) -- @steps)
    Samen.Migration.__catalog_sync__(caller, [run], only: names(run) -- Keyword.keys(@run))

    alter(table(table_of(workflow)), do: add(column(workflow, :steps), :map))
    Samen.Migration.__catalog_sync__(caller, [workflow], only: @steps)
    run_states(caller, run, transition)
    add_decision_note(caller, transition)
    Samen.Migration.__org_keyset_indexes__(:up, caller, all -- [transition], [])
    :ok
  end

  @doc "Remove what `create_all/2` created, with every workflow, run, reminder and escalation in it."
  @spec drop_all(module()) :: :ok
  def drop_all(namespace) do
    [_, _, _, _, transition] = all = resources(namespace)
    Samen.Migration.__catalog_sync_down__(all, [])
    for resource <- all, do: drop(table(table_of(resource)))
    execute("DROP FUNCTION #{table_of(transition)}_refuse_update()")
    :ok
  end

  @doc """
  Add the workflow's `steps` column, empty, with its catalog row, and `steps_from_digest`, which `finish_steps/2` removes. `caller` is the
  migration.
  """
  @spec add_steps(module(), module()) :: :ok
  def add_steps(caller, workflow) do
    workflow = Names.current(workflow)
    alter table(AshPostgres.DataLayer.Info.table(workflow)) do
      add(column(workflow, :steps), :map)
      add(earlier(workflow, "steps_from_digest"), :text)
    end

    Samen.Migration.__catalog_sync__(caller, [workflow], only: @steps)
  end

  @doc "Remove what `add_steps/2` added."
  @spec remove_steps(module()) :: :ok
  def remove_steps(workflow) do
    workflow = Names.current(workflow)
    Samen.Migration.__catalog_sync_down__([workflow], only: @steps)

    alter table(AshPostgres.DataLayer.Info.table(workflow)) do
      remove(column(workflow, :steps))
      remove_if_exists(earlier(workflow, "steps_from_digest"), :text)
    end

    :ok
  end

  @doc """
  Add the workflow's `schedule_time_zone`, empty, with its catalog row: the time zone its schedule is read in, and UTC while it is empty.
  `caller` is the migration. An app that lists the framework's domain has this from `Samen.Schema` and does not call it.

      def up, do: Samen.Automation.Migration.add_schedule_time_zone(__MODULE__, MyApp.Automation.Workflow)
      def down, do: Samen.Automation.Migration.remove_schedule_time_zone(MyApp.Automation.Workflow)
  """
  @spec add_schedule_time_zone(module(), module()) :: :ok
  def add_schedule_time_zone(caller, workflow) do
    workflow = Names.current(workflow)
    # `create_all/2` lays the column too, also in the migration of an app that is older than it
    alter(table(table_of(workflow)), do: add_if_not_exists(column(workflow, :schedule_time_zone), :text))
    Samen.Migration.__catalog_sync__(caller, [workflow], only: [:schedule_time_zone])
  end

  @doc "Remove what `add_schedule_time_zone/2` added, with the zones people chose."
  @spec remove_schedule_time_zone(module()) :: :ok
  def remove_schedule_time_zone(workflow) do
    workflow = Names.current(workflow)
    Samen.Migration.__catalog_sync_down__([workflow], only: [:schedule_time_zone])
    alter(table(table_of(workflow)), do: remove(column(workflow, :schedule_time_zone)))
    :ok
  end

  @doc """
  Remove the columns that only release 0.9.0 reads, with their catalog rows, from the tables of the Automation scope mounted as `namespace`.
  An app that lists the framework's domain has this from `Samen.Schema` and does not call it.

      def up, do: Samen.Automation.Migration.finish_steps(repo(), MyApp.Automation)

  Raises `Samen.Schema.OpenWork`, changing nothing, while the database holds work that only 0.9.0 can finish; the message says what and what
  to do. There is no way back but a restore, so the migration is a `phase: :contract` one without `down/0`.
  """
  @spec finish_steps(module(), module()) :: :ok
  def finish_steps(repo, namespace) do
    flush()
    [workflow, _, _, run, _] = resources(namespace)
    prefixes = %{workflow: prefix(workflow), run: prefix(run)}

    case EarlierEngines.work(repo, :automation, prefixes) do
      [] -> for(sql <- EarlierEngines.drop_sql(prefixes), do: execute(sql))
      open -> raise OpenWork, work: open
    end

    :ok
  end

  @doc """
  Add what a run that moves through steps needs (ADR-061 §6): the columns of the run, all empty or with a default; the
  table of its moves, whose rows the database does not let anybody change; the indexes; and the catalog rows. `caller` is
  the migration.

      def up, do: Samen.Automation.Migration.add_run_states(__MODULE__, MyApp.Automation.Run, MyApp.Automation.Transition)
      def down, do: Samen.Automation.Migration.remove_run_states(MyApp.Automation.Run, MyApp.Automation.Transition)
  """
  @spec add_run_states(module(), module(), module()) :: :ok
  def add_run_states(caller, run, transition) do
    [run, transition] = Enum.map([run, transition], &Names.current/1)
    alter(table(table_of(run)), do: add(earlier(run, "parked_state"), :text))
    run_states(caller, run, transition)
  end

  defp run_states(caller, run, transition) do
    runs = table_of(run)

    alter table(runs) do
      for {name, type} <- @run, do: add_column(run, name, type)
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
    [run, transition] = Enum.map([run, transition], &Names.current/1)
    Samen.Migration.__catalog_sync_down__([transition], [])
    Samen.Migration.__catalog_sync_down__([run], only: Keyword.keys(@run))

    moves = table_of(transition)
    drop(table(moves))
    execute("DROP FUNCTION #{moves}_refuse_update()")

    # Dropping a column drops its indexes.
    alter table(table_of(run)) do
      for {name, _type} <- @run, do: remove(column(run, name))
      remove_if_exists(earlier(run, "parked_state"), :text)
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
    transition = Names.current(transition)
    alter(table(table_of(transition)), do: add(column(transition, :note), :text))
    Samen.Migration.__catalog_sync__(caller, [transition], only: [:note])
  end

  @doc "Remove what `add_decision_note/2` added, and the notes with it."
  @spec remove_decision_note(module()) :: :ok
  def remove_decision_note(transition) do
    transition = Names.current(transition)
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

  defp resources(namespace), do: for(name <- @resources, do: Names.current(Module.concat(namespace, name)))

  defp create_table(resource, columns) do
    create table(table_of(resource), primary_key: false) do
      for {name, type} <- columns, do: add_column(resource, name, type)
      add(column(resource, :id), :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(column(resource, :org_id), :uuid, null: false)
      add(column(resource, :inserted_at), :utc_datetime, null: false)
      add(column(resource, :updated_at), :utc_datetime, null: false)
    end
  end

  defp add_column(resource, name, {type, opts}) when is_list(opts), do: add(column(resource, name), type, opts)
  defp add_column(resource, name, type), do: add(column(resource, name), type)

  defp index_on(resource, names, suffix, opts \\ []) do
    table = table_of(resource)
    create(index(table, Enum.map(names, &column(resource, &1)), [name: "#{table}_#{suffix}"] ++ opts))
  end

  defp names(resource), do: resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
  defp table_of(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp present(resource, name), do: "#{column(resource, name)} IS NOT NULL"

  defp column(resource, name), do: Ash.Resource.Info.attribute(resource, name).source

  # A column that no attribute has any more.
  defp earlier(resource, name), do: String.to_atom("#{prefix(resource)}_#{name}")
  defp prefix(resource), do: resource |> column(:id) |> to_string() |> String.replace_suffix("_id", "")
end
