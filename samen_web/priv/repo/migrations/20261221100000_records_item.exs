defmodule Samen.WebTest.Repo.Migrations.RecordsItem do
  @moduledoc """
  `wrr_item` and `wrl_item`: the record-screen fixtures (`Samen.WebTest.Records.Item` and `.Loose`, ADR-056), shaped like a generated app's
  `Vertical.Record` table: a plain `name`, a vaulted `secret` (`pii_` prefix), the archive column, and the tenant keyset
  index `(org_id, inserted_at, id)`.
  """
  use Samen.Migration

  @resources [Samen.WebTest.Records.Item, Samen.WebTest.Records.Loose]

  def up do
    create table(:wrr_item, primary_key: false) do
      add(:wrr_name, :text)
      add(:pii_wrr_secret, :text)
      add(:wrr_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:wrr_org_id, :uuid, null: false)
      add(:wrr_inserted_at, :utc_datetime, null: false)
      add(:wrr_updated_at, :utc_datetime, null: false)
      add(:wrr_archived_at, :utc_datetime_usec)
    end

    create table(:wrl_item, primary_key: false) do
      add(:wrl_name, :text)
      add(:pii_wrl_secret, :text)
      add(:wrl_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:wrl_org_id, :uuid, null: false)
      add(:wrl_inserted_at, :utc_datetime, null: false)
      add(:wrl_updated_at, :utc_datetime, null: false)
      add(:wrl_archived_at, :utc_datetime_usec)
    end

    create_org_keyset_indexes(@resources)
    catalog_sync(@resources)
  end

  def down do
    catalog_sync_down(@resources)
    drop_org_keyset_indexes(@resources)
    drop(table(:wrl_item))
    drop(table(:wrr_item))
  end
end
