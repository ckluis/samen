defmodule Samen.Schema.V06 do
  @moduledoc false
  # The step of the `samen` schema that moves the tables of seven suites (ADR-058): Work, Calendar, Docs, Tags, Locations, Analytics and
  # Views. `Samen.Schema.SuiteMove` says what a step does with a suite.
  #
  # Each suite is moved only in an app that lists it in `config :samen_core, :host_domains`. An app that lists none of them does not need
  # this step, and nothing asks it for a migration. A suite an app lists later is moved by a new delegate migration of the same version.
  #
  # Every name is written by role (`{task}_title`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.SuiteMove

  @suites [
    work: Samen.Scopes.Work,
    calendar: Samen.Scopes.Calendar,
    docs: Samen.Scopes.Docs,
    tags: Samen.Scopes.Tags,
    locations: Samen.Scopes.Locations,
    analytics: Samen.Scopes.Analytics,
    views: Samen.Scopes.Views
  ]

  @tables [
    work: [
      """
      CREATE TABLE {project}_project (
        {project}_name        TEXT NOT NULL,
        {project}_status      TEXT DEFAULT 'active',
        {project}_owner_id    UUID,
        {project}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {project}_org_id      UUID NOT NULL,
        {project}_inserted_at TIMESTAMP(0) NOT NULL,
        {project}_updated_at  TIMESTAMP(0) NOT NULL,
        {project}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {task}_task (
        {task}_kind         TEXT DEFAULT 'task',
        {task}_title        TEXT,
        {task}_body         TEXT,
        {task}_status       TEXT DEFAULT 'pending',
        {task}_priority     INTEGER DEFAULT 20,
        {task}_due_at       TIMESTAMP(0),
        {task}_completed_at TIMESTAMP(0),
        {task}_subject_key  TEXT,
        {task}_subject_id   UUID,
        {task}_custom       JSONB DEFAULT '{}'::jsonb,
        {task}_owner_id     UUID,
        {task}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {task}_org_id       UUID NOT NULL,
        {task}_inserted_at  TIMESTAMP(0) NOT NULL,
        {task}_updated_at   TIMESTAMP(0) NOT NULL,
        {task}_archived_at  TIMESTAMP,
        {task}_parent_id    UUID REFERENCES {task}_task ({task}_id),
        {task}_project_id   UUID REFERENCES {project}_project ({project}_id)
      )
      """
    ],
    calendar: [
      """
      CREATE TABLE {event}_event (
        {event}_kind        TEXT DEFAULT 'event',
        {event}_title       TEXT,
        {event}_description TEXT,
        {event}_starts_at   TIMESTAMP NOT NULL,
        {event}_ends_at     TIMESTAMP,
        {event}_location    TEXT,
        {event}_timezone    TEXT DEFAULT 'Etc/UTC',
        {event}_recurrence  JSONB,
        {event}_custom      JSONB,
        {event}_owner_id    UUID,
        {event}_attendees   TEXT,
        {event}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {event}_org_id      UUID NOT NULL,
        {event}_inserted_at TIMESTAMP(0) NOT NULL,
        {event}_updated_at  TIMESTAMP(0) NOT NULL,
        {event}_archived_at TIMESTAMP
      )
      """
    ],
    docs: [
      """
      CREATE TABLE {doc}_doc (
        {doc}_title           TEXT NOT NULL,
        {doc}_body            TEXT,
        {doc}_subject_key     TEXT,
        {doc}_subject_id      UUID,
        {doc}_custom          JSONB,
        {doc}_owner_id        UUID,
        pii_{doc}_secure_body TEXT,
        {doc}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {doc}_org_id          UUID NOT NULL,
        {doc}_inserted_at     TIMESTAMP(0) NOT NULL,
        {doc}_updated_at      TIMESTAMP(0) NOT NULL,
        {doc}_archived_at     TIMESTAMP
      )
      """,
      """
      CREATE TABLE {note}_note (
        {note}_body            TEXT,
        {note}_subject_key     TEXT,
        {note}_subject_id      UUID,
        {note}_custom          JSONB,
        {note}_owner_id        UUID,
        pii_{note}_secure_body TEXT,
        {note}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {note}_org_id          UUID NOT NULL,
        {note}_inserted_at     TIMESTAMP(0) NOT NULL,
        {note}_updated_at      TIMESTAMP(0) NOT NULL,
        {note}_archived_at     TIMESTAMP
      )
      """
    ],
    tags: [
      """
      CREATE TABLE {tag}_tag (
        {tag}_name        TEXT NOT NULL,
        {tag}_color       TEXT NOT NULL DEFAULT 'gray',
        {tag}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {tag}_org_id      UUID NOT NULL,
        {tag}_inserted_at TIMESTAMP(0) NOT NULL,
        {tag}_updated_at  TIMESTAMP(0) NOT NULL,
        {tag}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {tagging}_tagging (
        {tagging}_subject_key TEXT NOT NULL,
        {tagging}_subject_id  UUID NOT NULL,
        {tagging}_tag_id      UUID NOT NULL,
        {tagging}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {tagging}_org_id      UUID NOT NULL,
        {tagging}_inserted_at TIMESTAMP(0) NOT NULL,
        {tagging}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """
    ],
    locations: [
      """
      CREATE TABLE {location}_location (
        {location}_name        TEXT NOT NULL,
        {location}_address     TEXT,
        {location}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {location}_org_id      UUID NOT NULL,
        {location}_inserted_at TIMESTAMP(0) NOT NULL,
        {location}_updated_at  TIMESTAMP(0) NOT NULL,
        {location}_archived_at TIMESTAMP
      )
      """
    ],
    analytics: [
      """
      CREATE TABLE {product_event}_product_event (
        {product_event}_actor_ref   TEXT,
        {product_event}_event_name  TEXT NOT NULL,
        {product_event}_entity_ref  TEXT,
        {product_event}_event_kind  TEXT,
        {product_event}_props       JSONB NOT NULL DEFAULT '{}'::jsonb,
        {product_event}_occurred_at TIMESTAMP(0) NOT NULL,
        {product_event}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {product_event}_org_id      UUID NOT NULL,
        {product_event}_inserted_at TIMESTAMP(0) NOT NULL,
        {product_event}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """
    ],
    views: [
      """
      CREATE TABLE {saved_view}_saved_view (
        {saved_view}_name        TEXT NOT NULL,
        {saved_view}_surface     TEXT NOT NULL,
        {saved_view}_view_type   TEXT NOT NULL DEFAULT 'table',
        {saved_view}_params      JSONB NOT NULL DEFAULT '{}'::jsonb,
        {saved_view}_owner_id    UUID NOT NULL,
        {saved_view}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {saved_view}_org_id      UUID NOT NULL,
        {saved_view}_inserted_at TIMESTAMP(0) NOT NULL,
        {saved_view}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  @person "jsonb_extract_path_text({task}_custom, 'crm_refs', 'person_id')"
  @company "jsonb_extract_path_text({task}_custom, 'crm_refs', 'company_id')"

  # {role, columns, the end of the index name, options}, as in V02. The ones a page of rows is read by are `late: true`: deployed apps
  # got them in a migration of their own after the tables, or not at all.
  @indexes [
    work: [
      {:project, ~w(org_id), "{project}_org_id_index", []},
      {:project, ~w(org_id id), "org_id_idx", late: true},
      {:task, ~w(org_id), "{task}_org_id_index", []},
      {:task, ~w(parent_id), "{task}_parent_id_index", []},
      {:task, ~w(project_id), "{task}_project_id_index", []},
      {:task, ~w(subject_key subject_id), "{task}_subject_key_{task}_subject_id_index", []},
      {:task, ~w(org_id title id), "org_title_id_idx", late: true},
      {:task, [@person], "{task}_custom_crm_refs_person_id_idx", late: true, where: @person <> " IS NOT NULL"},
      {:task, [@company], "{task}_custom_crm_refs_company_id_idx", late: true, where: @company <> " IS NOT NULL"}
    ],
    calendar: [
      {:event, ~w(org_id), "{event}_org_id_index", []},
      {:event, ~w(starts_at), "{event}_starts_at_index", []},
      {:event, ~w(org_id id), "org_id_idx", late: true}
    ],
    docs: [
      {:doc, ~w(org_id), "{doc}_org_id_index", []},
      {:doc, ~w(subject_key subject_id), "{doc}_subject_key_{doc}_subject_id_index", []},
      {:doc, ~w(org_id id), "org_id_idx", late: true},
      {:note, ~w(org_id), "{note}_org_id_index", []},
      {:note, ~w(subject_key subject_id), "{note}_subject_key_{note}_subject_id_index", []},
      {:note, ~w(org_id id), "org_id_idx", late: true}
    ],
    tags: [
      {:tag, ~w(org_id), "{tag}_org_id_index", []},
      {:tag, ~w(org_id name), "org_name_live_index", unique: true, where: "{tag}_archived_at IS NULL"},
      {:tag, ~w(org_id id), "org_id_idx", late: true},
      {:tagging, ~w(org_id), "{tagging}_org_id_index", []},
      {:tagging, ~w(subject_key subject_id), "{tagging}_subject_key_{tagging}_subject_id_index", []},
      {:tagging, ~w(tag_id subject_key subject_id), "tag_subject_index", unique: true},
      {:tagging, ~w(org_id id), "org_id_idx", late: true}
    ],
    locations: [
      {:location, ~w(org_id), "{location}_org_id_index", []},
      {:location, ~w(org_id id), "org_id_idx", late: true}
    ],
    analytics: [
      # Postgres cuts a name after 63 characters, and this is what it leaves
      {:product_event, ~w(org_id event_name occurred_at), "{product_event}_org_id_{product_event}_event_name_{product_event}_occurred_at_ind", []},
      {:product_event, ~w(org_id id), "org_id_idx", late: true}
    ],
    views: [
      {:saved_view, ~w(org_id), "{saved_view}_org_id_index", []},
      {:saved_view, ~w(org_id owner_id), "{saved_view}_org_id_{saved_view}_owner_id_index", []},
      {:saved_view, ~w(org_id owner_id surface name), "owner_surface_name_index", unique: true},
      {:saved_view, ~w(org_id id), "org_id_idx", late: true}
    ]
  ]

  @doc "The suites this step moves, by group."
  @spec suites() :: SuiteMove.suites()
  def suites, do: @suites

  @doc "The `CREATE TABLE` statements of a group, by role."
  @spec create_sql(atom()) :: [String.t()]
  def create_sql(group), do: Keyword.fetch!(@tables, group)

  @doc "The indexes of a group, by role."
  @spec indexes(atom()) :: [SuiteMove.index()]
  def indexes(group), do: @indexes |> Keyword.fetch!(group) |> SuiteMove.index_list()

  @doc "The committed shape of a group's tables, by role."
  @spec shape(atom()) :: %{String.t() => map()}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(6), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Work, Calendar, Docs, Tags, Locations, Analytics and Views under the app's names",
        "builds missing lookup indexes: writes to each table wait while its index is built"
      ]
    }
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    for {group, suite} <- @suites |> SuiteMove.listed() |> SuiteMove.unrecorded(repo, component), do: {group, SuiteMove.tables(suite)}
  end

  @impl true
  def plan(ctx, group), do: SuiteMove.plan(ctx, {group, Keyword.fetch!(@suites, group)}, __MODULE__)

  @impl true
  def up(ctx), do: SuiteMove.up(ctx, SuiteMove.listed(@suites), __MODULE__)

  @impl true
  def down(ctx), do: SuiteMove.down(ctx, @suites)
end
