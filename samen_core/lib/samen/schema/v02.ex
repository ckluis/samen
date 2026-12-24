defmodule Samen.Schema.V02 do
  @moduledoc """
  Step 2 of the `samen` schema: the tables of the suites Approvals and Primitives (`Samen.Scopes.Approvals`,
  `Samen.Scopes.Primitives`; ADR-058). `Samen.Schema.SuiteMove` says what a step does with a suite.

  Only an app that lists one of the two domains in `config :samen_core, :host_domains` needs this step. For every other app the
  schema stays at version 1 and nothing asks for a migration. A suite an app lists later is moved by a new delegate migration of
  the same version.

  Every name is written by role (`{file}_filename`): the app's abbrevs come from its map. The step is frozen once it is released.
  """
  @behaviour Samen.Schema.Step

  alias Samen.Schema.SuiteMove

  @suites [approvals: Samen.Scopes.Approvals, primitives: Samen.Scopes.Primitives]

  @tables [
    approvals: [
      """
      CREATE TABLE {approval}_approval (
        {approval}_org_id       UUID,
        {approval}_kind         TEXT NOT NULL,
        {approval}_subject_ref  TEXT NOT NULL,
        {approval}_requested_by TEXT NOT NULL,
        {approval}_decided_by   TEXT,
        {approval}_reason       TEXT,
        {approval}_deadline_at  TIMESTAMP,
        {approval}_requested_at TIMESTAMP,
        {approval}_decided_at   TIMESTAMP,
        {approval}_state        TEXT NOT NULL DEFAULT 'pending',
        {approval}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {approval}_inserted_at  TIMESTAMP(0) NOT NULL,
        {approval}_updated_at   TIMESTAMP(0) NOT NULL,
        CONSTRAINT {approval}_distinct_party CHECK (
          ({approval}_decided_by IS NULL OR {approval}_decided_by <> {approval}_requested_by)
          AND ({approval}_state NOT IN ('approved', 'rejected') OR {approval}_decided_by IS NOT NULL)
        )
      )
      """
    ],
    primitives: [
      """
      CREATE TABLE {notification}_notification (
        {notification}_recipient_id      UUID NOT NULL,
        {notification}_channel           TEXT DEFAULT 'in_app',
        {notification}_event_type        TEXT NOT NULL,
        {notification}_status            TEXT DEFAULT 'pending',
        {notification}_sent_at           TIMESTAMP(0),
        {notification}_read_at           TIMESTAMP(0),
        {notification}_metadata          JSONB DEFAULT '{}'::jsonb,
        pii_{notification}_rendered_body TEXT,
        {notification}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {notification}_org_id            UUID NOT NULL,
        {notification}_inserted_at       TIMESTAMP(0) NOT NULL,
        {notification}_updated_at        TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {notification_preference}_notification_preference (
        {notification_preference}_recipient_id        UUID NOT NULL,
        {notification_preference}_event_type          TEXT NOT NULL,
        {notification_preference}_in_app_enabled      BOOLEAN DEFAULT true,
        {notification_preference}_email_enabled       BOOLEAN DEFAULT false,
        {notification_preference}_quiet_hours         JSONB DEFAULT '{}'::jsonb,
        {notification_preference}_digest_cadence      TEXT NOT NULL DEFAULT 'daily',
        {notification_preference}_digest_timezone     TEXT NOT NULL DEFAULT 'Etc/UTC',
        {notification_preference}_digest_last_sent_at TIMESTAMP(0),
        {notification_preference}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {notification_preference}_org_id              UUID NOT NULL,
        {notification_preference}_inserted_at         TIMESTAMP(0) NOT NULL,
        {notification_preference}_updated_at          TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {file}_file (
        {file}_filename       TEXT NOT NULL,
        {file}_content_type   TEXT,
        {file}_size_bytes     INTEGER,
        {file}_storage_key    TEXT NOT NULL,
        {file}_status         TEXT DEFAULT 'active',
        {file}_uploaded_by_id UUID,
        {file}_metadata       JSONB DEFAULT '{}'::jsonb,
        {file}_search_vector  TEXT,
        {file}_archived_at    TIMESTAMP,
        {file}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {file}_org_id         UUID NOT NULL,
        {file}_inserted_at    TIMESTAMP(0) NOT NULL,
        {file}_updated_at     TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {search_index}_search_index (
        {search_index}_resource_name TEXT NOT NULL,
        {search_index}_field_name    TEXT NOT NULL,
        {search_index}_vector_column TEXT NOT NULL,
        {search_index}_description   TEXT,
        {search_index}_enabled       BOOLEAN DEFAULT true,
        {search_index}_ts_config     TEXT DEFAULT 'english',
        {search_index}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {search_index}_org_id        UUID NOT NULL,
        {search_index}_inserted_at   TIMESTAMP(0) NOT NULL,
        {search_index}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {webhook}_webhook (
        {webhook}_url                TEXT NOT NULL,
        {webhook}_label              TEXT,
        {webhook}_event_types        TEXT[] DEFAULT ARRAY[]::text[],
        {webhook}_status             TEXT DEFAULT 'active',
        {webhook}_failure_count      INTEGER DEFAULT 0,
        {webhook}_last_delivered_at  TIMESTAMP(0),
        {webhook}_metadata           JSONB DEFAULT '{}'::jsonb,
        pii_{webhook}_signing_secret TEXT,
        {webhook}_archived_at        TIMESTAMP,
        {webhook}_id                 UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {webhook}_org_id             UUID NOT NULL,
        {webhook}_inserted_at        TIMESTAMP(0) NOT NULL,
        {webhook}_updated_at         TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {feature_flag}_feature_flag (
        {feature_flag}_name         TEXT NOT NULL,
        {feature_flag}_description  TEXT,
        {feature_flag}_enabled      BOOLEAN DEFAULT false,
        {feature_flag}_rollout_pct  INTEGER DEFAULT 100,
        {feature_flag}_stage        TEXT DEFAULT 'beta',
        {feature_flag}_metadata     JSONB DEFAULT '{}'::jsonb,
        {feature_flag}_target_rules JSONB DEFAULT '[]'::jsonb,
        {feature_flag}_variants     JSONB DEFAULT '{}'::jsonb,
        {feature_flag}_archived_at  TIMESTAMP,
        {feature_flag}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {feature_flag}_org_id       UUID NOT NULL,
        {feature_flag}_inserted_at  TIMESTAMP(0) NOT NULL,
        {feature_flag}_updated_at   TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}. `late: true`: an app's older migrations may lack it, and the step builds it.
  @indexes [
    approvals: [
      {:approval, ~w(org_id), "org_idx", []},
      {:approval, ~w(org_id id), "org_id_idx", late: true},
      {:approval, ~w(org_id kind subject_ref), "pending_tenant_idx",
       unique: true, where: "{approval}_state = 'pending' AND {approval}_org_id IS NOT NULL"},
      {:approval, ~w(kind subject_ref), "pending_global_idx", unique: true, where: "{approval}_state = 'pending' AND {approval}_org_id IS NULL"}
    ],
    primitives: [
      {:notification, ~w(recipient_id org_id), "recipient_org_idx", []},
      {:notification, ~w(status org_id), "status_org_idx", []},
      {:notification, ~w(org_id inserted_at id), "org_inserted_at_id_idx", late: true},
      {:notification_preference, ~w(recipient_id event_type org_id), "recipient_event_org_idx", unique: true},
      {:notification_preference, ~w(org_id id), "org_id_idx", late: true},
      {:file, ~w(status org_id), "status_org_idx", late: true},
      {:file, ~w(org_id inserted_at id), "org_inserted_at_id_idx", late: true},
      {:search_index, ~w(resource_name field_name org_id), "unique_idx", unique: true, late: true},
      {:search_index, ~w(org_id id), "org_id_idx", late: true},
      {:webhook, ~w(status org_id), "status_org_idx", late: true},
      {:webhook, ~w(org_id id), "org_id_idx", late: true},
      {:feature_flag, ~w(name org_id), "name_org_idx", unique: true, late: true},
      {:feature_flag, ~w(org_id name id), "org_name_id_idx", late: true}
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
  def indexes(group) do
    for {role, columns, suffix, opts} <- Keyword.fetch!(@indexes, group) do
      table = "{#{role}}_#{role}"

      %{
        role: role,
        table: table,
        name: "#{table}_#{suffix}",
        columns: Enum.map(columns, &"{#{role}}_#{&1}"),
        unique?: Keyword.get(opts, :unique, false),
        where: opts[:where],
        late?: Keyword.get(opts, :late, false)
      }
    end
  end

  @doc "The committed shape of a group's tables, by role."
  @spec shape(atom()) :: %{String.t() => map()}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(2), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: ["takes over the tables of Approvals and Primitives under the app's names", "builds missing lookup indexes: writes to each table wait while its index is built"]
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
