defmodule Samen.WebTest.Repo.Migrations.OperatorMoneyBigint do
  @moduledoc """
  The operator's own Billing mount of this test host gets the types the framework's schema gives the suite's (`Samen.Schema.V10`): `BIGINT` for money
  in cents and for metered quantities. An app with a mount of its own does the same.
  """
  use Ecto.Migration

  @columns [
    {"wpi_invoice", ~w(wpi_amount_due_cents wpi_amount_paid_cents wpi_tax_amount_cents)},
    {"wpy_payment", ~w(wpy_amount_cents)},
    {"wpv_subscription_event", ~w(wpv_mrr_delta_cents wpv_mrr_before_cents wpv_mrr_after_cents)},
    {"wpe_entitlement", ~w(wpe_limit)},
    {"wpu_usage", ~w(wpu_quantity wpu_reported_quantity)},
    {"wpx_usage_event", ~w(wpx_quantity)}
  ]

  def up, do: change_to("BIGINT")

  # fails, and changes nothing, when a value no longer fits
  def down, do: change_to("INTEGER")

  defp change_to(type) do
    for {table, columns} <- @columns, do: execute("ALTER TABLE #{table} " <> Enum.map_join(columns, ", ", &"ALTER COLUMN #{&1} TYPE #{type}"))
  end
end
