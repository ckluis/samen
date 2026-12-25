defmodule PawChart.Repo.Migrations.BillingColumnsAsTheResourceSays do
  @moduledoc """
  The Billing tables of the operator mount (`20260807120000_mount_operator_scopes.exs`) were created without some of the NOT NULLs and
  the defaults that the resources declare, and that the tables of `PawChart.Billing` have. Version 4 of the framework's schema moves the
  rows of the one set into the other, and does that between tables of the same definition only (`Samen.Schema.V04`, ADR-058), so this
  migration brings the columns to it. It is before `20261228110000_billing_suite.exs` for that reason.

  As in `20261225090000_identity_columns_as_the_resource_says.exs`, there is no backfill: the resources never wrote a NULL here, and an
  amount, a price or a feature with one has no value anybody could choose for it. A NULL stops the migration, naming the column and the
  count. Reversible: `down` drops the NOT NULLs and the defaults.
  """
  use Samen.Migration, phase: :expand
  @disable_ddl_transaction true

  @defaults [
    {"pmc_customer", "pmc_status", "'active'"},
    {"pmc_customer", "pmc_currency", "'USD'"},
    {"pmc_customer", "pmc_custom", "'{}'::jsonb"},
    {"pms_subscription", "pms_status", "'active'"},
    {"pms_subscription", "pms_custom", "'{}'::jsonb"},
    {"pmp_plan", "pmp_interval", "'monthly'"},
    {"pmp_plan", "pmp_enabled", "true"},
    {"pmp_plan", "pmp_features", "'{}'::jsonb"},
    {"pmp_plan", "pmp_custom", "'{}'::jsonb"},
    {"pmr_price", "pmr_active", "true"},
    {"pmr_price", "pmr_interval", "'monthly'"},
    {"pmr_price", "pmr_custom", "'{}'::jsonb"},
    {"pmi_invoice", "pmi_amount_due_cents", "0"},
    {"pmi_invoice", "pmi_amount_paid_cents", "0"},
    {"pmi_invoice", "pmi_currency", "'USD'"},
    {"pmi_invoice", "pmi_status", "'draft'"},
    {"pmi_invoice", "pmi_line_items", "ARRAY[]::jsonb[]"},
    {"pmi_invoice", "pmi_tax_lines", "ARRAY[]::jsonb[]"},
    {"pmi_invoice", "pmi_custom", "'{}'::jsonb"},
    {"pmy_payment", "pmy_currency", "'USD'"},
    {"pmy_payment", "pmy_status", "'pending'"},
    {"pmy_payment", "pmy_payment_method_type", "'card'"},
    {"pmy_payment", "pmy_custom", "'{}'::jsonb"},
    {"pmu_usage", "pmu_quantity", "0"},
    {"pme_entitlement", "pme_granted", "true"},
    {"pme_entitlement", "pme_custom", "'{}'::jsonb"},
    {"pmv_subscription_event", "pmv_mrr_delta_cents", "0"},
    {"pmv_subscription_event", "pmv_mrr_before_cents", "0"},
    {"pmv_subscription_event", "pmv_mrr_after_cents", "0"},
    {"pmv_subscription_event", "pmv_reason", "'status_change'"}
  ]

  @not_null [
    {"pmr_price", ~w(pmr_unit_amount)},
    {"pmy_payment", ~w(pmy_amount_cents)},
    {"pmu_usage", ~w(pmu_metric)},
    {"pme_entitlement", ~w(pme_feature)},
    {"pmv_subscription_event", ~w(pmv_kind pmv_mrr_delta_cents pmv_mrr_before_cents pmv_mrr_after_cents pmv_occurred_at)}
  ]

  def up do
    for {table, column, default} <- @defaults, do: alter!(table, column, "SET DEFAULT #{default}")
    for {table, columns} <- @not_null, column <- columns, do: set_not_null(repo(), table, column)
  end

  def down do
    for {table, columns} <- @not_null, column <- columns, do: drop_not_null(repo(), table, column)
    for {table, column, _default} <- @defaults, do: alter!(table, column, "DROP DEFAULT")
  end

  defp alter!(table, column, change), do: repo().query!("ALTER TABLE #{table} ALTER COLUMN #{column} #{change}")
end
