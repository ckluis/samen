defmodule Samen.Schema.V04 do
  @moduledoc false
  # Step 4 of the `samen` schema (ADR-058), for an app that lists the suite Billing (`Samen.Scopes.Billing`): customers, subscriptions,
  # plans, prices, invoices, payments, usage, entitlements, and the two ledgers, of subscription changes and of usage.
  #
  #   * `Samen.Schema.SuiteMove` takes over the tables or makes them. An app that had them twice, for its organisations and for its operator,
  #     gets one set: the operator's rows move into the organisations' tables (`Samen.Schema.SuiteMerge`);
  #   * a customer gets the column that says which organisation an operator's customer stands for (`Samen.Schema.AccountLink`).
  #
  # An app that does not list Billing does not need this step, and nothing asks it for a migration.
  #
  # A price is an amount with its currency in one value, so the step makes the database type `money_with_currency` where it is missing.
  # `down/1` leaves the type: columns of the app may use it.
  #
  # Every name is written by role (`{customer}_status`): the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{AccountLink, Ctx, SuiteMove}

  @suites [billing: Samen.Scopes.Billing]

  @money """
  DO $$ BEGIN
    IF to_regtype('money_with_currency') IS NULL THEN CREATE TYPE money_with_currency AS (currency_code VARCHAR, amount NUMERIC); END IF;
  END $$
  """

  @tables [
    billing: [
      """
      CREATE TABLE {customer}_customer (
        {customer}_provider_customer_ref TEXT,
        {customer}_status                TEXT DEFAULT 'active',
        {customer}_currency              TEXT DEFAULT 'USD',
        {customer}_custom                JSONB DEFAULT '{}'::jsonb,
        pii_{customer}_billing_name      TEXT,
        pii_{customer}_billing_email     TEXT,
        {customer}_id                    UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {customer}_org_id                UUID NOT NULL,
        {customer}_inserted_at           TIMESTAMP(0) NOT NULL,
        {customer}_updated_at            TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {plan}_plan (
        {plan}_name              TEXT NOT NULL,
        {plan}_label             TEXT,
        {plan}_description       TEXT,
        {plan}_provider_plan_ref TEXT,
        {plan}_interval          TEXT DEFAULT 'monthly',
        {plan}_enabled           BOOLEAN DEFAULT true,
        {plan}_features          JSONB DEFAULT '{}'::jsonb,
        {plan}_custom            JSONB DEFAULT '{}'::jsonb,
        {plan}_archived_at       TIMESTAMP,
        {plan}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {plan}_org_id            UUID NOT NULL,
        {plan}_inserted_at       TIMESTAMP(0) NOT NULL,
        {plan}_updated_at        TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {price}_price (
        {price}_provider_price_ref TEXT,
        {price}_unit_amount        money_with_currency NOT NULL,
        {price}_interval           TEXT DEFAULT 'monthly',
        {price}_active             BOOLEAN DEFAULT true,
        {price}_custom             JSONB DEFAULT '{}'::jsonb,
        {price}_archived_at        TIMESTAMP,
        {price}_plan_id            UUID CONSTRAINT {price}_price_{price}_plan_id_fkey REFERENCES {plan}_plan ({plan}_id),
        {price}_id                 UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {price}_org_id             UUID NOT NULL,
        {price}_inserted_at        TIMESTAMP(0) NOT NULL,
        {price}_updated_at         TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {subscription}_subscription (
        {subscription}_provider_subscription_ref TEXT,
        {subscription}_status                    TEXT DEFAULT 'active',
        {subscription}_current_period_start      TIMESTAMP(0),
        {subscription}_current_period_end        TIMESTAMP(0),
        {subscription}_trial_end                 TIMESTAMP(0),
        {subscription}_cancel_at                 TIMESTAMP(0),
        {subscription}_cancelled_at              TIMESTAMP(0),
        {subscription}_custom                    JSONB DEFAULT '{}'::jsonb,
        {subscription}_customer_id               UUID CONSTRAINT {subscription}_subscription_{subscription}_customer_id_fkey REFERENCES {customer}_customer ({customer}_id),
        {subscription}_plan_id                   UUID CONSTRAINT {subscription}_subscription_{subscription}_plan_id_fkey REFERENCES {plan}_plan ({plan}_id),
        {subscription}_id                        UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {subscription}_org_id                    UUID NOT NULL,
        {subscription}_inserted_at               TIMESTAMP(0) NOT NULL,
        {subscription}_updated_at                TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {invoice}_invoice (
        {invoice}_provider_invoice_ref TEXT,
        {invoice}_status               TEXT DEFAULT 'draft',
        {invoice}_amount_due_cents     INTEGER DEFAULT 0,
        {invoice}_amount_paid_cents    INTEGER DEFAULT 0,
        {invoice}_currency             TEXT DEFAULT 'USD',
        {invoice}_period_start         TIMESTAMP(0),
        {invoice}_period_end           TIMESTAMP(0),
        {invoice}_due_date             TIMESTAMP(0),
        {invoice}_paid_at              TIMESTAMP(0),
        {invoice}_line_items           JSONB[] DEFAULT ARRAY[]::jsonb[],
        {invoice}_tax_amount_cents     INTEGER,
        {invoice}_tax_lines            JSONB[] DEFAULT ARRAY[]::jsonb[],
        {invoice}_hosted_invoice_url   TEXT,
        {invoice}_hosted_receipt_url   TEXT,
        {invoice}_last_event_id        TEXT,
        {invoice}_custom               JSONB DEFAULT '{}'::jsonb,
        {invoice}_customer_id          UUID CONSTRAINT {invoice}_invoice_{invoice}_customer_id_fkey REFERENCES {customer}_customer ({customer}_id),
        {invoice}_subscription_id      UUID CONSTRAINT {invoice}_invoice_{invoice}_subscription_id_fkey REFERENCES {subscription}_subscription ({subscription}_id),
        {invoice}_id                   UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {invoice}_org_id               UUID NOT NULL,
        {invoice}_inserted_at          TIMESTAMP(0) NOT NULL,
        {invoice}_updated_at           TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {payment}_payment (
        {payment}_provider_payment_ref TEXT,
        {payment}_status               TEXT DEFAULT 'pending',
        {payment}_amount_cents         INTEGER NOT NULL,
        {payment}_currency             TEXT DEFAULT 'USD',
        {payment}_payment_method_type  TEXT DEFAULT 'card',
        {payment}_last4                TEXT,
        {payment}_paid_at              TIMESTAMP(0),
        {payment}_failure_code         TEXT,
        {payment}_custom               JSONB DEFAULT '{}'::jsonb,
        {payment}_invoice_id           UUID CONSTRAINT {payment}_payment_{payment}_invoice_id_fkey REFERENCES {invoice}_invoice ({invoice}_id),
        {payment}_customer_id          UUID CONSTRAINT {payment}_payment_{payment}_customer_id_fkey REFERENCES {customer}_customer ({customer}_id),
        {payment}_id                   UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {payment}_org_id               UUID NOT NULL,
        {payment}_inserted_at          TIMESTAMP(0) NOT NULL,
        {payment}_updated_at           TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {usage}_usage (
        {usage}_metric            TEXT NOT NULL,
        {usage}_quantity          INTEGER DEFAULT 0,
        {usage}_period_start      TIMESTAMP(0),
        {usage}_period_end        TIMESTAMP(0),
        {usage}_reported_at       TIMESTAMP(0),
        {usage}_reported_quantity INTEGER NOT NULL DEFAULT 0,
        {usage}_subscription_id   UUID CONSTRAINT {usage}_usage_{usage}_subscription_id_fkey REFERENCES {subscription}_subscription ({subscription}_id),
        {usage}_id                UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {usage}_org_id            UUID NOT NULL,
        {usage}_inserted_at       TIMESTAMP(0) NOT NULL,
        {usage}_updated_at        TIMESTAMP(0) NOT NULL,
        CONSTRAINT {usage}_usage_reported_quantity_bounded CHECK ({usage}_reported_quantity >= 0 AND {usage}_reported_quantity <= {usage}_quantity)
      )
      """,
      """
      CREATE TABLE {entitlement}_entitlement (
        {entitlement}_feature         TEXT NOT NULL,
        {entitlement}_granted         BOOLEAN DEFAULT true,
        {entitlement}_expires_at      TIMESTAMP(0),
        {entitlement}_metric          TEXT,
        {entitlement}_limit           INTEGER,
        {entitlement}_custom          JSONB DEFAULT '{}'::jsonb,
        {entitlement}_subscription_id UUID CONSTRAINT {entitlement}_entitlement_{entitlement}_subscription_id_fkey REFERENCES {subscription}_subscription ({subscription}_id),
        {entitlement}_plan_id         UUID CONSTRAINT {entitlement}_entitlement_{entitlement}_plan_id_fkey REFERENCES {plan}_plan ({plan}_id),
        {entitlement}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {entitlement}_org_id          UUID NOT NULL,
        {entitlement}_inserted_at     TIMESTAMP(0) NOT NULL,
        {entitlement}_updated_at      TIMESTAMP(0) NOT NULL,
        CONSTRAINT {entitlement}_entitlement_limit_non_negative CHECK ({entitlement}_limit IS NULL OR {entitlement}_limit >= 0)
      )
      """,
      """
      CREATE TABLE {subscription_event}_subscription_event (
        {subscription_event}_subscription_id  UUID NOT NULL,
        {subscription_event}_customer_id      UUID,
        {subscription_event}_plan_id          UUID,
        {subscription_event}_from_plan_id     UUID,
        {subscription_event}_kind             TEXT NOT NULL,
        {subscription_event}_mrr_delta_cents  INTEGER NOT NULL DEFAULT 0,
        {subscription_event}_mrr_before_cents INTEGER NOT NULL DEFAULT 0,
        {subscription_event}_mrr_after_cents  INTEGER NOT NULL DEFAULT 0,
        {subscription_event}_from_status      TEXT,
        {subscription_event}_to_status        TEXT,
        {subscription_event}_reason           TEXT DEFAULT 'status_change',
        {subscription_event}_occurred_at      TIMESTAMP NOT NULL,
        {subscription_event}_id               UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {subscription_event}_org_id           UUID NOT NULL,
        {subscription_event}_inserted_at      TIMESTAMP(0) NOT NULL,
        {subscription_event}_updated_at       TIMESTAMP(0) NOT NULL
      )
      """,
      """
      CREATE TABLE {usage_event}_usage_event (
        {usage_event}_metric          TEXT NOT NULL,
        {usage_event}_quantity        INTEGER NOT NULL,
        {usage_event}_subscription_id UUID,
        {usage_event}_idempotency_key UUID NOT NULL,
        {usage_event}_occurred_at     TIMESTAMP NOT NULL,
        {usage_event}_id              UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {usage_event}_org_id          UUID NOT NULL,
        {usage_event}_inserted_at     TIMESTAMP(0) NOT NULL,
        {usage_event}_updated_at      TIMESTAMP(0) NOT NULL,
        CONSTRAINT {usage_event}_usage_event_quantity_positive CHECK ({usage_event}_quantity > 0)
      )
      """
    ]
  ]

  # {role, columns, the end of the index name, options}, as in V02. The unique ones keep an event of the provider, a period's total and a
  # captured use from being written twice: an app that lacks one is refused, never converged.
  @indexes [
    billing: [
      {:customer, ~w(org_id id), "org_id_idx", late: true},
      {:plan, ~w(org_id name id), "org_name_id_idx", late: true},
      {:price, ~w(org_id id), "org_id_idx", late: true},
      {:subscription, ~w(provider_subscription_ref), "provider_ref_index", unique: true},
      {:subscription, ~w(org_id status id), "org_status_id_idx", late: true},
      {:invoice, ~w(org_id due_date id), "org_due_date_id_idx", late: true},
      {:payment, ~w(org_id id), "org_id_idx", late: true},
      {:usage, ~w(org_id subscription_id metric period_start), "unique_tally_index", unique: true},
      {:usage, ~w(org_id id), "org_id_idx", late: true},
      {:entitlement, ~w(org_id id), "org_id_idx", late: true},
      {:subscription_event, ~w(org_id id), "org_id_idx", late: true},
      {:usage_event, ~w(org_id idempotency_key), "unique_idempotency_key_index", unique: true},
      {:usage_event, ~w(org_id id), "org_id_idx", late: true}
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

  @doc "The committed shape of a group's tables, by role: as they are taken over, without the column `Samen.Schema.AccountLink` adds."
  @spec shape(atom()) :: %{String.t() => map()}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(4), Atom.to_string(group))

  @impl true
  def tables, do: @suites |> SuiteMove.listed() |> Enum.flat_map(fn {_group, suite} -> SuiteMove.tables(suite) end)

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "takes over the tables of Billing under the app's names, and builds missing lookup indexes: writes to each table wait while its index is built",
        "moves the operator's billing rows into them when the app had the tables twice: the app is stopped while this runs"
      ]
    }
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    moves = for {group, suite} <- @suites |> SuiteMove.listed() |> SuiteMove.unrecorded(repo, component), do: {group, SuiteMove.tables(suite)}
    moves ++ for {_group, suite} <- SuiteMove.listed(@suites), AccountLink.linked?(repo, suite) == false, do: {:account_link, [AccountLink.table(suite)]}
  end

  @impl true
  def plan(_ctx, :account_link) do
    difference = AccountLink.difference(@suites[:billing])
    {:converge, %{name: "account_link", fingerprint: &match?([_], &1), converge: fn _ctx -> [] end}, [difference], []}
  end

  def plan(ctx, group), do: SuiteMove.plan(ctx, {group, Keyword.fetch!(@suites, group)}, __MODULE__)

  @impl true
  def up(%Ctx{} = ctx), do: up(ctx, SuiteMove.listed(@suites), __MODULE__)

  @doc false
  def up(ctx, suites, step) do
    if SuiteMove.unrecorded(suites, ctx.repo, ctx.component) != [], do: Ecto.Migration.execute(@money)
    result = SuiteMove.up(ctx, suites, step)
    Ecto.Migration.Runner.flush()
    for {_group, suite} <- suites, AccountLink.linked?(ctx.repo, suite) == false, do: AccountLink.up(ctx, suite)
    result
  end

  @impl true
  def down(%Ctx{} = ctx), do: down(ctx, @suites)

  @doc false
  def down(ctx, suites) do
    Ecto.Migration.Runner.flush()
    # by the record, not by the list: an app that stopped listing the suite still rolls back what the step did
    for {_group, suite} <- suites -- SuiteMove.unrecorded(suites, ctx.repo, ctx.component), AccountLink.linked?(ctx.repo, suite), do: AccountLink.down(ctx, suite)
    SuiteMove.down(ctx, suites)
  end
end
