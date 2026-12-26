defmodule Samen.Schema.V03 do
  @moduledoc false
  # Step 3 of the `samen` schema (ADR-058). It does two things, each only for an app that lists the suite:
  #
  #   * it moves the tables of the suite Identity (`Samen.Scopes.Identity`): organisations, users, memberships, roles, API keys,
  #     invitations, credentials, auth tokens, sessions, linked identities and the count of failed sign-ins.
  #     `Samen.Schema.SuiteMove` says what moving means;
  #   * it gives the status of a file of the suite Primitives the database default `'quarantined'`, the default the resource has: a new
  #     file row is quarantined unless a scan says otherwise, in the database too. Rows keep the status they have.
  #
  # An app that lists neither suite does not need this step, and nothing asks it for a migration.
  #
  # Every name is written by role (`{org}_name`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Ctx, Introspect, SuiteMove}
  alias Samen.Suite.Names

  # as Postgres shows a default
  @active "'active'::text"
  @quarantined "'quarantined'::text"

  @suites [identity: Samen.Scopes.Identity]
  @files [primitives: Samen.Scopes.Primitives]

  @tables [
    identity: [
      """
      CREATE TABLE {org}_org (
        {org}_name                    TEXT NOT NULL,
        {org}_slug                    TEXT,
        {org}_plan                    TEXT DEFAULT 'free',
        {org}_max_concurrent_sessions INTEGER,
        {org}_onboarded_at            TIMESTAMP(0),
        {org}_id                      UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {org}_org_id                  UUID,
        {org}_inserted_at             TIMESTAMP(0) NOT NULL,
        {org}_updated_at              TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {user}_user (
        {user}_handle        TEXT,
        {user}_status        TEXT DEFAULT 'active',
        {user}_full_name     TEXT,
        {user}_emails        TEXT,
        {user}_credential_id UUID,
        {user}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {user}_org_id        UUID NOT NULL,
        {user}_inserted_at   TIMESTAMP(0) NOT NULL,
        {user}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {membership}_membership (
        {membership}_role        TEXT DEFAULT 'member',
        {membership}_status      TEXT DEFAULT 'active',
        {membership}_user_id     UUID REFERENCES {user}_user ({user}_id),
        {membership}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {membership}_org_id      UUID NOT NULL,
        {membership}_inserted_at TIMESTAMP(0) NOT NULL,
        {membership}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {role}_role (
        {role}_name        TEXT NOT NULL,
        {role}_label       TEXT,
        {role}_rank        INTEGER NOT NULL,
        {role}_enabled     BOOLEAN DEFAULT true,
        {role}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {role}_org_id      UUID NOT NULL,
        {role}_inserted_at TIMESTAMP(0) NOT NULL,
        {role}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {api_key}_api_key (
        {api_key}_token_digest  TEXT NOT NULL,
        {api_key}_plane         TEXT NOT NULL DEFAULT 'tenant',
        {api_key}_scopes        JSONB DEFAULT '{}'::jsonb,
        {api_key}_minter_role   TEXT,
        {api_key}_expires_at    TIMESTAMP(0),
        {api_key}_last_used_at  TIMESTAMP(0),
        {api_key}_revoked_at    TIMESTAMP(0),
        {api_key}_membership_id UUID REFERENCES {membership}_membership ({membership}_id),
        {api_key}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {api_key}_org_id        UUID NOT NULL,
        {api_key}_inserted_at   TIMESTAMP(0) NOT NULL,
        {api_key}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {invitation}_invitation (
        {invitation}_role         TEXT DEFAULT 'member',
        {invitation}_status       TEXT DEFAULT 'pending',
        {invitation}_token_digest TEXT,
        {invitation}_email        TEXT,
        {invitation}_email_bidx   TEXT,
        {invitation}_expires_at   TIMESTAMP(0),
        {invitation}_accepted_at  TIMESTAMP(0),
        {invitation}_revoked_at   TIMESTAMP(0),
        {invitation}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {invitation}_org_id       UUID NOT NULL,
        {invitation}_inserted_at  TIMESTAMP(0) NOT NULL,
        {invitation}_updated_at   TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {credential}_credential (
        {credential}_email_bidx            TEXT NOT NULL,
        {credential}_password_hash         TEXT,
        {credential}_hash_scheme           TEXT,
        {credential}_verified_at           TIMESTAMP(0),
        pii_{credential}_totp_secret       TEXT,
        pii_{credential}_recovery_codes    TEXT,
        {credential}_totp_enabled_at       TIMESTAMP(0),
        {credential}_totp_last_verified_at TIMESTAMP(0),
        {credential}_id                    UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {credential}_org_id                UUID,
        {credential}_inserted_at           TIMESTAMP(0) NOT NULL,
        {credential}_updated_at            TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {auth_token}_auth_token (
        {auth_token}_token_digest  TEXT NOT NULL,
        {auth_token}_context       TEXT NOT NULL,
        {auth_token}_sent_to_bidx  TEXT,
        {auth_token}_expires_at    TIMESTAMP(0) NOT NULL,
        {auth_token}_consumed_at   TIMESTAMP(0),
        {auth_token}_credential_id UUID NOT NULL REFERENCES {credential}_credential ({credential}_id),
        {auth_token}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {auth_token}_org_id        UUID,
        {auth_token}_inserted_at   TIMESTAMP NOT NULL,
        {auth_token}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {session}_session (
        {session}_token_digest  TEXT NOT NULL,
        {session}_last_seen_at  TIMESTAMP(0),
        {session}_expires_at    TIMESTAMP(0) NOT NULL,
        {session}_revoked_at    TIMESTAMP(0),
        {session}_device_label  TEXT,
        {session}_credential_id UUID NOT NULL REFERENCES {credential}_credential ({credential}_id),
        {session}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {session}_org_id        UUID,
        {session}_inserted_at   TIMESTAMP NOT NULL,
        {session}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {user_identity}_user_identity (
        {user_identity}_provider      TEXT NOT NULL,
        {user_identity}_provider_uid  TEXT NOT NULL,
        {user_identity}_linked_at     TIMESTAMP(0) NOT NULL,
        {user_identity}_credential_id UUID NOT NULL REFERENCES {credential}_credential ({credential}_id),
        {user_identity}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {user_identity}_org_id        UUID,
        {user_identity}_inserted_at   TIMESTAMP(0) NOT NULL,
        {user_identity}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {login_failure}_login_failure (
        {login_failure}_key_kind          TEXT NOT NULL,
        {login_failure}_key_value         TEXT NOT NULL,
        {login_failure}_failure_count     INTEGER NOT NULL DEFAULT 1,
        {login_failure}_window_started_at TIMESTAMP NOT NULL,
        {login_failure}_last_failed_at    TIMESTAMP NOT NULL,
        {login_failure}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {login_failure}_org_id            UUID,
        {login_failure}_inserted_at       TIMESTAMP(0) NOT NULL,
        {login_failure}_updated_at        TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}, as in V02. The unique ones are what sign-in and the API key lookup rest on:
  # an app that lacks one is refused, never converged. `also:` is the name the generator of an app gives the index since 2026-11.
  @indexes [
    identity: [
      {:user, ~w(org_id id), "org_id_idx", late: true},
      {:membership, ~w(org_id id), "org_id_idx", late: true},
      {:role, ~w(org_id id), "org_id_idx", late: true},
      {:api_key, ~w(token_digest), "token_digest_uidx", unique: true, also: "{api_key}_token_digest_index"},
      {:api_key, ~w(org_id id), "org_id_idx", late: true},
      {:invitation, ~w(token_digest), "{invitation}_token_digest_index", unique: true},
      {:invitation, ~w(org_id id), "org_id_idx", late: true},
      {:credential, ~w(email_bidx), "{credential}_email_bidx_index", unique: true},
      {:auth_token, ~w(token_digest), "{auth_token}_token_digest_index", unique: true},
      {:session, ~w(token_digest), "{session}_token_digest_index", unique: true},
      {:user_identity, ~w(provider provider_uid), "{user_identity}_provider_{user_identity}_provider_uid_index", unique: true},
      {:login_failure, ~w(key_kind key_value), "{login_failure}_key_kind_{login_failure}_key_value_index", unique: true}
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
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(3), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Identity under the app's names, and builds missing lookup indexes: writes to each table wait while its index is built",
        "the database default of a file's status becomes 'quarantined'"
      ]
    }
  end

  @impl true
  def needed?, do: (@suites ++ @files) |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    moves = for {group, suite} <- @suites |> SuiteMove.listed() |> SuiteMove.unrecorded(repo, component), do: {group, SuiteMove.tables(suite)}
    moves ++ for {_group, suite} <- SuiteMove.listed(@files), status_default(repo, suite) == @active, do: {:file_status, [file_table(suite)]}
  end

  @impl true
  def plan(_ctx, :file_status) do
    suite = @files[:primitives]
    difference = %{table: file_table(suite), kind: :column, name: status_column(suite), expected: %{"default" => @quarantined}, actual: %{"default" => @active}}
    {:converge, %{name: "file_status_default", fingerprint: &match?([_], &1), converge: fn _ctx -> [set_default_sql(suite, @quarantined)] end}, [difference], []}
  end

  def plan(ctx, group), do: SuiteMove.plan(ctx, {group, Keyword.fetch!(@suites, group)}, __MODULE__)

  @impl true
  def up(%Ctx{} = ctx) do
    result = SuiteMove.up(ctx, SuiteMove.listed(@suites), __MODULE__)
    for {_group, suite} <- SuiteMove.listed(@files), status_default(ctx.repo, suite) == @active, do: set_default(suite, @quarantined)
    result
  end

  @impl true
  def down(%Ctx{} = ctx) do
    # by the record, not by the list: an app that stopped listing the suite still rolls back what the step did
    for {_group, suite} <- @files -- SuiteMove.unrecorded(@files, ctx.repo, ctx.component), status_default(ctx.repo, suite) == @quarantined, do: set_default(suite, @active)
    SuiteMove.down(ctx, @suites)
  end

  # ---------------------------------------------------------------------------
  # The status of a file

  defp file_table(suite), do: suite |> Names.resource_module(:file) |> Samen.Catalog.table_name()
  defp status_column(suite), do: suite.__samen_suite__().prefixes.file <> "_status"

  # nil for an app whose file table is still to be made: version 2 makes it, in the same run
  defp status_default(repo, suite) do
    table = file_table(suite)
    if MapSet.member?(Introspect.table_names(repo), table), do: get_in(Introspect.table(repo, table), ["columns", status_column(suite), "default"])
  end

  defp set_default(suite, default) do
    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")
    Ecto.Migration.execute(set_default_sql(suite, default))
  end

  defp set_default_sql(suite, default), do: "ALTER TABLE #{file_table(suite)} ALTER COLUMN #{status_column(suite)} SET DEFAULT #{default}"
end
