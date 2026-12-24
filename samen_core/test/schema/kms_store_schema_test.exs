defmodule Samen.Kms.StoreSchemaTest do
  @moduledoc """
  The schema component of the managed key store (ADR-057), run for real through `Ecto.Migrator` against a scratch database:
  what it builds equals the committed snapshot, it keeps its own row beside the kernel's in `samen_schema_version`, the
  database refuses what would undo an erasure, and a rollback never drops a key.
  """
  use ExUnit.Case, async: false

  alias Samen.Kms.{StoreCheck, StoreSchema}
  alias Samen.Schema.{Introspect, RollbackRefused, Snapshot, Version}
  alias Samen.SchemaScratch, as: Scratch

  @kernel 20_300_102_000_000
  @store 20_300_104_000_000
  @rotation 20_300_105_000_000
  # the tables of the first step
  @first Samen.Kms.StoreSchema.V01.tables()

  defmodule KernelDelegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Store do
    use Ecto.Migration
    def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 1)
    def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 0)
  end

  defmodule Rotation do
    use Ecto.Migration
    def up, do: Samen.Kms.StoreSchema.up(__MODULE__, version: 2)
    def down, do: Samen.Kms.StoreSchema.down(__MODULE__, version: 1)
  end

  setup_all do
    Scratch.start_all!("kmsstore")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp store(direction \\ :up), do: Scratch.migrate(repo(), [{@store, Store}], direction)
  defp rotation(direction \\ :up), do: Scratch.migrate(repo(), [{@rotation, Rotation}], direction)
  defp kernel(direction \\ :up), do: Scratch.migrate(repo(), [{@kernel, KernelDelegate}], direction)
  defp versions, do: q("SELECT sch_component, sch_version FROM samen_schema_version ORDER BY 1")
  defp present, do: Enum.filter(StoreSchema.tables(), &MapSet.member?(Introspect.table_names(repo()), &1))

  defp keys! do
    q("INSERT INTO kms_key_version (kms_version, kms_check_value) VALUES ('k1', 'c'), ('k2', 'c')")
    q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_wrapped_key, kms_version, kms_first_version) VALUES ('live', 'active', 'w', 'k1', 'k1')")

    q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_version, kms_first_version, kms_destroyed_at, kms_attestation_id) VALUES ('erased', 'shredded', 'k2', 'k1', now(), 'a')")
  end

  defp refused(sql) do
    assert_raise(Postgrex.Error, fn -> q(sql) end).postgres
  end

  test "what the step builds equals the committed snapshot, and it is stamped in a row of its own" do
    store()
    built = Introspect.snapshot(repo(), @first, app_role: Scratch.role())

    if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
      path = Path.expand("../../priv/samen/schema/samen_kms_store/v01.json", __DIR__)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Snapshot.encode(built))
    end

    assert Enum.sort(Map.keys(built)) == Enum.sort(@first)
    assert built == Snapshot.load!(1, StoreSchema.id())
    assert versions() == [["samen_kms_store", 1]]
    assert StoreSchema.installed(repo()) == 1
    assert StoreCheck.run(repo(), []) == []
    # a snapshot is the component's own: the kernel's is another file
    refute Map.has_key?(Snapshot.load!(1), "kms_subject_key")
  end

  test "it lives beside the kernel schema in either order, and each rolls back alone" do
    store()
    kernel()
    assert versions() == [["samen", 1], ["samen_kms_store", 1]]

    kernel(:down)
    assert versions() == [["samen_kms_store", 1]]
    assert present() == @first

    kernel()
    store(:down)
    assert versions() == [["samen", 1]]
    assert present() == []

    store()
    assert versions() == [["samen", 1], ["samen_kms_store", 1]]
    assert StoreCheck.run(repo(), []) == []
  end

  test "a version table that has gained a column takes the store's row, and the column is left alone" do
    q(Version.create_sql())
    q("ALTER TABLE samen_schema_version ADD COLUMN sch_names JSONB NOT NULL DEFAULT '{}'::jsonb")
    q("INSERT INTO samen_schema_version (sch_component, sch_version, sch_release, sch_names) VALUES ('samen', 1, '0', '{\"a\": 1}')")

    store()
    assert q("SELECT sch_component, sch_version, sch_names FROM samen_schema_version ORDER BY 1") == [["samen", 1, %{"a" => 1}], ["samen_kms_store", 1, %{}]]
    store(:down)
    assert q("SELECT sch_component, sch_names FROM samen_schema_version") == [["samen", %{"a" => 1}]]
  end

  test "the row of an erased subject is never changed, and no row is ever deleted" do
    store()
    keys!()

    for sql <- [
          "UPDATE kms_subject_key SET kms_state = 'active', kms_wrapped_key = 'w', kms_destroyed_at = NULL, kms_attestation_id = NULL WHERE kms_subject_id = 'erased'",
          "UPDATE kms_subject_key SET kms_attestation_id = 'b' WHERE kms_subject_id = 'erased'",
          "UPDATE kms_subject_key SET kms_version = 'k1' WHERE kms_subject_id = 'erased'"
        ] do
      assert refused(sql).message =~ "the row of an erased subject is never changed"
    end

    for sql <- ["DELETE FROM kms_subject_key WHERE kms_subject_id = 'erased'", "DELETE FROM kms_subject_key WHERE kms_subject_id = 'live'", "TRUNCATE kms_subject_key"] do
      assert refused(sql).message =~ "a row is never deleted"
    end

    for sql <- ["UPDATE kms_subject_key SET kms_subject_id = 'other' WHERE kms_subject_id = 'live'", "UPDATE kms_subject_key SET kms_first_version = 'k2' WHERE kms_subject_id = 'live'"] do
      assert refused(sql).message =~ "are never changed"
    end

    # POSITIVE CONTROL: a live row takes a new wrap, and an erasure
    q("UPDATE kms_subject_key SET kms_wrapped_key = 'x', kms_version = 'k2' WHERE kms_subject_id = 'live'")
    q("UPDATE kms_subject_key SET kms_state = 'shredded', kms_wrapped_key = NULL, kms_destroyed_at = now(), kms_attestation_id = 'c' WHERE kms_subject_id = 'live'")
    assert q("SELECT kms_subject_id, kms_state, kms_version, kms_first_version FROM kms_subject_key ORDER BY 1") == [["erased", "shredded", "k2", "k1"], ["live", "shredded", "k2", "k1"]]
  end

  test "a state and a wrapped key that do not belong together are refused" do
    store()
    keys!()
    insert = "INSERT INTO kms_subject_key (kms_subject_id, kms_version, kms_first_version, kms_state, kms_wrapped_key, kms_destroyed_at, kms_attestation_id) VALUES "

    for values <- [
          "('s', 'k1', 'k1', 'shredded', 'w', now(), 'a')",
          "('s', 'k1', 'k1', 'shredded', NULL, NULL, 'a')",
          "('s', 'k1', 'k1', 'shredded', NULL, now(), NULL)",
          "('s', 'k1', 'k1', 'active', NULL, NULL, NULL)",
          "('s', 'k1', 'k1', 'active', 'w', now(), NULL)",
          "('s', 'k1', 'k1', 'exported', 'w', NULL, NULL)",
          "('s', 'k1', 'k1', 'lost', NULL, NULL, NULL)"
        ] do
      assert refused(insert <> values).constraint == "kms_subject_key_state"
    end

    assert refused(insert <> "('s', 'k9', 'k1', 'active', 'w', NULL, NULL)").constraint == "kms_subject_key_version_fkey"
    assert refused("INSERT INTO kms_store_state (kms_id) VALUES (2)").constraint == "kms_store_state_one_row"

    q(insert <> "('s', 'k1', 'k1', 'exported', NULL, NULL, NULL)")
    q("INSERT INTO kms_store_state DEFAULT VALUES")
  end

  test "a rollback with a key in the table is refused, with or without consent" do
    store()
    keys!()
    on_exit(fn -> System.delete_env("SAMEN_SCHEMA_ALLOW_DATA_LOSS") end)

    for consent <- ["0", "1"] do
      System.put_env("SAMEN_SCHEMA_ALLOW_DATA_LOSS", consent)
      error = assert_raise RollbackRefused, fn -> store(:down) end
      assert error.message =~ "kms_subject_key"
      assert present() == @first
      assert versions() == [["samen_kms_store", 1]]
    end
  end

  test "tables that differ from the snapshot are refused, and tables that match are taken over" do
    store()
    q("DELETE FROM samen_schema_version")
    q("DELETE FROM schema_migrations WHERE version = #{@store}")
    store()
    assert versions() == [["samen_kms_store", 1]]
    assert Version.groups(repo(), "samen_kms_store") == %{"key_store" => "adopted"}

    q("DELETE FROM samen_schema_version")
    q("DELETE FROM schema_migrations WHERE version = #{@store}")
    q("ALTER TABLE kms_subject_key DISABLE TRIGGER kms_subject_key_guard_row_tg")
    assert_raise Samen.Schema.AdoptionError, ~r/kms_subject_key_guard_row_tg/, fn -> store() end
  end

  describe "step 2, what a rotation records" do
    test "what it builds equals the committed snapshot; it rolls back to step 1, and a confirmation is not dropped without consent" do
      store()
      rotation()
      built = Introspect.snapshot(repo(), StoreSchema.tables(), app_role: Scratch.role())

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1",
        do: File.write!(Path.expand("../../priv/samen/schema/samen_kms_store/v02.json", __DIR__), Snapshot.encode(built))

      assert built == Snapshot.load!(2, StoreSchema.id())
      assert versions() == [["samen_kms_store", 2]]
      assert StoreSchema.installed(repo()) == StoreSchema.current_version()
      assert StoreCheck.run(repo(), []) == []

      keys!()
      q("INSERT INTO kms_key_copy (kms_version, kms_holder, kms_stored_at) VALUES ('k1', 1, now())")
      assert_raise RollbackRefused, ~r/kms_key_copy/, fn -> rotation(:down) end
      assert versions() == [["samen_kms_store", 2]]

      q("DELETE FROM kms_key_copy")
      rotation(:down)
      assert versions() == [["samen_kms_store", 1]]
      assert Introspect.snapshot(repo(), @first, app_role: Scratch.role()) == Snapshot.load!(1, StoreSchema.id())
      assert q("SELECT count(*) FROM kms_subject_key") == [[2]]
    end

    test "no key is wrapped under a retired version, and a retired version stays as it is" do
      store()
      rotation()
      keys!()
      insert = "INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_wrapped_key, kms_version, kms_first_version) VALUES "
      # POSITIVE CONTROL: the version takes keys until it is retired
      q(insert <> "('one', 'active', 'w', 'k2', 'k2')")
      q("UPDATE kms_key_version SET kms_superseded_at = now() WHERE kms_version = 'k2'")
      q("UPDATE kms_key_version SET kms_retired_at = now() WHERE kms_version = 'k2'")

      assert refused(insert <> "('two', 'active', 'w', 'k2', 'k2')").message =~ "no key is wrapped under a retired"
      assert refused("UPDATE kms_subject_key SET kms_version = 'k2' WHERE kms_subject_id = 'live'").message =~ "no key is wrapped under a retired"
      # an erasure still clears the key
      q("UPDATE kms_subject_key SET kms_state = 'shredded', kms_wrapped_key = NULL, kms_destroyed_at = now(), kms_attestation_id = 'c' WHERE kms_subject_id = 'one'")

      assert refused("UPDATE kms_key_version SET kms_retired_at = NULL WHERE kms_version = 'k2'").message =~ "a retired version is never changed"
      assert refused("UPDATE kms_key_version SET kms_check_value = 'd' WHERE kms_version = 'k1'").message =~ "are never changed"
      assert refused("DELETE FROM kms_key_version WHERE kms_version = 'k1'").message =~ "a version is never deleted"
      assert refused("INSERT INTO kms_key_copy (kms_version, kms_holder, kms_stored_at) VALUES ('k1', 3, now())").constraint == "kms_key_copy_holder"
      assert refused("INSERT INTO kms_key_copy (kms_version, kms_holder) VALUES ('k1', 1)").constraint == "kms_key_copy_said"
    end

    test "a key that is being written under a version holds off its retirement" do
      store()
      rotation()
      keys!()
      [[database]] = q("SELECT current_database()")
      {:ok, other} = SamenCore.TestRepo.config() |> Keyword.drop([:pool, :name]) |> Keyword.merge(pool_size: 1, database: database) |> Postgrex.start_link()
      take = fn -> Postgrex.query(other, "SELECT 1 FROM kms_key_version WHERE kms_version = 'k2' FOR UPDATE NOWAIT", []) end

      repo().transaction(fn ->
        q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_wrapped_key, kms_version, kms_first_version) VALUES ('new', 'active', 'w', 'k2', 'k2')")
        assert {:error, %{postgres: %{code: :lock_not_available}}} = take.()
        # a no-key update of the version, as the retirement is, waits as well
        assert {:error, %{postgres: %{code: :lock_not_available}}} =
                 Postgrex.query(other, "SELECT 1 FROM kms_key_version WHERE kms_version = 'k2' FOR NO KEY UPDATE NOWAIT", [])
      end)

      assert {:ok, _} = take.()
      GenServer.stop(other)
    end
  end
end
