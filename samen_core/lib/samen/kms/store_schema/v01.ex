defmodule Samen.Kms.StoreSchema.V01 do
  @moduledoc false
  # Step 1 of the `samen_kms_store` component (ADR-057). FROZEN once released: a change is step 2.
  #
  # | table | one row per | holds |
  # |---|---|---|
  # | `kms_subject_key` | subject | the wrapped key, the version it is wrapped under, the first version it ever had; or a tombstone |
  # | `kms_key_version` | master key version | its name and a check value that only this master key opens |
  # | `kms_store_state` | database (one row) | what the start check, a restore and an import record about the store |
  #
  # What the database itself refuses, whoever writes:
  #
  #   * a state and a wrapped key that do not belong together: only an `active` row has a wrapped key, only a `shredded` row a
  #     destruction time and an attestation id;
  #   * any change to a `shredded` row, a change of a row's subject or first version, and a `DELETE` or `TRUNCATE` of the table:
  #     an erasure stays on record;
  #   * a key under a version that `kms_key_version` does not name.
  #
  # The owner of the tables can remove these rules. The tables are never an Ash resource, never in the catalog and never in a
  # publication (`Samen.Kms.StoreCheck`).
  #
  # Rolling back drops the tables only while no subject has a row. With rows it is refused, with or without the consent variable:
  # the keys are what makes the protected fields readable.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, Ctx, Rollback, RollbackRefused, Version}

  @tables ["kms_key_version", "kms_subject_key", "kms_store_state"]
  @groups [key_store: @tables]

  @impl true
  def tables, do: @tables

  @doc "The tables of the one adoption group."
  @spec groups() :: keyword([String.t()])
  def groups, do: @groups

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["the tables of the managed key store; empty until the store makes its first key"]}

  @impl true
  def up(%Ctx{} = ctx) do
    unless MapSet.member?(ctx.existing, Version.table()), do: Ecto.Migration.execute(Version.create_sql())

    {origin, notes} = Adopt.ensure(ctx, @tables, fn -> Enum.each(create_sql(), &Ecto.Migration.execute/1) end)
    release = to_string(Application.spec(:samen_core, :vsn))
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, %{"key_store" => Atom.to_string(origin)}, release))
    {:ok, notes}
  end

  @impl true
  def down(%Ctx{} = ctx) do
    refuse_with_keys!(ctx)

    for {_group, tables} <- Rollback.created!(ctx, @groups) do
      for table <- Enum.reverse(tables), do: Ecto.Migration.execute("DROP TABLE #{table}")
      for function <- ["kms_subject_key_guard_row()", "kms_subject_key_refuse_truncate()"], do: Ecto.Migration.execute("DROP FUNCTION #{function}")
    end

    for sql <- Version.remove_sql(ctx.component), do: Ecto.Migration.execute(sql)
    :ok
  end

  # locked to the end of the migration, so no key is made between the look and the drop
  defp refuse_with_keys!(ctx) do
    if MapSet.member?(ctx.existing, "kms_subject_key") do
      ctx.repo.query!("LOCK TABLE kms_subject_key IN ACCESS EXCLUSIVE MODE")

      if ctx.repo.query!("SELECT 1 FROM kms_subject_key LIMIT 1").num_rows > 0 do
        raise RollbackRefused,
          message:
            "Samen.Kms.StoreSchema: refusing to drop kms_subject_key, which holds the keys of this app's people. Without them no " <>
              "protected field can be read again. The table is not dropped by a rollback, with or without consent. Nothing was changed."
      end
    end
  end

  defp create_sql do
    [
      """
      CREATE TABLE kms_key_version (
        kms_version     TEXT        NOT NULL,
        kms_check_value BYTEA       NOT NULL,
        kms_created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
        kms_retired_at  TIMESTAMPTZ,
        CONSTRAINT kms_key_version_pkey PRIMARY KEY (kms_version),
        CONSTRAINT kms_key_version_name CHECK (kms_version ~ '^[a-z][a-z0-9_-]{0,62}$')
      )
      """,
      """
      CREATE TABLE kms_subject_key (
        kms_subject_id     TEXT        NOT NULL,
        kms_state          TEXT        NOT NULL,
        kms_wrapped_key    BYTEA,
        kms_version        TEXT        NOT NULL,
        kms_first_version  TEXT        NOT NULL,
        kms_destroyed_at   TIMESTAMPTZ,
        kms_attestation_id TEXT,
        kms_created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
        CONSTRAINT kms_subject_key_pkey PRIMARY KEY (kms_subject_id),
        CONSTRAINT kms_subject_key_version_fkey FOREIGN KEY (kms_version) REFERENCES kms_key_version (kms_version),
        CONSTRAINT kms_subject_key_first_version_fkey FOREIGN KEY (kms_first_version) REFERENCES kms_key_version (kms_version),
        CONSTRAINT kms_subject_key_state CHECK (
          CASE kms_state
            WHEN 'active'   THEN kms_wrapped_key IS NOT NULL AND kms_destroyed_at IS NULL AND kms_attestation_id IS NULL
            WHEN 'shredded' THEN kms_wrapped_key IS NULL AND kms_destroyed_at IS NOT NULL AND kms_attestation_id IS NOT NULL
            WHEN 'exported' THEN kms_wrapped_key IS NULL AND kms_destroyed_at IS NULL AND kms_attestation_id IS NULL
            ELSE false
          END
        )
      )
      """,
      """
      CREATE FUNCTION kms_subject_key_guard_row() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'kms_subject_key: a row is never deleted';
        END IF;
        IF OLD.kms_state = 'shredded' THEN
          RAISE EXCEPTION 'kms_subject_key: the row of an erased subject is never changed';
        END IF;
        IF NEW.kms_subject_id <> OLD.kms_subject_id OR NEW.kms_first_version <> OLD.kms_first_version THEN
          RAISE EXCEPTION 'kms_subject_key: the subject and the first version of a row are never changed';
        END IF;
        RETURN NEW;
      END $$
      """,
      """
      CREATE TRIGGER kms_subject_key_guard_row_tg
      BEFORE UPDATE OR DELETE ON kms_subject_key
      FOR EACH ROW EXECUTE FUNCTION kms_subject_key_guard_row()
      """,
      """
      CREATE FUNCTION kms_subject_key_refuse_truncate() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'kms_subject_key: a row is never deleted';
      END $$
      """,
      """
      CREATE TRIGGER kms_subject_key_truncate_tg
      BEFORE TRUNCATE ON kms_subject_key
      FOR EACH STATEMENT EXECUTE FUNCTION kms_subject_key_refuse_truncate()
      """,
      """
      CREATE TABLE kms_store_state (
        kms_id             INTEGER     NOT NULL DEFAULT 1,
        kms_fingerprint    JSONB,
        kms_fingerprint_at TIMESTAMPTZ,
        kms_restore        JSONB,
        kms_import         JSONB,
        kms_updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
        CONSTRAINT kms_store_state_pkey PRIMARY KEY (kms_id),
        CONSTRAINT kms_store_state_one_row CHECK (kms_id = 1)
      )
      """
    ]
  end
end
