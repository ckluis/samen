defmodule Samen.Schema.V05 do
  @moduledoc false
  # Step 5 of the `samen` schema (ADR-058), for an app that lists the suite Support (`Samen.Scopes.Support`): service levels, tickets,
  # conversations, agents, messages, macros, survey answers, and the links of the surveys.
  #
  # `Samen.Schema.SuiteMove` takes over the tables or makes them. An app that had them twice, for its organisations and for its operator,
  # gets one set: the operator's rows move into the organisations' tables (`Samen.Schema.SuiteMerge`).
  #
  # An app that does not list Support does not need this step, and nothing asks it for a migration.
  #
  # Every name is written by role (`{ticket}_status`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Ctx, SuiteMove}

  @suites [support: Samen.Scopes.Support]

  @tables [
    support: [
      """
      CREATE TABLE {sla}_sla (
        {sla}_name                   TEXT NOT NULL,
        {sla}_label                  TEXT,
        {sla}_first_response_minutes INTEGER DEFAULT 60,
        {sla}_resolve_minutes        INTEGER DEFAULT 480,
        {sla}_priority               TEXT DEFAULT 'normal',
        {sla}_enabled                BOOLEAN DEFAULT true,
        {sla}_archived_at            TIMESTAMP,
        {sla}_id                     UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {sla}_org_id                 UUID NOT NULL,
        {sla}_inserted_at            TIMESTAMP(0) NOT NULL,
        {sla}_updated_at             TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {ticket}_ticket (
        {ticket}_subject       TEXT NOT NULL,
        {ticket}_status        TEXT DEFAULT 'open',
        {ticket}_priority      TEXT DEFAULT 'normal',
        {ticket}_sla_breach_at TIMESTAMP(0),
        {ticket}_breached      BOOLEAN NOT NULL DEFAULT false,
        {ticket}_resolved_at   TIMESTAMP(0),
        {ticket}_closed_at     TIMESTAMP(0),
        {ticket}_custom        JSONB DEFAULT '{}'::jsonb,
        {ticket}_external_id   TEXT,
        {ticket}_archived_at   TIMESTAMP,
        {ticket}_sla_id        UUID CONSTRAINT {ticket}_ticket_{ticket}_sla_id_fkey REFERENCES {sla}_sla ({sla}_id),
        {ticket}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {ticket}_org_id        UUID NOT NULL,
        {ticket}_inserted_at   TIMESTAMP(0) NOT NULL,
        {ticket}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {conversation}_conversation (
        {conversation}_channel     TEXT DEFAULT 'email',
        {conversation}_status      TEXT DEFAULT 'open',
        {conversation}_subject     TEXT,
        {conversation}_archived_at TIMESTAMP,
        {conversation}_ticket_id   UUID NOT NULL CONSTRAINT {conversation}_conversation_{conversation}_ticket_id_fkey REFERENCES {ticket}_ticket ({ticket}_id),
        {conversation}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {conversation}_org_id      UUID NOT NULL,
        {conversation}_inserted_at TIMESTAMP(0) NOT NULL,
        {conversation}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {agent}_agent (
        {agent}_handle      TEXT,
        {agent}_status      TEXT DEFAULT 'active',
        {agent}_role        TEXT DEFAULT 'agent',
        {agent}_external_id TEXT,
        {agent}_timezone    TEXT,
        {agent}_custom      JSONB DEFAULT '{}'::jsonb,
        {agent}_archived_at TIMESTAMP,
        {agent}_full_name   TEXT,
        pii_{agent}_email   TEXT,
        {agent}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {agent}_org_id      UUID NOT NULL,
        {agent}_inserted_at TIMESTAMP(0) NOT NULL,
        {agent}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {message}_message (
        {message}_sender_type     TEXT DEFAULT 'customer',
        {message}_sender_id       UUID,
        {message}_message_type    TEXT DEFAULT 'reply',
        {message}_attachments     TEXT[] DEFAULT ARRAY[]::text[],
        {message}_created_via     TEXT DEFAULT 'web',
        {message}_archived_at     TIMESTAMP,
        pii_{message}_body        TEXT,
        {message}_conversation_id UUID NOT NULL CONSTRAINT {message}_message_{message}_conversation_id_fkey REFERENCES {conversation}_conversation ({conversation}_id),
        {message}_agent_id        UUID CONSTRAINT {message}_message_{message}_agent_id_fkey REFERENCES {agent}_agent ({agent}_id),
        {message}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {message}_org_id          UUID NOT NULL,
        {message}_inserted_at     TIMESTAMP(0) NOT NULL,
        {message}_updated_at      TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {macro}_macro (
        {macro}_name          TEXT NOT NULL,
        {macro}_description   TEXT,
        {macro}_body_template TEXT,
        {macro}_tags          TEXT[] DEFAULT ARRAY[]::text[],
        {macro}_enabled       BOOLEAN DEFAULT true,
        {macro}_category      TEXT,
        {macro}_archived_at   TIMESTAMP,
        {macro}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {macro}_org_id        UUID NOT NULL,
        {macro}_inserted_at   TIMESTAMP(0) NOT NULL,
        {macro}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {csat}_csat (
        {csat}_score        INTEGER NOT NULL,
        {csat}_comments     TEXT,
        {csat}_channel      TEXT DEFAULT 'email',
        {csat}_responded_at TIMESTAMP(0),
        {csat}_ticket_id    UUID NOT NULL CONSTRAINT {csat}_csat_{csat}_ticket_id_fkey REFERENCES {ticket}_ticket ({ticket}_id),
        {csat}_agent_id     UUID CONSTRAINT {csat}_csat_{csat}_agent_id_fkey REFERENCES {agent}_agent ({agent}_id),
        {csat}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {csat}_org_id       UUID NOT NULL,
        {csat}_inserted_at  TIMESTAMP(0) NOT NULL,
        {csat}_updated_at   TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {csat_survey_token}_csat_survey_token (
        {csat_survey_token}_token_digest TEXT NOT NULL,
        {csat_survey_token}_expires_at   TIMESTAMP(0) NOT NULL,
        {csat_survey_token}_consumed_at  TIMESTAMP(0),
        {csat_survey_token}_sent_at      TIMESTAMP(0),
        {csat_survey_token}_ticket_id    UUID NOT NULL CONSTRAINT {csat_survey_token}_csat_survey_token_{csat_survey_token}_ticket_id_fkey REFERENCES {ticket}_ticket ({ticket}_id),
        {csat_survey_token}_agent_id     UUID CONSTRAINT {csat_survey_token}_csat_survey_token_{csat_survey_token}_agent_id_fkey REFERENCES {agent}_agent ({agent}_id),
        {csat_survey_token}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {csat_survey_token}_org_id       UUID NOT NULL,
        {csat_survey_token}_inserted_at  TIMESTAMP(0) NOT NULL,
        {csat_survey_token}_updated_at   TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}, as in V02. The unique one of the ticket keeps a chat that goes to the desk from
  # making two tickets; the step builds it where an app has it on one set of tables only, after it looked for two rows that share it.
  # An app that lacks the one of the survey link is refused: `mix samen.gen.csat_token_digest_unique` writes its migration.
  # So is one that has the plain index of before, alone or beside the unique one: that migration takes it away.
  @indexes [
    support: [
      {:sla, ~w(org_id id), "org_id_idx", late: true},
      {:ticket, ~w(org_id external_id), "chat_dedupe_idx", unique: true, late: true, where: "{ticket}_external_id IS NOT NULL"},
      {:ticket, ~w(sla_breach_at breached), "sla_breach_idx", late: true, where: "{ticket}_sla_breach_at IS NOT NULL AND {ticket}_breached = false"},
      {:ticket, ~w(org_id subject id), "org_subject_id_idx", late: true},
      {:conversation, ~w(org_id id), "org_id_idx", late: true},
      {:agent, ~w(org_id id), "org_id_idx", late: true},
      {:message, ~w(org_id inserted_at id), "org_inserted_at_id_idx", late: true},
      {:macro, ~w(org_id id), "org_id_idx", late: true},
      {:csat, ~w(org_id id), "org_id_idx", late: true},
      {:csat_survey_token, ~w(token_digest), "token_digest_uidx", unique: true, also: "digest_idx"}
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
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(5), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Support under the app's names, and builds missing indexes: writes to each table wait while its index is built",
        "moves the operator's desk into them when the app had the tables twice: the app is stopped while this runs"
      ]
    }
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component),
    do: for({group, suite} <- @suites |> SuiteMove.listed() |> SuiteMove.unrecorded(repo, component), do: {group, SuiteMove.tables(suite)})

  @impl true
  def plan(ctx, group), do: SuiteMove.plan(ctx, {group, Keyword.fetch!(@suites, group)}, __MODULE__)

  @impl true
  def up(%Ctx{} = ctx), do: SuiteMove.up(ctx, SuiteMove.listed(@suites), __MODULE__)

  # by the record, not by the list: an app that stopped listing the suite still rolls back what the step did
  @impl true
  def down(%Ctx{} = ctx), do: SuiteMove.down(ctx, @suites)
end
