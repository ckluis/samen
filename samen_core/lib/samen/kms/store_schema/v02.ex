defmodule Samen.Kms.StoreSchema.V02 do
  @moduledoc false
  # Step 2 of the `samen_kms_store` component (ADR-057 §7): what a rotation of the master key records. FROZEN once released.
  #
  #   * `kms_key_version.kms_superseded_at`: when the last key left this version for a newer one. A backup taken earlier may hold
  #     a key wrapped under it;
  #   * `kms_key_copy`: one row per version and keeper (1 or 2, the two people who each keep a copy of the master key), with the time
  #     the keeper showed the copy and the time the keeper said it was destroyed. No name of a person is in it.
  #
  # What the database itself refuses, whoever writes:
  #
  #   * a wrapped key under a retired version;
  #   * a change of a version's name, check value or creation time, any change to a retired version, and the `DELETE` of a version.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, Ctx, Rollback, Version}

  @tables ["kms_key_copy"]
  @groups [key_copies: @tables]

  @impl true
  def tables, do: @tables

  @doc "The tables of the one adoption group."
  @spec groups() :: keyword([String.t()])
  def groups, do: @groups

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["what a rotation of the master key records; empty until the first one"]}

  @impl true
  def up(%Ctx{} = ctx) do
    {origin, notes} = Adopt.ensure(ctx, @tables, fn -> Ecto.Migration.execute(copy_sql()) end)
    Enum.each(version_sql(), &Ecto.Migration.execute/1)
    release = to_string(Application.spec(:samen_core, :vsn))
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, %{"key_copies" => Atom.to_string(origin)}, release))
    {:ok, notes}
  end

  @impl true
  def down(%Ctx{} = ctx) do
    for {_group, tables} <- Rollback.created!(ctx, @groups), table <- tables, do: Ecto.Migration.execute("DROP TABLE #{table}")

    for sql <- [
          "DROP TRIGGER kms_subject_key_live_version_tg ON kms_subject_key",
          "DROP FUNCTION kms_subject_key_live_version()",
          "DROP TRIGGER kms_key_version_guard_tg ON kms_key_version",
          "DROP FUNCTION kms_key_version_guard()",
          "ALTER TABLE kms_key_version DROP COLUMN kms_superseded_at"
        ],
        do: Ecto.Migration.execute(sql)

    :ok
  end

  defp copy_sql do
    """
    CREATE TABLE kms_key_copy (
      kms_version      TEXT     NOT NULL,
      kms_holder       SMALLINT NOT NULL,
      kms_stored_at    TIMESTAMPTZ,
      kms_destroyed_at TIMESTAMPTZ,
      CONSTRAINT kms_key_copy_pkey PRIMARY KEY (kms_version, kms_holder),
      CONSTRAINT kms_key_copy_version_fkey FOREIGN KEY (kms_version) REFERENCES kms_key_version (kms_version),
      CONSTRAINT kms_key_copy_holder CHECK (kms_holder IN (1, 2)),
      CONSTRAINT kms_key_copy_said CHECK (kms_stored_at IS NOT NULL OR kms_destroyed_at IS NOT NULL)
    )
    """
  end

  defp version_sql do
    [
      "ALTER TABLE kms_key_version ADD COLUMN kms_superseded_at TIMESTAMPTZ",
      # FOR SHARE waits for a retirement that is being written, and one that starts later waits for this row
      """
      CREATE FUNCTION kms_subject_key_live_version() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.kms_wrapped_key IS NOT NULL THEN
          PERFORM 1 FROM kms_key_version WHERE kms_version = NEW.kms_version AND kms_retired_at IS NULL FOR SHARE;
          IF NOT FOUND THEN
            RAISE EXCEPTION 'kms_subject_key: no key is wrapped under a retired or unknown master key version';
          END IF;
        END IF;
        RETURN NEW;
      END $$
      """,
      """
      CREATE TRIGGER kms_subject_key_live_version_tg
      BEFORE INSERT OR UPDATE ON kms_subject_key
      FOR EACH ROW EXECUTE FUNCTION kms_subject_key_live_version()
      """,
      """
      CREATE FUNCTION kms_key_version_guard() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          RAISE EXCEPTION 'kms_key_version: a version is never deleted';
        END IF;
        IF OLD.kms_retired_at IS NOT NULL THEN
          RAISE EXCEPTION 'kms_key_version: a retired version is never changed';
        END IF;
        IF NEW.kms_version <> OLD.kms_version OR NEW.kms_check_value <> OLD.kms_check_value OR NEW.kms_created_at <> OLD.kms_created_at THEN
          RAISE EXCEPTION 'kms_key_version: the name, the check value and the creation time of a version are never changed';
        END IF;
        RETURN NEW;
      END $$
      """,
      """
      CREATE TRIGGER kms_key_version_guard_tg
      BEFORE UPDATE OR DELETE ON kms_key_version
      FOR EACH ROW EXECUTE FUNCTION kms_key_version_guard()
      """
    ]
  end
end
