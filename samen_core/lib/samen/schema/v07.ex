defmodule Samen.Schema.V07 do
  @moduledoc false
  # The step of the `samen` schema that moves the tables of five suites (ADR-058): Crm, SalesOps, Marketing, Outreach and Mailbox.
  # `Samen.Schema.SuiteMove` says what a step does with a suite.
  #
  # Each suite is moved only in an app that lists it in `config :samen_core, :host_domains`. An app that lists none of them does not need
  # this step, and nothing asks it for a migration. A suite an app lists later is moved by a new delegate migration of the same version.
  #
  # A converted lead refers to its contact and its deal, and a sequence writes to contacts: SalesOps and Outreach are refused in an app
  # that does not list Crm. A value is an amount with its currency in one column, so the step makes the database type
  # `money_with_currency` where it is missing.
  #
  # Every name is written by role (`{person}_display_name`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.SuiteMove

  # Crm first: the leads refer to its tables
  @suites [
    crm: Samen.Scopes.Crm,
    sales_ops: Samen.Scopes.SalesOps,
    marketing: Samen.Scopes.Marketing,
    outreach: Samen.Scopes.Outreach,
    mailbox: Samen.Scopes.Mailbox
  ]

  @tables [
    crm: [
      """
      CREATE TABLE {company}_company (
        {company}_name        TEXT NOT NULL,
        {company}_domain      TEXT,
        {company}_industry    TEXT,
        {company}_size        TEXT,
        {company}_website     TEXT,
        {company}_notes       TEXT,
        {company}_custom      JSONB DEFAULT '{}'::jsonb,
        {company}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {company}_org_id      UUID NOT NULL,
        {company}_inserted_at TIMESTAMP(0) NOT NULL,
        {company}_updated_at  TIMESTAMP(0) NOT NULL,
        {company}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {person}_person (
        {person}_display_name TEXT,
        {person}_full_name    TEXT,
        {person}_emails       TEXT,
        {person}_phones       TEXT,
        {person}_job_title    TEXT,
        {person}_custom       JSONB DEFAULT '{}'::jsonb,
        {person}_company_id   UUID REFERENCES {company}_company ({company}_id),
        {person}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {person}_org_id       UUID NOT NULL,
        {person}_inserted_at  TIMESTAMP(0) NOT NULL,
        {person}_updated_at   TIMESTAMP(0) NOT NULL,
        {person}_archived_at  TIMESTAMP
      )
      """,
      """
      CREATE TABLE {pipeline}_pipeline (
        {pipeline}_name        TEXT NOT NULL,
        {pipeline}_label       TEXT,
        {pipeline}_stage_order INTEGER DEFAULT 0,
        {pipeline}_enabled     BOOLEAN DEFAULT true,
        {pipeline}_stage_type  TEXT DEFAULT 'open',
        {pipeline}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {pipeline}_org_id      UUID NOT NULL,
        {pipeline}_inserted_at TIMESTAMP(0) NOT NULL,
        {pipeline}_updated_at  TIMESTAMP(0) NOT NULL,
        {pipeline}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {opportunity}_opportunity (
        {opportunity}_name        TEXT NOT NULL,
        {opportunity}_probability INTEGER DEFAULT 0,
        {opportunity}_status      TEXT DEFAULT 'open',
        {opportunity}_close_date  DATE,
        {opportunity}_notes       TEXT,
        {opportunity}_custom      JSONB DEFAULT '{}'::jsonb,
        {opportunity}_company_id  UUID REFERENCES {company}_company ({company}_id),
        {opportunity}_pipeline_id UUID REFERENCES {pipeline}_pipeline ({pipeline}_id),
        {opportunity}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {opportunity}_org_id      UUID NOT NULL,
        {opportunity}_inserted_at TIMESTAMP(0) NOT NULL,
        {opportunity}_updated_at  TIMESTAMP(0) NOT NULL,
        {opportunity}_value       money_with_currency,
        {opportunity}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {attachment}_attachment (
        {attachment}_file_name      TEXT NOT NULL,
        {attachment}_content_type   TEXT,
        {attachment}_size_bytes     INTEGER,
        {attachment}_storage_key    TEXT,
        {attachment}_company_id     UUID REFERENCES {company}_company ({company}_id),
        {attachment}_person_id      UUID REFERENCES {person}_person ({person}_id),
        {attachment}_opportunity_id UUID REFERENCES {opportunity}_opportunity ({opportunity}_id),
        {attachment}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {attachment}_org_id         UUID NOT NULL,
        {attachment}_inserted_at    TIMESTAMP(0) NOT NULL,
        {attachment}_updated_at     TIMESTAMP(0) NOT NULL,
        {attachment}_archived_at    TIMESTAMP
      )
      """
    ],
    sales_ops: [
      """
      CREATE TABLE {vendor}_vendor (
        {vendor}_name           TEXT NOT NULL,
        {vendor}_website        TEXT,
        {vendor}_status         TEXT DEFAULT 'active',
        {vendor}_notes          TEXT,
        {vendor}_custom         JSONB DEFAULT '{}'::jsonb,
        {vendor}_contact_name   TEXT,
        {vendor}_contact_emails TEXT,
        {vendor}_contact_phones TEXT,
        {vendor}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {vendor}_org_id         UUID NOT NULL,
        {vendor}_inserted_at    TIMESTAMP(0) NOT NULL,
        {vendor}_updated_at     TIMESTAMP(0) NOT NULL,
        {vendor}_archived_at    TIMESTAMP
      )
      """,
      """
      CREATE TABLE {lead}_lead (
        {lead}_full_name                TEXT,
        {lead}_emails                   TEXT,
        {lead}_phones                   TEXT,
        {lead}_company_name             TEXT,
        {lead}_source                   TEXT DEFAULT 'other',
        {lead}_status                   TEXT DEFAULT 'new',
        {lead}_value                    money_with_currency,
        {lead}_notes                    TEXT,
        {lead}_custom                   JSONB DEFAULT '{}'::jsonb,
        {lead}_converted_at             TIMESTAMP,
        {lead}_converted_person_id      UUID REFERENCES {person}_person ({person}_id),
        {lead}_converted_opportunity_id UUID REFERENCES {opportunity}_opportunity ({opportunity}_id),
        {lead}_id                       UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {lead}_org_id                   UUID NOT NULL,
        {lead}_inserted_at              TIMESTAMP(0) NOT NULL,
        {lead}_updated_at               TIMESTAMP(0) NOT NULL,
        {lead}_archived_at              TIMESTAMP
      )
      """
    ],
    marketing: [
      """
      CREATE TABLE {segment}_segment (
        {segment}_name             TEXT NOT NULL,
        {segment}_description      TEXT,
        {segment}_filter_criteria  JSONB DEFAULT '{}'::jsonb,
        {segment}_subscriber_count INTEGER DEFAULT 0,
        {segment}_custom           JSONB DEFAULT '{}'::jsonb,
        {segment}_id               UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {segment}_org_id           UUID NOT NULL,
        {segment}_inserted_at      TIMESTAMP(0) NOT NULL,
        {segment}_updated_at       TIMESTAMP(0) NOT NULL,
        {segment}_archived_at      TIMESTAMP
      )
      """,
      """
      CREATE TABLE {subscriber}_subscriber (
        {subscriber}_status      TEXT DEFAULT 'active',
        {subscriber}_consent_at  TIMESTAMP(0),
        {subscriber}_source      TEXT,
        {subscriber}_custom      JSONB DEFAULT '{}'::jsonb,
        pii_{subscriber}_email   TEXT,
        {subscriber}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {subscriber}_org_id      UUID NOT NULL,
        {subscriber}_inserted_at TIMESTAMP(0) NOT NULL,
        {subscriber}_updated_at  TIMESTAMP(0) NOT NULL,
        {subscriber}_archived_at TIMESTAMP
      )
      """,
      """
      CREATE TABLE {template}_template (
        {template}_name         TEXT NOT NULL,
        {template}_subject_line TEXT NOT NULL,
        {template}_body_html    TEXT,
        {template}_body_text    TEXT,
        {template}_from_name    TEXT,
        {template}_from_address TEXT,
        {template}_enabled      BOOLEAN DEFAULT true,
        {template}_custom       JSONB DEFAULT '{}'::jsonb,
        {template}_id           UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {template}_org_id       UUID NOT NULL,
        {template}_inserted_at  TIMESTAMP(0) NOT NULL,
        {template}_updated_at   TIMESTAMP(0) NOT NULL,
        {template}_archived_at  TIMESTAMP
      )
      """,
      """
      CREATE TABLE {campaign}_campaign (
        {campaign}_name             TEXT NOT NULL,
        {campaign}_description      TEXT,
        {campaign}_status           TEXT DEFAULT 'draft',
        {campaign}_scheduled_at     TIMESTAMP(0),
        {campaign}_sent_at          TIMESTAMP(0),
        {campaign}_custom           JSONB DEFAULT '{}'::jsonb,
        {campaign}_id               UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {campaign}_org_id           UUID NOT NULL,
        {campaign}_inserted_at      TIMESTAMP(0) NOT NULL,
        {campaign}_updated_at       TIMESTAMP(0) NOT NULL,
        {campaign}_archived_at      TIMESTAMP,
        {campaign}_run              INTEGER NOT NULL DEFAULT 0,
        {campaign}_started_at       TIMESTAMP(0),
        {campaign}_audience_after   UUID,
        {campaign}_audience_read_at TIMESTAMP(0),
        {campaign}_failure_reason   TEXT,
        {campaign}_template_id      UUID REFERENCES {template}_template ({template}_id),
        {campaign}_segment_id       UUID REFERENCES {segment}_segment ({segment}_id)
      )
      """,
      """
      CREATE TABLE {send}_send (
        {send}_status              TEXT DEFAULT 'queued',
        {send}_queued_at           TIMESTAMP(0),
        {send}_sent_at             TIMESTAMP(0),
        {send}_idempotency_key     TEXT,
        {send}_custom              JSONB DEFAULT '{}'::jsonb,
        {send}_subscriber_id       UUID REFERENCES {subscriber}_subscriber ({subscriber}_id),
        {send}_campaign_id         UUID REFERENCES {campaign}_campaign ({campaign}_id),
        {send}_template_id         UUID REFERENCES {template}_template ({template}_id),
        {send}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {send}_org_id              UUID NOT NULL,
        {send}_inserted_at         TIMESTAMP(0) NOT NULL,
        {send}_updated_at          TIMESTAMP(0) NOT NULL,
        {send}_provider_message_id TEXT,
        {send}_run                 INTEGER,
        {send}_taken_at            TIMESTAMP(0),
        {send}_reason              TEXT
      )
      """,
      """
      CREATE TABLE {email_event}_email_event (
        {email_event}_event_type    TEXT NOT NULL,
        {email_event}_occurred_at   TIMESTAMP(0),
        {email_event}_metadata      JSONB DEFAULT '{}'::jsonb,
        {email_event}_send_id       UUID REFERENCES {send}_send ({send}_id),
        {email_event}_subscriber_id UUID REFERENCES {subscriber}_subscriber ({subscriber}_id),
        {email_event}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {email_event}_org_id        UUID NOT NULL,
        {email_event}_inserted_at   TIMESTAMP(0) NOT NULL,
        {email_event}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {suppression}_suppression (
        {suppression}_reason        TEXT NOT NULL,
        {suppression}_active        BOOLEAN DEFAULT true,
        {suppression}_suppressed_at TIMESTAMP(0),
        {suppression}_notes         TEXT,
        {suppression}_subscriber_id UUID REFERENCES {subscriber}_subscriber ({subscriber}_id),
        {suppression}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {suppression}_org_id        UUID NOT NULL,
        {suppression}_inserted_at   TIMESTAMP(0) NOT NULL,
        {suppression}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {consent_event}_consent_event (
        {consent_event}_subscriber_id UUID NOT NULL,
        {consent_event}_event         TEXT NOT NULL,
        {consent_event}_source        TEXT,
        {consent_event}_purpose       TEXT DEFAULT 'marketing',
        {consent_event}_subject_hash  TEXT,
        {consent_event}_occurred_at   TIMESTAMP NOT NULL,
        {consent_event}_id            UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {consent_event}_org_id        UUID NOT NULL,
        {consent_event}_inserted_at   TIMESTAMP(0) NOT NULL,
        {consent_event}_updated_at    TIMESTAMP(0) NOT NULL
      )
      """
    ],
    outreach: [
      """
      CREATE TABLE {sequence}_sequence (
        {sequence}_name        TEXT NOT NULL,
        {sequence}_status      TEXT NOT NULL DEFAULT 'draft',
        {sequence}_steps       JSONB DEFAULT '[]'::jsonb,
        {sequence}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {sequence}_org_id      UUID NOT NULL,
        {sequence}_inserted_at TIMESTAMP(0) NOT NULL,
        {sequence}_updated_at  TIMESTAMP(0) NOT NULL,
        {sequence}_workflow_id UUID
      )
      """,
      """
      CREATE TABLE {enrollment}_enrollment (
        {enrollment}_person_id       UUID NOT NULL,
        {enrollment}_status          TEXT NOT NULL DEFAULT 'active',
        {enrollment}_current_step    INTEGER NOT NULL DEFAULT 0,
        {enrollment}_next_send_at    TIMESTAMP(0),
        {enrollment}_paused_reason   TEXT,
        {enrollment}_enrolled_at     TIMESTAMP,
        {enrollment}_completed_at    TIMESTAMP(0),
        {enrollment}_reply_cutoff_at TIMESTAMP,
        {enrollment}_sequence_id     UUID NOT NULL REFERENCES {sequence}_sequence ({sequence}_id),
        {enrollment}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {enrollment}_org_id          UUID NOT NULL,
        {enrollment}_inserted_at     TIMESTAMP(0) NOT NULL,
        {enrollment}_updated_at      TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {step_send}_step_send (
        {step_send}_step_index          INTEGER NOT NULL,
        {step_send}_status              TEXT NOT NULL DEFAULT 'queued',
        {step_send}_queued_at           TIMESTAMP(0),
        {step_send}_sent_at             TIMESTAMP(0),
        {step_send}_provider_message_id TEXT,
        {step_send}_custom              JSONB DEFAULT '{}'::jsonb,
        {step_send}_enrollment_id       UUID REFERENCES {enrollment}_enrollment ({enrollment}_id),
        {step_send}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {step_send}_org_id              UUID NOT NULL,
        {step_send}_inserted_at         TIMESTAMP(0) NOT NULL,
        {step_send}_updated_at          TIMESTAMP(0) NOT NULL,
        {step_send}_reason              TEXT,
        {step_send}_taken_at            TIMESTAMP(0),
        {step_send}_run_id              UUID,
        {step_send}_visit               INTEGER,
        {step_send}_person_id           UUID
      )
      """
    ],
    mailbox: [
      """
      CREATE TABLE {connection}_connection (
        {connection}_user_id             UUID NOT NULL,
        {connection}_provider            TEXT NOT NULL,
        {connection}_external_account_id TEXT,
        {connection}_cursor              TEXT,
        {connection}_status              TEXT NOT NULL DEFAULT 'disconnected',
        {connection}_connected_at        TIMESTAMP(0),
        {connection}_last_synced_at      TIMESTAMP(0),
        {connection}_last_error          TEXT,
        pii_{connection}_address         TEXT,
        {connection}_id                  UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {connection}_org_id              UUID NOT NULL,
        {connection}_inserted_at         TIMESTAMP(0) NOT NULL,
        {connection}_updated_at          TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {mail_message}_mail_message (
        {mail_message}_direction                TEXT NOT NULL DEFAULT 'inbound',
        {mail_message}_external_id              TEXT,
        {mail_message}_thread_key               TEXT,
        {mail_message}_occurred_at              TIMESTAMP(0),
        {mail_message}_subject_key              TEXT,
        {mail_message}_subject_id               UUID,
        {mail_message}_company_id               UUID,
        pii_{mail_message}_subject              TEXT,
        pii_{mail_message}_body                 TEXT,
        pii_{mail_message}_counterparty_address TEXT,
        {mail_message}_connection_id            UUID REFERENCES {connection}_connection ({connection}_id),
        {mail_message}_id                       UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {mail_message}_org_id                   UUID NOT NULL,
        {mail_message}_inserted_at              TIMESTAMP(0) NOT NULL,
        {mail_message}_updated_at               TIMESTAMP(0) NOT NULL,
        {mail_message}_ingested_at              TIMESTAMP NOT NULL
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}, as in V02. The ones a page of rows is read by are `late: true`: deployed apps
  # got them in a migration of their own after the tables, or not at all.
  @indexes [
    crm: [
      {:company, ~w(org_id name id), "org_name_id_idx", late: true},
      {:person, ~w(org_id display_name id), "org_display_name_id_idx", late: true},
      {:pipeline, ~w(org_id id), "org_id_idx", late: true},
      {:opportunity, ~w(org_id id), "org_id_idx", late: true},
      {:attachment, ~w(org_id id), "org_id_idx", late: true}
    ],
    sales_ops: [
      {:vendor, ~w(org_id), "{vendor}_org_id_index", []},
      {:vendor, ~w(org_id id), "org_id_idx", late: true},
      {:lead, ~w(org_id), "{lead}_org_id_index", []},
      {:lead, ~w(org_id id), "org_id_idx", late: true}
    ],
    marketing: [
      {:segment, ~w(org_id name id), "org_name_id_idx", late: true},
      {:subscriber, ~w(org_id id), "org_id_idx", late: true},
      {:template, ~w(org_id id), "org_id_idx", late: true},
      {:campaign, ~w(org_id name id), "org_name_id_idx", late: true},
      {:send, ~w(campaign_id subscriber_id), "campaign_recipient_index", unique: true},
      {:send, ~w(campaign_id id), "queued_index", where: "{send}_status = 'queued'"},
      {:send, ~w(org_id id), "org_id_idx", late: true},
      {:email_event, ~w(org_id id), "org_id_idx", late: true},
      {:suppression, ~w(org_id id), "org_id_idx", late: true},
      {:consent_event, ~w(org_id id), "org_id_idx", late: true}
    ],
    outreach: [
      {:sequence, ~w(org_id), "{sequence}_org_id_index", []},
      {:sequence, ~w(workflow_id), "workflow_index", unique: true},
      {:sequence, ~w(org_id id), "org_id_idx", late: true},
      {:enrollment, ~w(org_id), "{enrollment}_org_id_index", []},
      {:enrollment, ~w(org_id person_id), "{enrollment}_org_id_{enrollment}_person_id_index", []},
      {:enrollment, ~w(status next_send_at), "due_scan_idx", []},
      {:enrollment, ~w(org_id id), "org_id_idx", late: true},
      {:step_send, ~w(org_id), "{step_send}_org_id_index", []},
      {:step_send, ~w(provider_message_id), "{step_send}_provider_message_id_index", []},
      {:step_send, ~w(org_id taken_at), "taken_index", []},
      {:step_send, ~w(org_id enrollment_id), "{step_send}_org_id_{step_send}_enrollment_id_index", []},
      {:step_send, ~w(enrollment_id step_index), "enrollment_step_idx", []},
      {:step_send, ~w(run_id visit), "run_index", unique: true},
      {:step_send, ~w(org_id id), "org_id_idx", late: true}
    ],
    mailbox: [
      {:connection, ~w(org_id), "{connection}_org_id_index", []},
      {:connection, ~w(org_id user_id), "{connection}_org_id_{connection}_user_id_index", []},
      {:connection, ~w(org_id id), "org_id_idx", late: true},
      {:mail_message, ~w(org_id), "{mail_message}_org_id_index", []},
      # Postgres cuts a name after 63 characters, and this is what it leaves
      {:mail_message, ~w(org_id subject_key subject_id), "{mail_message}_org_id_{mail_message}_subject_key_{mail_message}_subject_id_inde", []},
      {:mail_message, ~w(org_id company_id), "{mail_message}_org_id_{mail_message}_company_id_index", []},
      {:mail_message, ~w(org_id external_id), "org_external_id_index", unique: true},
      {:mail_message, ~w(org_id id), "org_id_idx", late: true}
    ]
  ]

  # what the values of deals and leads are stored as; an app that has the type keeps its own
  @money """
  DO $$ BEGIN
    IF to_regtype('money_with_currency') IS NULL THEN CREATE TYPE money_with_currency AS (currency_code VARCHAR, amount NUMERIC); END IF;
  END $$
  """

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
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(7), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Crm, SalesOps, Marketing, Outreach and Mailbox under the app's names",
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
  def up(ctx) do
    suites = SuiteMove.listed(@suites)
    if SuiteMove.unrecorded(suites, ctx.repo, ctx.component) != [], do: Ecto.Migration.execute(@money)
    SuiteMove.up(ctx, suites, __MODULE__)
  end

  @impl true
  def down(ctx), do: SuiteMove.down(ctx, @suites)
end
