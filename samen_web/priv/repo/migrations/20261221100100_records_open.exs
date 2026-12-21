defmodule Samen.WebTest.Repo.Migrations.RecordsOpen do
  @moduledoc "`wro_item`: the record-screen fixture without an organisation policy (`Samen.WebTest.Records.Open`, ADR-056)."
  use Samen.Migration

  @resources [Samen.WebTest.Records.Open]

  def up do
    create table(:wro_item, primary_key: false) do
      add(:wro_name, :text)
      add(:wro_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:wro_org_id, :uuid, null: false)
      add(:wro_inserted_at, :utc_datetime, null: false)
      add(:wro_updated_at, :utc_datetime, null: false)
    end

    create_org_keyset_indexes(@resources)
    catalog_sync(@resources)
  end

  def down do
    catalog_sync_down(@resources)
    drop_org_keyset_indexes(@resources)
    drop(table(:wro_item))
  end
end
