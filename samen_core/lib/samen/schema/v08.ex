defmodule Samen.Schema.V08 do
  @moduledoc false
  # The step of the `samen` schema that moves the tables of three suites (ADR-058): Automation, Chat and Cms.
  # `Samen.Schema.SuiteMove` says what a step does with a suite.
  #
  # Each suite is moved only in an app that lists it in `config :samen_core, :host_domains`. An app that lists none of them does not need
  # this step, and nothing asks it for a migration. A suite an app lists later is moved by a new delegate migration of the same version.
  #
  # The history of a page, a post and a block is a table of its own (`{page}_page_versions`), with an abbrev of its own (`page_version`).
  # The history of the runs refuses a change: its trigger, and the function that belongs to it, are part of the step.
  #
  # Every name is written by role (`{run}_wake_at`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.SuiteMove

  @suites [automation: Samen.Scopes.Automation, chat: Samen.Scopes.Chat, cms: Samen.Scopes.Cms]

  @tables [
    automation: [
      """
      CREATE TABLE {workflow}_workflow (
        {workflow}_name                    TEXT NOT NULL,
        {workflow}_status                  TEXT DEFAULT 'draft',
        {workflow}_trigger_kind            TEXT DEFAULT 'resource_event',
        {workflow}_resource_key            TEXT,
        {workflow}_event                   TEXT,
        {workflow}_schedule_cron           TEXT,
        {workflow}_next_fire_at            TIMESTAMP(0),
        {workflow}_conditions              JSONB DEFAULT '[]'::jsonb,
        {workflow}_actions                 JSONB DEFAULT '[]'::jsonb,
        {workflow}_owner_id                UUID,
        {workflow}_disabled_by_operator_at TIMESTAMP(0),
        {workflow}_disabled_reason         TEXT,
        {workflow}_webhook_secret          TEXT,
        {workflow}_id                      UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {workflow}_org_id                  UUID NOT NULL,
        {workflow}_inserted_at             TIMESTAMP(0) NOT NULL,
        {workflow}_updated_at              TIMESTAMP(0) NOT NULL,
        {workflow}_steps                   JSONB,
        {workflow}_steps_from_digest       TEXT
      )
      """,
      """
      CREATE TABLE {reminder}_reminder (
        {reminder}_recipient_id UUID NOT NULL,
        {reminder}_subject_ref  TEXT NOT NULL,
        {reminder}_remind_at    TIMESTAMP(0) NOT NULL,
        pii_{reminder}_note     TEXT,
        {reminder}_source       TEXT DEFAULT 'user',
        {reminder}_state        TEXT NOT NULL DEFAULT 'scheduled',
        {reminder}_sent_at      TIMESTAMP(0),
        {reminder}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {reminder}_org_id       UUID NOT NULL,
        {reminder}_inserted_at  TIMESTAMP(0) NOT NULL,
        {reminder}_updated_at   TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {escalation}_escalation (
        {escalation}_kind           TEXT NOT NULL,
        {escalation}_dedupe_key     TEXT NOT NULL,
        {escalation}_subject_ref    TEXT NOT NULL,
        {escalation}_deadline_at    TIMESTAMP(0) NOT NULL,
        {escalation}_chain          JSONB DEFAULT '[]'::jsonb,
        {escalation}_current_step   INTEGER DEFAULT 0,
        {escalation}_next_action_at TIMESTAMP(0),
        {escalation}_resolved_at    TIMESTAMP(0),
        {escalation}_state          TEXT NOT NULL DEFAULT 'open',
        {escalation}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {escalation}_org_id         UUID NOT NULL,
        {escalation}_inserted_at    TIMESTAMP(0) NOT NULL,
        {escalation}_updated_at     TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {run}_run (
        {run}_workflow_id       UUID NOT NULL,
        {run}_dispatch_key      TEXT NOT NULL,
        {run}_trigger_kind      TEXT,
        {run}_subject_ref       TEXT,
        {run}_depth             INTEGER DEFAULT 0,
        {run}_outcome           JSONB DEFAULT '[]'::jsonb,
        {run}_started_at        TIMESTAMP(0),
        {run}_finished_at       TIMESTAMP(0),
        {run}_duration_ms       INTEGER,
        {run}_error_kind        TEXT,
        {run}_state             TEXT NOT NULL DEFAULT 'queued',
        {run}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {run}_org_id            UUID NOT NULL,
        {run}_inserted_at       TIMESTAMP(0) NOT NULL,
        {run}_updated_at        TIMESTAMP(0) NOT NULL,
        {run}_definition        JSONB,
        {run}_definition_digest TEXT,
        {run}_current_step      TEXT,
        {run}_step_seq          INTEGER NOT NULL DEFAULT 0,
        {run}_wake_at           TIMESTAMP(0),
        {run}_lease_until       TIMESTAMP(0),
        {run}_held_at           TIMESTAMP(0),
        {run}_chain             TEXT[] DEFAULT ARRAY[]::TEXT[],
        {run}_started_by        UUID,
        {run}_assignee_id       UUID,
        {run}_assignee_role     TEXT,
        {run}_wait_resource     TEXT,
        {run}_wait_record_id    UUID,
        {run}_wait_event        TEXT,
        {run}_open_key          TEXT,
        {run}_parked_state      TEXT
      )
      """,
      """
      CREATE TABLE {transition}_transition (
        {transition}_run_id      UUID NOT NULL,
        {transition}_seq         INTEGER NOT NULL,
        {transition}_from_state  TEXT NOT NULL,
        {transition}_to_state    TEXT NOT NULL,
        {transition}_from_step   TEXT,
        {transition}_to_step     TEXT,
        {transition}_outcome     TEXT NOT NULL,
        {transition}_cause       TEXT NOT NULL,
        {transition}_actor_id    UUID,
        {transition}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {transition}_org_id      UUID NOT NULL,
        {transition}_inserted_at TIMESTAMP(0) NOT NULL,
        {transition}_updated_at  TIMESTAMP(0) NOT NULL,
        pii_{transition}_note    TEXT
      )
      """,
      # a move of a run is never changed
      """
      CREATE FUNCTION {transition}_transition_refuse_update() RETURNS TRIGGER LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION '{transition}_transition is append-only: a move of a run is never changed';
      END;
      $$
      """,
      """
      CREATE TRIGGER {transition}_transition_append_only BEFORE UPDATE ON {transition}_transition
      FOR EACH ROW EXECUTE FUNCTION {transition}_transition_refuse_update()
      """
    ],
    chat: [
      """
      CREATE TABLE {chat_thread}_thread (
        {chat_thread}_subject         TEXT,
        {chat_thread}_kind            TEXT DEFAULT 'cross_plane',
        {chat_thread}_status          TEXT DEFAULT 'open',
        {chat_thread}_disclosure_mode TEXT DEFAULT 'masked',
        {chat_thread}_context_ref     TEXT,
        {chat_thread}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {chat_thread}_org_id          UUID NOT NULL,
        {chat_thread}_inserted_at     TIMESTAMP(0) NOT NULL,
        {chat_thread}_updated_at      TIMESTAMP(0) NOT NULL,
        {chat_thread}_archived_at     TIMESTAMP
      )
      """,
      """
      CREATE TABLE {chat_participant}_participant (
        {chat_participant}_party           TEXT DEFAULT 'tenant',
        {chat_participant}_principal_kind  TEXT DEFAULT 'user',
        {chat_participant}_principal_id    TEXT,
        {chat_participant}_handle          TEXT,
        {chat_participant}_identity_shared BOOLEAN DEFAULT false,
        {chat_participant}_role            TEXT DEFAULT 'member',
        {chat_participant}_online_at       TIMESTAMP(0),
        {chat_participant}_full_name       TEXT,
        {chat_participant}_thread_id       UUID NOT NULL REFERENCES {chat_thread}_thread ({chat_thread}_id),
        {chat_participant}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {chat_participant}_org_id          UUID NOT NULL,
        {chat_participant}_inserted_at     TIMESTAMP(0) NOT NULL,
        {chat_participant}_updated_at      TIMESTAMP(0) NOT NULL,
        {chat_participant}_archived_at     TIMESTAMP
      )
      """,
      """
      CREATE TABLE {chat_message}_message (
        {chat_message}_sender_party   TEXT DEFAULT 'tenant',
        {chat_message}_kind           TEXT DEFAULT 'message',
        {chat_message}_refs           TEXT[] DEFAULT ARRAY[]::TEXT[],
        pii_{chat_message}_body       TEXT,
        {chat_message}_thread_id      UUID NOT NULL REFERENCES {chat_thread}_thread ({chat_thread}_id),
        {chat_message}_participant_id UUID NOT NULL REFERENCES {chat_participant}_participant ({chat_participant}_id),
        {chat_message}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {chat_message}_org_id         UUID NOT NULL,
        {chat_message}_inserted_at    TIMESTAMP(0) NOT NULL,
        {chat_message}_updated_at     TIMESTAMP(0) NOT NULL,
        {chat_message}_archived_at    TIMESTAMP,
        {chat_message}_attachments    TEXT[] DEFAULT ARRAY[]::TEXT[]
      )
      """,
      """
      CREATE TABLE {chat_disclosure_setting}_disclosure_setting (
        {chat_disclosure_setting}_expose_identity_to_support BOOLEAN DEFAULT false,
        {chat_disclosure_setting}_id                         UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {chat_disclosure_setting}_org_id                     UUID NOT NULL,
        {chat_disclosure_setting}_inserted_at                TIMESTAMP(0) NOT NULL,
        {chat_disclosure_setting}_updated_at                 TIMESTAMP(0) NOT NULL
      )
      """
    ],
    cms: [
      """
      CREATE TABLE {page}_page (
        {page}_title        TEXT NOT NULL,
        {page}_slug         TEXT,
        {page}_body         TEXT,
        {page}_status       TEXT DEFAULT 'draft',
        {page}_published_at TIMESTAMP(0),
        {page}_custom       JSONB DEFAULT '{}'::jsonb,
        {page}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {page}_org_id       UUID NOT NULL,
        {page}_inserted_at  TIMESTAMP(0) NOT NULL,
        {page}_updated_at   TIMESTAMP(0) NOT NULL,
        {page}_archived_at  TIMESTAMP
      )
      """,
      """
      CREATE TABLE {post}_post (
        {post}_title        TEXT NOT NULL,
        {post}_slug         TEXT,
        {post}_body         TEXT,
        {post}_excerpt      TEXT,
        {post}_status       TEXT DEFAULT 'draft',
        {post}_published_at TIMESTAMP(0),
        {post}_custom       JSONB DEFAULT '{}'::jsonb,
        {post}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {post}_org_id       UUID NOT NULL,
        {post}_inserted_at  TIMESTAMP(0) NOT NULL,
        {post}_updated_at   TIMESTAMP(0) NOT NULL,
        {post}_archived_at  TIMESTAMP,
        {post}_visibility   TEXT NOT NULL DEFAULT 'internal'
      )
      """,
      """
      CREATE TABLE {block}_block (
        {block}_name        TEXT NOT NULL,
        {block}_block_type  TEXT DEFAULT 'generic',
        {block}_content     JSONB DEFAULT '{}'::jsonb,
        {block}_position    INTEGER DEFAULT 0,
        {block}_enabled     BOOLEAN DEFAULT true,
        {block}_page_id     UUID REFERENCES {page}_page ({page}_id),
        {block}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {block}_org_id      UUID NOT NULL,
        {block}_inserted_at TIMESTAMP(0) NOT NULL,
        {block}_updated_at  TIMESTAMP(0) NOT NULL,
        {block}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {media}_media (
        {media}_file_name    TEXT NOT NULL,
        {media}_content_type TEXT,
        {media}_size_bytes   INTEGER,
        {media}_storage_key  TEXT,
        {media}_alt_text     TEXT,
        {media}_media_type   TEXT DEFAULT 'image',
        {media}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {media}_org_id       UUID NOT NULL,
        {media}_inserted_at  TIMESTAMP(0) NOT NULL,
        {media}_updated_at   TIMESTAMP(0) NOT NULL,
        {media}_archived_at  TIMESTAMP
      )
      """,
      """
      CREATE TABLE {navigation}_navigation (
        {navigation}_label       TEXT NOT NULL,
        {navigation}_url         TEXT,
        {navigation}_nav_type    TEXT DEFAULT 'main',
        {navigation}_position    INTEGER DEFAULT 0,
        {navigation}_enabled     BOOLEAN DEFAULT true,
        {navigation}_target      TEXT DEFAULT 'self',
        {navigation}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {navigation}_org_id      UUID NOT NULL,
        {navigation}_inserted_at TIMESTAMP(0) NOT NULL,
        {navigation}_updated_at  TIMESTAMP(0) NOT NULL,
        {navigation}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {seo_meta}_seo_meta (
        {seo_meta}_meta_title     TEXT,
        {seo_meta}_description    TEXT,
        {seo_meta}_canonical_url  TEXT,
        {seo_meta}_og_title       TEXT,
        {seo_meta}_og_description TEXT,
        {seo_meta}_no_index       BOOLEAN DEFAULT false,
        {seo_meta}_no_follow      BOOLEAN DEFAULT false,
        {seo_meta}_page_id        UUID REFERENCES {page}_page ({page}_id),
        {seo_meta}_post_id        UUID REFERENCES {post}_post ({post}_id),
        {seo_meta}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {seo_meta}_org_id         UUID NOT NULL,
        {seo_meta}_inserted_at    TIMESTAMP(0) NOT NULL,
        {seo_meta}_updated_at     TIMESTAMP(0) NOT NULL,
        {seo_meta}_archived_at    TIMESTAMP
      )
      """,
      """
      CREATE TABLE {page}_page_versions (
        {page_version}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {page_version}_version_action_type TEXT NOT NULL,
        {page_version}_org_id              UUID NOT NULL,
        {page_version}_version_source_id   UUID NOT NULL,
        {page_version}_changes             JSONB,
        {page_version}_version_inserted_at TIMESTAMP NOT NULL,
        {page_version}_version_updated_at  TIMESTAMP NOT NULL,
        {page_version}_inserted_at         TIMESTAMP(0) NOT NULL,
        {page_version}_updated_at          TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {post}_post_versions (
        {post_version}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {post_version}_version_action_type TEXT NOT NULL,
        {post_version}_org_id              UUID NOT NULL,
        {post_version}_version_source_id   UUID NOT NULL,
        {post_version}_changes             JSONB,
        {post_version}_version_inserted_at TIMESTAMP NOT NULL,
        {post_version}_version_updated_at  TIMESTAMP NOT NULL,
        {post_version}_inserted_at         TIMESTAMP(0) NOT NULL,
        {post_version}_updated_at          TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {block}_block_versions (
        {block_version}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {block_version}_version_action_type TEXT NOT NULL,
        {block_version}_org_id              UUID NOT NULL,
        {block_version}_version_source_id   UUID NOT NULL,
        {block_version}_changes             JSONB,
        {block_version}_version_inserted_at TIMESTAMP NOT NULL,
        {block_version}_version_updated_at  TIMESTAMP NOT NULL,
        {block_version}_inserted_at         TIMESTAMP(0) NOT NULL,
        {block_version}_updated_at          TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}, as in V02. The ones a scan or a page of rows is read by are `late: true`: deployed
  # apps got them in a migration of their own after the tables, or not at all.
  @thread [table: "{chat_thread}_thread"]
  @participant [table: "{chat_participant}_participant"]
  @message [table: "{chat_message}_message"]
  @disclosure_setting [table: "{chat_disclosure_setting}_disclosure_setting"]
  @page_versions [table: "{page}_page_versions"]
  @post_versions [table: "{post}_post_versions"]
  @block_versions [table: "{block}_block_versions"]

  @indexes [
    automation: [
      {:workflow, ~w(org_id), "org_idx", late: true},
      {:workflow, ~w(org_id name id), "org_name_id_idx", late: true},
      {:reminder, ~w(org_id), "org_idx", late: true},
      {:reminder, ~w(state remind_at), "due_scan_idx", late: true},
      {:reminder, ~w(org_id id), "org_id_idx", late: true},
      {:escalation, ~w(org_id kind dedupe_key), "active_dedupe_idx", unique: true, where: "{escalation}_state IN ('open', 'escalating')"},
      {:escalation, ~w(org_id), "org_idx", late: true},
      {:escalation, ~w(state next_action_at), "due_scan_idx", late: true},
      {:escalation, ~w(org_id id), "org_id_idx", late: true},
      {:run, ~w(dispatch_key), "dispatch_key_idx", unique: true},
      {:run, ~w(open_key), "unique_open_key_index", unique: true, where: "{run}_open_key IS NOT NULL"},
      {:run, ~w(org_id workflow_id), "org_workflow_idx", late: true},
      {:run, ~w(wake_at), "wake_at_index", late: true, where: "{run}_wake_at IS NOT NULL"},
      {:run, ~w(lease_until), "lease_until_index", late: true, where: "{run}_lease_until IS NOT NULL"},
      {:run, ~w(org_id wait_record_id), "wait_record_index", late: true, where: "{run}_wait_record_id IS NOT NULL"},
      {:run, ~w(org_id inserted_at id), "org_inserted_at_id_idx", late: true},
      {:run, ~w(org_id id), "org_id_idx", late: true},
      {:transition, ~w(run_id seq), "unique_run_seq_index", unique: true},
      {:transition, ~w(org_id id), "org_id_idx", late: true}
    ],
    chat: [
      {:chat_thread, ~w(org_id id), "org_id_idx", [late: true] ++ @thread},
      {:chat_participant, ~w(org_id id), "org_id_idx", [late: true] ++ @participant},
      {:chat_message, ~w(org_id id), "org_id_idx", [late: true] ++ @message},
      {:chat_disclosure_setting, ~w(org_id id), "org_id_idx", [late: true] ++ @disclosure_setting}
    ],
    cms: [
      {:page, ~w(org_id id), "org_id_idx", late: true},
      {:post, ~w(org_id status visibility), "{post}_org_id_{post}_status_{post}_visibility_index", late: true},
      {:post, ~w(org_id id), "org_id_idx", late: true},
      {:block, ~w(org_id id), "org_id_idx", late: true},
      {:media, ~w(org_id id), "org_id_idx", late: true},
      {:navigation, ~w(org_id id), "org_id_idx", late: true},
      {:seo_meta, ~w(org_id id), "org_id_idx", late: true},
      {:page_version, ~w(org_id id), "org_id_idx", [late: true] ++ @page_versions},
      {:post_version, ~w(org_id id), "org_id_idx", [late: true] ++ @post_versions},
      {:block_version, ~w(org_id id), "org_id_idx", [late: true] ++ @block_versions}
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
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(8), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Automation, Chat and Cms under the app's names",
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
  def removed_later(:automation), do: Samen.Schema.EarlierEngines.columns(%{workflow: "{workflow}", run: "{run}"})
  def removed_later(_group), do: []

  @doc "What goes with the tables of a group when a way back drops them, by role."
  @spec drop_sql(atom()) :: [String.t()]
  def drop_sql(:automation), do: ["DROP FUNCTION {transition}_transition_refuse_update()"]
  def drop_sql(_group), do: []

  @impl true
  def up(ctx), do: SuiteMove.up(ctx, SuiteMove.listed(@suites), __MODULE__)

  @impl true
  def down(ctx), do: SuiteMove.down(ctx, @suites, __MODULE__)
end
