defmodule Driftwood.Repo.Migrations.DriftwoodResources do
  @moduledoc "The CRM tables of driftwood's first migration of resources, without its freight tables."
  use Samen.Migration

  @resources [
    Driftwood.Crm.Company,
    Driftwood.Crm.Person,
    Driftwood.Crm.Pipeline,
    Driftwood.Crm.Opportunity,
    Driftwood.Crm.Attachment
  ]

  def up do
    # --- fcm_company : the freight company (Carrier/Shipper under the Context) ---
    create table(:fcm_company, primary_key: false) do
      add(:fcm_name, :text, null: false)
      add(:fcm_domain, :text)
      add(:fcm_industry, :text)
      add(:fcm_size, :text)
      add(:fcm_website, :text)
      add(:fcm_notes, :text)
      add(:fcm_custom, :map, default: fragment("'{}'::jsonb"))
      add(:fcm_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:fcm_org_id, :uuid, null: false)
      add(:fcm_inserted_at, :utc_datetime, null: false)
      add(:fcm_updated_at, :utc_datetime, null: false)
    end

    # --- fpr_person : broker-side CRM contact (CorePerson folded in, vault-routed) ---
    create table(:fpr_person, primary_key: false) do
      add(:fpr_display_name, :text)
      add(:fpr_full_name, :text)
      add(:fpr_emails, :text)
      add(:fpr_phones, :text)
      add(:fpr_job_title, :text)
      add(:fpr_custom, :map, default: fragment("'{}'::jsonb"))

      add(
        :fpr_company_id,
        references(:fcm_company,
          column: :fcm_id,
          name: "fpr_person_fpr_company_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(:fpr_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:fpr_org_id, :uuid, null: false)
      add(:fpr_inserted_at, :utc_datetime, null: false)
      add(:fpr_updated_at, :utc_datetime, null: false)
    end

    # --- fpp_pipeline : Load-lifecycle stages (Tier-0 config rows) ---
    create table(:fpp_pipeline, primary_key: false) do
      add(:fpp_name, :text, null: false)
      add(:fpp_label, :text)
      add(:fpp_stage_order, :integer, default: 0)
      add(:fpp_enabled, :boolean, default: true)
      add(:fpp_stage_type, :text, default: "open")
      add(:fpp_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:fpp_org_id, :uuid, null: false)
      add(:fpp_inserted_at, :utc_datetime, null: false)
      add(:fpp_updated_at, :utc_datetime, null: false)
    end

    # --- fop_opportunity : the LOAD (re-identified via the Context alias) ---
    create table(:fop_opportunity, primary_key: false) do
      add(:fop_name, :text, null: false)
      add(:fop_value_cents, :integer, default: 0)
      add(:fop_currency, :text, default: "USD")
      add(:fop_probability, :integer, default: 0)
      add(:fop_status, :text, default: "open")
      add(:fop_close_date, :date)
      add(:fop_notes, :text)
      add(:fop_custom, :map, default: fragment("'{}'::jsonb"))

      add(
        :fop_company_id,
        references(:fcm_company,
          column: :fcm_id,
          name: "fop_opportunity_fop_company_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(
        :fop_pipeline_id,
        references(:fpp_pipeline,
          column: :fpp_id,
          name: "fop_opportunity_fop_pipeline_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(:fop_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:fop_org_id, :uuid, null: false)
      add(:fop_inserted_at, :utc_datetime, null: false)
      add(:fop_updated_at, :utc_datetime, null: false)
    end

    # --- fac_activity : REMOVED (ADR-041 §5, ruling M5) — the CRM Activity (freight
    # CheckCall) was migrated into the canonical Work-scope Task (see the
    # `migrate_activity_to_task` contract migration) and its resource removed, so this
    # migration no longer creates the table. ---

    # --- fat_attachment : rate cons, BOLs, PODs (file refs) ---
    create table(:fat_attachment, primary_key: false) do
      add(:fat_file_name, :text, null: false)
      add(:fat_content_type, :text)
      add(:fat_size_bytes, :integer)
      add(:fat_storage_key, :text)

      add(
        :fat_company_id,
        references(:fcm_company,
          column: :fcm_id,
          name: "fat_attachment_fat_company_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(
        :fat_person_id,
        references(:fpr_person,
          column: :fpr_id,
          name: "fat_attachment_fat_person_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(
        :fat_opportunity_id,
        references(:fop_opportunity,
          column: :fop_id,
          name: "fat_attachment_fat_opportunity_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(:fat_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:fat_org_id, :uuid, null: false)
      add(:fat_inserted_at, :utc_datetime, null: false)
      add(:fat_updated_at, :utc_datetime, null: false)
    end

    # --- catalog every resource in THIS transaction ---
    catalog_sync(@resources)
  end

  def down do
    catalog_sync_down(@resources)

    drop(constraint(:fat_attachment, "fat_attachment_fat_opportunity_id_fkey"))
    drop(constraint(:fat_attachment, "fat_attachment_fat_person_id_fkey"))
    drop(constraint(:fat_attachment, "fat_attachment_fat_company_id_fkey"))
    drop(table(:fat_attachment))

    drop(constraint(:fop_opportunity, "fop_opportunity_fop_pipeline_id_fkey"))
    drop(constraint(:fop_opportunity, "fop_opportunity_fop_company_id_fkey"))
    drop(table(:fop_opportunity))

    drop(table(:fpp_pipeline))

    drop(constraint(:fpr_person, "fpr_person_fpr_company_id_fkey"))
    drop(table(:fpr_person))

    drop(table(:fcm_company))
  end
end
