defmodule Driftwood.Repo.Migrations.MountOperatorScopes do
  @moduledoc """
  The Identity part of the migration the generator wrote at the time of ADR-048 (`m_mount_operator_scopes.eex`), with driftwood's
  abbrevs.
  """
  use Samen.Migration

  @resources [
    Driftwood.Operator.Org,
    Driftwood.Operator.User,
    Driftwood.Operator.Membership,
    Driftwood.Operator.Role,
    Driftwood.Operator.ApiKey,
    Driftwood.Operator.Invitation,
    Driftwood.Operator.Credential,
    Driftwood.Operator.AuthToken,
    Driftwood.Operator.Session,
    Driftwood.Operator.UserIdentity,
    Driftwood.Operator.LoginFailure
  ]

  def up do
    # =====================================================================
    # IDENTITY — accounts (Org) + admins (User) + membership + role/key/invite
    # =====================================================================

    # --- doo_org : the tenant anchor. Here: an ACCOUNT (a tenant org
    #     mirrored). The slug carries the tenant_org_id back-reference (Bridge-B). ---
    create table(:doo_org, primary_key: false) do
      add(:doo_name, :text, null: false)
      add(:doo_slug, :text)
      add(:doo_plan, :text, default: "free")
      # ADR-035 §4.3/§5 A4 (spec-questions c3, T04) — the OPTIONAL org-level
      # concurrent-session cap; nil = unlimited (the default).
      add(:doo_max_concurrent_sessions, :integer)
      # ADR-035 §5 A8 (T08) — set once the first-run onboarding wizard completes
      # (`Samen.Web.Onboarding.complete!/3`); nil until then (`needed?/3` reads it).
      add(:doo_onboarded_at, :utc_datetime)
      add(:doo_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:doo_org_id, :uuid)
      add(:doo_inserted_at, :utc_datetime, null: false)
      add(:doo_updated_at, :utc_datetime, null: false)
    end

    # --- dou_user : the tenant-ADMIN 🔒 (full_name/emails vault-routed) ---
    create table(:dou_user, primary_key: false) do
      add(:dou_handle, :text)
      add(:dou_status, :text, default: "active")
      add(:dou_full_name, :text)
      add(:dou_emails, :text)
      add(:dou_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dou_org_id, :uuid, null: false)
      add(:dou_inserted_at, :utc_datetime, null: false)
      add(:dou_updated_at, :utc_datetime, null: false)
    end

    # --- dom_membership : (user, org, role) ---
    create table(:dom_membership, primary_key: false) do
      add(:dom_role, :text, default: "member")
      add(:dom_status, :text, default: "active")

      add(
        :dom_user_id,
        references(:dou_user,
          column: :dou_id,
          name: "dom_membership_dom_user_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(:dom_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dom_org_id, :uuid, null: false)
      add(:dom_inserted_at, :utc_datetime, null: false)
      add(:dom_updated_at, :utc_datetime, null: false)
    end

    # --- dor_role : Tier-0 config rows (per-org role catalog) ---
    create table(:dor_role, primary_key: false) do
      add(:dor_name, :text, null: false)
      add(:dor_label, :text)
      add(:dor_rank, :integer, null: false)
      add(:dor_enabled, :boolean, default: true)
      add(:dor_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dor_org_id, :uuid, null: false)
      add(:dor_inserted_at, :utc_datetime, null: false)
      add(:dor_updated_at, :utc_datetime, null: false)
    end

    # --- dok_api_key : scoped credential (two planes) ---
    create table(:dok_api_key, primary_key: false) do
      add(:dok_token_digest, :text, null: false)
      add(:dok_plane, :text, null: false, default: "tenant")
      add(:dok_scopes, :map, default: fragment("'{}'::jsonb"))
      add(:dok_minter_role, :text)
      add(:dok_revoked_at, :utc_datetime)
      # F3.4 — bounded API-key expiry (deny-on-read) + last-use observability.
      add(:dok_expires_at, :utc_datetime)
      add(:dok_last_used_at, :utc_datetime)

      add(
        :dok_membership_id,
        references(:dom_membership,
          column: :dom_id,
          name: "dok_api_key_dok_membership_id_fkey",
          type: :uuid,
          prefix: "public"
        )
      )

      add(:dok_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dok_org_id, :uuid, null: false)
      add(:dok_inserted_at, :utc_datetime, null: false)
      add(:dok_updated_at, :utc_datetime, null: false)
    end

    # --- don_invitation : a pending invite 🔒 (email vault-routed).
    #     ADR-035 §4.1/§4.2/§5 A5 (T05 hardening): `token_digest` (SHA-256 digest at
    #     rest, the ApiKey precedent) + `email_bidx` (the §4.1 non-reversible keyed-HMAC
    #     lookup — accept-time credential matching never needs a vault reveal) +
    #     `expires_at`/`accepted_at`/`revoked_at` (the 4-state lifecycle's terminal
    #     timestamps). Mirrors demo/driftwood's `harden_identity_invitation` shape,
    #     emitted directly (fresh app — no rename dance needed). ---
    create table(:don_invitation, primary_key: false) do
      add(:don_role, :text, default: "member")
      add(:don_status, :text, default: "pending")
      add(:don_token_digest, :text)
      add(:don_email_bidx, :text)
      add(:don_expires_at, :utc_datetime)
      add(:don_accepted_at, :utc_datetime)
      add(:don_revoked_at, :utc_datetime)
      add(:don_email, :text)
      add(:don_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:don_org_id, :uuid, null: false)
      add(:don_inserted_at, :utc_datetime, null: false)
      add(:don_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:don_invitation, [:don_token_digest]))

    # --- doc_credential : THE authentication principal (org-less; ADR-035). ---
    create table(:doc_credential, primary_key: false) do
      add(:doc_email_bidx, :text, null: false)
      add(:doc_password_hash, :text)
      add(:doc_hash_scheme, :text)
      add(:doc_verified_at, :utc_datetime)
      # ADR-035 §5 A7 (T07) — the TOTP 2FA columns the Identity Credential blueprint
      # declares. `pii_<abbrev>_totp_secret`/`pii_<abbrev>_recovery_codes` are 🔒
      # vault-routed (`:pii_secret` — `text` holding a `vt_*` token only, INV-1; the
      # scalar `pii_attribute` `pii_<abbrev>_<name>` storage prefix); the two
      # `*_totp_*_at` timestamps are plain non-PII. Without these four columns the
      # generated app has schema drift the moment TotpEnrollLive enrolls (the
      # driftwood `add_credential_totp_fields` migration, folded into this create).
      add(:pii_doc_totp_secret, :text)
      add(:pii_doc_recovery_codes, :text)
      add(:doc_totp_enabled_at, :utc_datetime)
      add(:doc_totp_last_verified_at, :utc_datetime)
      add(:doc_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:doc_org_id, :uuid)
      add(:doc_inserted_at, :utc_datetime, null: false)
      add(:doc_updated_at, :utc_datetime, null: false)
    end

    # ADR-035 §4.1 — the global "one account per email" invariant.
    create(unique_index(:doc_credential, [:doc_email_bidx]))

    # --- dot_auth_token : single-use, expiring, hashed-at-rest emailed secrets. ---
    create table(:dot_auth_token, primary_key: false) do
      add(:dot_token_digest, :text, null: false)
      add(:dot_context, :text, null: false)
      add(:dot_sent_to_bidx, :text)
      add(:dot_expires_at, :utc_datetime, null: false)
      add(:dot_consumed_at, :utc_datetime)

      add(
        :dot_credential_id,
        references(:doc_credential,
          column: :doc_id,
          name: "dot_auth_token_dot_credential_id_fkey",
          type: :uuid,
          prefix: "public"
        ),
        null: false
      )

      add(:dot_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dot_org_id, :uuid)
      add(:dot_inserted_at, :utc_datetime, null: false)
      add(:dot_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:dot_auth_token, [:dot_token_digest]))

    # --- dos_session : a revocable, DB-backed login session (org-less;
    #     ADR-035 §3.1/§4.3, T04). No PII: device_label is a bounded browser/OS-family
    #     string (never the raw user-agent, never an IP); token_digest is the SHA-256
    #     digest of the raw session token (the ApiKey token_digest precedent) — never
    #     vault-routed, never allowlisted. ---
    create table(:dos_session, primary_key: false) do
      add(:dos_token_digest, :text, null: false)
      add(:dos_last_seen_at, :utc_datetime)
      add(:dos_expires_at, :utc_datetime, null: false)
      add(:dos_revoked_at, :utc_datetime)
      add(:dos_device_label, :text)

      add(
        :dos_credential_id,
        references(:doc_credential,
          column: :doc_id,
          name: "dos_session_dos_credential_id_fkey",
          type: :uuid,
          prefix: "public"
        ),
        null: false
      )

      add(:dos_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dos_org_id, :uuid)
      # ADR-035 §4.3 A4 (T104) — microsecond precision so the concurrent-session
      # cap eviction sorts a total order (same-second sign-ins get a sub-second
      # creation key); mirrors the Identity.Session blueprint's usec inserted_at.
      add(:dos_inserted_at, :utc_datetime_usec, null: false)
      add(:dos_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:dos_session, [:dos_token_digest]))

    # --- doi_user_identity : the SSO link (org-less; ADR-035 §3.1/§5 A6, T06) —
    #     binds an external IdP subject (provider + opaque provider_uid) to a Credential.
    #     No PII: provider is a bounded name and provider_uid is an IdP-scoped opaque
    #     handle — the IdP-asserted email is used only transiently for a bidx lookup at
    #     link time and, on JIT signup, vaulted on the dou_user row; it is
    #     NEVER persisted on this table (INV-1). ---
    create table(:doi_user_identity, primary_key: false) do
      add(:doi_provider, :text, null: false)
      add(:doi_provider_uid, :text, null: false)
      add(:doi_linked_at, :utc_datetime, null: false)

      add(
        :doi_credential_id,
        references(:doc_credential,
          column: :doc_id,
          name: "doi_user_identity_doi_credential_id_fkey",
          type: :uuid,
          prefix: "public"
        ),
        null: false
      )

      add(:doi_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:doi_org_id, :uuid)
      add(:doi_inserted_at, :utc_datetime, null: false)
      add(:doi_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:doi_user_identity, [:doi_provider, :doi_provider_uid]))

    # --- dol_login_failure : the DURABLE brute-force failure counter (org-less;
    #     ADR-038 §6.4, T109). One row per (key_kind, key_value) — key_value is a
    #     non-reversible email_bidx HMAC or an opaque credential UUID, never PII. Makes
    #     the T103-shaped bounded login_failed signal survive a node restart. ---
    create table(:dol_login_failure, primary_key: false) do
      add(:dol_key_kind, :text, null: false)
      add(:dol_key_value, :text, null: false)
      add(:dol_failure_count, :integer, null: false, default: 1)
      add(:dol_window_started_at, :utc_datetime_usec, null: false)
      add(:dol_last_failed_at, :utc_datetime_usec, null: false)

      add(:dol_id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:dol_org_id, :uuid)
      add(:dol_inserted_at, :utc_datetime, null: false)
      add(:dol_updated_at, :utc_datetime, null: false)
    end

    create(unique_index(:dol_login_failure, [:dol_key_kind, :dol_key_value]))

    # ADR-035 §3.1 — additive, nullable FK on the already-created dou_user table.
    alter table(:dou_user) do
      add(:dou_credential_id, :uuid)
    end

    catalog_sync(@resources)
  end

  def down do
    catalog_sync_down(@resources)

    drop(table(:dol_login_failure))
    drop(table(:doi_user_identity))
    drop(table(:dos_session))
    drop(table(:dot_auth_token))
    drop(table(:doc_credential))
    drop(table(:don_invitation))
    drop(table(:dok_api_key))
    drop(table(:dor_role))
    drop(table(:dom_membership))
    drop(table(:dou_user))
    drop(table(:doo_org))
  end
end
