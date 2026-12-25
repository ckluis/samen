defmodule Samen.Schema.V01 do
  @moduledoc false
  # Kernel step 1 of the `samen` schema component (ADR-055). FROZEN: never edited once released; a change is step 2.
  #
  # It creates the kernel tables a generated app does not get from its own substrate migrations (the vault, the
  # reveal grants, the audit event tier, the catalog and the Tier-1/2 tenant tables stay in the app's own migrations
  # for now), each by the ONE framework body module that defines it:
  #
  # | group | tables | body |
  # |---|---|---|
  # | version | `samen_schema_version` | `Samen.Schema.Version` |
  # | suspension | `osp_operator_suspension` | `Samen.OperatorPlane.Migration.create_operator_suspension/0` |
  # | audit chain | `aud_chain` | `Samen.OperatorPlane.Migration.create_aud_chain/1` |
  # | query ledger | `aqb_query_ledger` | `Samen.Aggregate.QueryLedgerMigration` |
  # | break glass | `brl_reveal_ledger`, `brc_break_glass_anchor` | `Samen.BreakGlass.Migration` |
  # | impersonation | `imp_impersonation_session` | `Samen.Impersonation.Migration` |
  # | webhooks | `whk_event` | `Samen.Webhook.EventMigration` |
  # | deliverability | `dlv_email_event`, `dlv_suppression` | `Samen.Delivery.DeliverabilityMigration` |
  # | revenue rollup | `mrr_revenue_rollup` | `Samen.Revenue.RollupMigration` |
  # | product-event rollup | `paf_product_event_rollup` | `Samen.Analytics.ProductEventRollupMigration` |
  #
  # ## Adoption
  #
  # Each group goes through `Samen.Schema.Adopt.ensure/4`: absent -> created; present and equal to the committed
  # snapshot (`priv/samen/schema/v01.json`) -> left alone; present and one of the group's KNOWN VARIANTS (`variants/1`) ->
  # converged in the same transaction and re-checked against the snapshot; present and different (or half present) -> the
  # migration raises `Samen.Schema.AdoptionError` listing the differences. The version table is created when absent. Catalog rows
  # (`tam_table`/`fld_field`) are written only for the tables this step creates, so it must run after the catalog tables
  # exist.
  #
  # Each group's origin (`created` or `adopted`) is recorded in the version row (`sch_groups`). `down/1` drops only the
  # created groups, never an adopted table, and refuses to drop rows without run-time consent (`Samen.Schema.Rollback`).
  #
  # Needs `otp_app:` and `repo:` from the delegate (the audit chain's role).
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, Ctx, Rollback, Version}

  @groups [
    suspension: ["osp_operator_suspension"],
    audit_chain: ["aud_chain"],
    query_ledger: ["aqb_query_ledger"],
    break_glass: ["brl_reveal_ledger", "brc_break_glass_anchor"],
    impersonation: ["imp_impersonation_session"],
    webhooks: ["whk_event"],
    deliverability: ["dlv_email_event", "dlv_suppression"],
    revenue_rollup: ["mrr_revenue_rollup"],
    product_event_rollup: ["paf_product_event_rollup"]
  ]

  @doc "The kernel tables this step owns (the version table first, then each group's)."
  @impl true
  @spec tables() :: [String.t()]
  def tables, do: [Version.table() | Enum.flat_map(@groups, &elem(&1, 1))]

  @doc "The tables of each adoption group."
  @spec groups() :: keyword([String.t()])
  def groups, do: @groups

  # the index name Ecto derives, cut to Postgres's 63 bytes
  @ledger_ecto_index "aqb_query_ledger_aqb_resource_aqb_cohort_key_aqb_tenant_scope_aqb_read_at_index" |> binary_part(0, 63)
  @ledger_ecto_actor %{"type" => "character varying", "null" => true, "default" => nil, "precision" => nil, "max_length" => 255}
  @ledger_ecto_column %{"type" => "timestamp without time zone", "null" => false, "default" => nil, "precision" => 6, "max_length" => nil}

  @doc """
  The known historical shapes of a group (`Samen.Schema.Adopt` converges them, then requires the snapshot exactly):

    * `query_ledger`, `ecto_dsl_timestamps`: the ledger as an Ecto-DSL migration lays it (`timestamp` columns, no defaults,
      `varchar(255)` actor id, the index named by Ecto) - the samen_core test host's copy;
    * `audit_chain`, `before_truncate_guard`: a chain built before TRUNCATE was guarded (no BEFORE TRUNCATE trigger, TRUNCATE
      not revoked from the app role).
  """
  @spec variants(atom()) :: [Adopt.variant()]
  def variants(:query_ledger) do
    [
      %{
        name: "ecto_dsl_timestamps",
        fingerprint: &ledger_ecto_dsl?/1,
        converge: fn _ctx ->
          [
            "ALTER TABLE aqb_query_ledger " <>
              "ALTER COLUMN aqb_read_at TYPE timestamptz USING aqb_read_at AT TIME ZONE 'UTC', ALTER COLUMN aqb_read_at SET DEFAULT now(), " <>
              "ALTER COLUMN aqb_inserted_at TYPE timestamptz USING aqb_inserted_at AT TIME ZONE 'UTC', ALTER COLUMN aqb_inserted_at SET DEFAULT now(), " <>
              "ALTER COLUMN aqb_actor_id TYPE text",
            "ALTER INDEX #{@ledger_ecto_index} RENAME TO aqb_query_ledger_cohort_idx"
          ]
        end
      }
    ]
  end

  def variants(:audit_chain) do
    [
      %{
        name: "before_truncate_guard",
        fingerprint: &chain_before_truncate_guard?/1,
        converge: fn ctx -> for {up, _down} <- Samen.OperatorPlane.Migration.truncate_guard_statements(Ctx.app_role!(ctx)), do: up end
      }
    ]
  end

  def variants(_group), do: []

  # EXACTLY the Ecto-DSL ledger: both timestamp columns, the actor id column, and the cohort index under Ecto's name;
  # nothing else.
  defp ledger_ecto_dsl?(differences) do
    by = Map.new(differences, &{{&1.kind, &1.name}, &1})

    Enum.sort(Map.keys(by)) ==
      Enum.sort([{:column, "aqb_actor_id"}, {:column, "aqb_inserted_at"}, {:column, "aqb_read_at"}, {:index, "aqb_query_ledger_cohort_idx"}, {:index, @ledger_ecto_index}]) and
      by[{:column, "aqb_actor_id"}].actual == @ledger_ecto_actor and
      by[{:column, "aqb_inserted_at"}].actual == @ledger_ecto_column and
      by[{:column, "aqb_read_at"}].actual == @ledger_ecto_column and
      by[{:index, "aqb_query_ledger_cohort_idx"}].actual == :absent and
      by[{:index, @ledger_ecto_index}].actual ==
        "CREATE INDEX #{@ledger_ecto_index} ON aqb_query_ledger USING btree (aqb_resource, aqb_cohort_key, aqb_tenant_scope, aqb_read_at)"
  end

  # EXACTLY a chain without the truncate guard: the trigger absent and, at most, TRUNCATE held by the app role.
  defp chain_before_truncate_guard?(differences) do
    {grants, others} = Enum.split_with(differences, &(&1.kind == :grants))

    match?([%{kind: :trigger, name: "aud_chain_truncate_tg", actual: :absent}], others) and
      Enum.all?(grants, &(&1.actual -- &1.expected == ["TRUNCATE"]))
  end

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["adopts kernel tables built by the old copied migrations"]}

  @impl true
  def up(%Ctx{} = ctx) do
    unless MapSet.member?(ctx.existing, Version.table()), do: Ecto.Migration.execute(Version.create_sql())

    results = for {group, tables} <- @groups, do: {group, Adopt.ensure(ctx, tables, fn -> create(group, ctx) end, variants(group))}
    origins = Map.new(results, fn {group, {origin, _notes}} -> {Atom.to_string(group), Atom.to_string(origin)} end)

    # which groups THIS component created and which it adopted: rollback drops only the first kind
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, origins, release()))
    {:ok, Enum.flat_map(results, fn {_group, {_origin, notes}} -> notes end)}
  end

  defp release, do: to_string(Application.spec(:samen_core, :vsn))

  @impl true
  def down(%Ctx{} = ctx) do
    # only the groups this component CREATED, and only when `Samen.Schema.Rollback` allows it (rows, the chain)
    created = Rollback.created!(ctx, @groups)

    for {group, _tables} <- Enum.reverse(created), do: drop(group, ctx)

    # this component's row goes; the table goes only when no other component's row is left in it
    for sql <- Version.remove_sql(ctx.component), do: Ecto.Migration.execute(sql)
    :ok
  end

  defp drop(:suspension, _ctx), do: Samen.OperatorPlane.Migration.drop_operator_suspension()
  defp drop(:audit_chain, ctx), do: Samen.OperatorPlane.Migration.drop_aud_chain(Ctx.app_role!(ctx))
  defp drop(:query_ledger, _ctx), do: Samen.Aggregate.QueryLedgerMigration.down()
  defp drop(:break_glass, _ctx), do: Samen.BreakGlass.Migration.down()
  defp drop(:impersonation, _ctx), do: Samen.Impersonation.Migration.down()
  defp drop(:webhooks, _ctx), do: Samen.Webhook.EventMigration.down()
  defp drop(:deliverability, _ctx), do: Samen.Delivery.DeliverabilityMigration.down()
  defp drop(:revenue_rollup, _ctx), do: Samen.Revenue.RollupMigration.down()
  defp drop(:product_event_rollup, _ctx), do: Samen.Analytics.ProductEventRollupMigration.down()

  defp create(:suspension, _ctx), do: Samen.OperatorPlane.Migration.create_operator_suspension()
  defp create(:audit_chain, ctx), do: Samen.OperatorPlane.Migration.create_aud_chain(Ctx.app_role!(ctx))
  defp create(:query_ledger, _ctx), do: Samen.Aggregate.QueryLedgerMigration.up()
  defp create(:break_glass, _ctx), do: Samen.BreakGlass.Migration.up()
  defp create(:impersonation, _ctx), do: Samen.Impersonation.Migration.up()
  defp create(:webhooks, _ctx), do: Samen.Webhook.EventMigration.up()
  defp create(:deliverability, _ctx), do: Samen.Delivery.DeliverabilityMigration.up()
  defp create(:revenue_rollup, _ctx), do: Samen.Revenue.RollupMigration.up()
  defp create(:product_event_rollup, _ctx), do: Samen.Analytics.ProductEventRollupMigration.up()
end
