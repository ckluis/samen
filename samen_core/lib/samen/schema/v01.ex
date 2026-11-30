defmodule Samen.Schema.V01 do
  @moduledoc """
  Kernel step 1 of the `samen` schema component (ADR-055). FROZEN: never edited once released; a change is step 2.

  It creates the kernel tables a generated app does not get from its own substrate migrations (the vault, the
  reveal grants, the audit event tier, the catalog and the Tier-1/2 tenant tables stay in the app's own migrations
  for now), each by the ONE framework body module that defines it:

  | group | tables | body |
  |---|---|---|
  | version | `samen_schema_version` | `Samen.Schema.Version` |
  | suspension | `osp_operator_suspension` | `Samen.OperatorPlane.Migration.create_operator_suspension/0` |
  | audit chain | `aud_chain` | `Samen.OperatorPlane.Migration.create_aud_chain/1` |
  | query ledger | `aqb_query_ledger` | `Samen.Aggregate.QueryLedgerMigration` |
  | break glass | `brl_reveal_ledger`, `brc_break_glass_anchor` | `Samen.BreakGlass.Migration` |
  | impersonation | `imp_impersonation_session` | `Samen.Impersonation.Migration` |
  | webhooks | `whk_event` | `Samen.Webhook.EventMigration` |
  | deliverability | `dlv_email_event`, `dlv_suppression` | `Samen.Delivery.DeliverabilityMigration` |

  ## Adoption

  Each group goes through `Samen.Schema.Adopt.ensure/3`: absent -> created; present and equal to the committed
  snapshot (`priv/samen/schema/v01.json`) -> left alone; present and different, or half present -> the migration
  raises `Samen.Schema.AdoptionError` listing the differences. The version table is created when absent. Catalog rows
  (`tam_table`/`fld_field`) are written only for the tables this step creates, so it must run after the catalog tables
  exist.

  Each group's origin (`created` or `adopted`) is recorded in the version row (`sch_groups`). `down/1` drops only the
  created groups, never an adopted table, and refuses to drop rows without run-time consent (`Samen.Schema.Rollback`).

  Needs `otp_app:` and `repo:` from the delegate (the audit chain's role).
  """
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, Ctx, Rollback, Version}

  @groups [
    suspension: ["osp_operator_suspension"],
    audit_chain: ["aud_chain"],
    query_ledger: ["aqb_query_ledger"],
    break_glass: ["brl_reveal_ledger", "brc_break_glass_anchor"],
    impersonation: ["imp_impersonation_session"],
    webhooks: ["whk_event"],
    deliverability: ["dlv_email_event", "dlv_suppression"]
  ]

  @doc "The kernel tables this step owns (the version table first, then each group's)."
  @impl true
  @spec tables() :: [String.t()]
  def tables, do: [Version.table() | Enum.flat_map(@groups, &elem(&1, 1))]

  @doc "The tables of each adoption group."
  @spec groups() :: keyword([String.t()])
  def groups, do: @groups

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["adopts kernel tables built by the old copied migrations"]}

  @impl true
  def up(%Ctx{} = ctx) do
    unless MapSet.member?(ctx.existing, Version.table()), do: Ecto.Migration.execute(Version.create_sql())

    results = for {group, tables} <- @groups, do: {group, Adopt.ensure(ctx, tables, fn -> create(group, ctx) end)}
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

    Ecto.Migration.execute("DELETE FROM #{Version.table()} WHERE sch_component = '#{ctx.component}'")
    Ecto.Migration.execute("DROP TABLE IF EXISTS #{Version.table()}")
    :ok
  end

  defp drop(:suspension, _ctx), do: Samen.OperatorPlane.Migration.drop_operator_suspension()
  defp drop(:audit_chain, ctx), do: Samen.OperatorPlane.Migration.drop_aud_chain(Ctx.app_role!(ctx))
  defp drop(:query_ledger, _ctx), do: Samen.Aggregate.QueryLedgerMigration.down()
  defp drop(:break_glass, _ctx), do: Samen.BreakGlass.Migration.down()
  defp drop(:impersonation, _ctx), do: Samen.Impersonation.Migration.down()
  defp drop(:webhooks, _ctx), do: Samen.Webhook.EventMigration.down()
  defp drop(:deliverability, _ctx), do: Samen.Delivery.DeliverabilityMigration.down()

  defp create(:suspension, _ctx), do: Samen.OperatorPlane.Migration.create_operator_suspension()
  defp create(:audit_chain, ctx), do: Samen.OperatorPlane.Migration.create_aud_chain(Ctx.app_role!(ctx))
  defp create(:query_ledger, _ctx), do: Samen.Aggregate.QueryLedgerMigration.up()
  defp create(:break_glass, _ctx), do: Samen.BreakGlass.Migration.up()
  defp create(:impersonation, _ctx), do: Samen.Impersonation.Migration.up()
  defp create(:webhooks, _ctx), do: Samen.Webhook.EventMigration.up()
  defp create(:deliverability, _ctx), do: Samen.Delivery.DeliverabilityMigration.up()
end
