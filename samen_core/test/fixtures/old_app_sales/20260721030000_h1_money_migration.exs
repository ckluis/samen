defmodule Driftwood.Repo.Migrations.H1MoneyMigration do
  @moduledoc "What the migration to money values did to a deal."
  use Samen.Migration, phase: :contract

  def up do
    # ---- CRM Opportunity (fop_opportunity): fop_value_cents/fop_currency → fop_value ----
    alter table(:fop_opportunity) do
      add(:fop_value, :money_with_currency)
    end

    execute(
      "UPDATE fop_opportunity SET fop_value = ROW(fop_currency, fop_value_cents::numeric / 100)::money_with_currency"
    )

    alter table(:fop_opportunity) do
      remove(:fop_value_cents)
      remove(:fop_currency)
    end

    execute("DELETE FROM fld_field WHERE fld_table_name = 'fop_opportunity' AND fld_column_name IN ('fop_value_cents', 'fop_currency')")
    catalog_sync([Driftwood.Crm.Opportunity], only: [:value])
  end

  def down, do: raise("not rolled back in a test")
end
