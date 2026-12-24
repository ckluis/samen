defmodule Samen.KmsDatabaseBackedTest do
  @moduledoc """
  What the managed key store (`Samen.Kms.DatabaseBacked`, ADR-057) adds to the contract every adapter passes in
  `kms_conformance_test.exs`: the first key and the store's identity, the master key behind a wrapped key, the facts a row
  states without one, and the refusals. Transactions and concurrent writers are in `kms_database_backed_commit_test.exs`.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias Samen.Kms
  alias Samen.Kms.{Binding, DatabaseBacked}
  alias Samen.Vault
  alias SamenCore.Support.FakeWrapper
  alias SamenCore.TestRepo, as: Repo

  @live "INSERT INTO pii_vault (token, subject_id, vault_name, field_name, ciphertext, label, state, inserted_at, updated_at) VALUES ('vt_00000000000000000000000000000001', 'someone', 'v', 'f', 'c', 'l', $1, now(), now())"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    start_supervised!({FakeWrapper, ["k1"]})
    before = for key <- [:vault_repo, :kms_adapter, :kms_wrapper], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :vault_repo, Repo)
    Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
    Binding.reset(Repo)

    on_exit(fn ->
      Binding.reset(Repo)

      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)
  end

  defp q(sql, params \\ []), do: Repo.query!(sql, params).rows
  defp subjects, do: List.flatten(q("SELECT kms_subject_id FROM kms_subject_key ORDER BY 1"))

  # another master key under the same name
  defp replace_master_key do
    stop_supervised!(FakeWrapper)
    start_supervised!({FakeWrapper, ["k1"]})
  end

  defp key!(subject) do
    {:ok, _} = DatabaseBacked.generate_subject_key(subject)
    {:ok, dek} = DatabaseBacked.unwrap(subject)
    dek
  end

  describe "a key in the table" do
    test "is wrapped, names its version, and opens in no other subject's row" do
      dek = key!("a")
      other = key!("b")

      assert [[wrapped, "k1", "k1"]] = q("SELECT kms_wrapped_key, kms_version, kms_first_version FROM kms_subject_key WHERE kms_subject_id = 'a'")
      assert :binary.match(wrapped, dek) == :nomatch

      q("UPDATE kms_subject_key SET kms_wrapped_key = $1 WHERE kms_subject_id = 'b'", [wrapped])
      assert {:error, :decrypt_failed} = DatabaseBacked.unwrap("b")
      assert {:ok, ^dek} = DatabaseBacked.unwrap("a")
      refute other == dek
    end

    test "is made under the current version, and one made under an earlier version still opens" do
      dek = key!("a")
      FakeWrapper.rotate("k2")
      key!("b")

      assert q("SELECT kms_subject_id, kms_version FROM kms_subject_key WHERE kms_subject_id IN ('a', 'b') ORDER BY 1") == [["a", "k1"], ["b", "k2"]]
      assert {:ok, ^dek} = DatabaseBacked.unwrap("a")
      assert {:ok, %{km_version: "k2"}} = DatabaseBacked.attest("b")
    end

    test "is in no log line and no telemetry event, and neither is it in what inspect shows" do
      test = self()
      handler = "kms-managed-store-#{System.unique_integer([:positive])}"
      :telemetry.attach(handler, [:samen_core, :test_repo, :query], fn _, _, meta, _ -> send(test, {:query, :erlang.term_to_binary(Map.delete(meta, :repo))}) end, nil)
      level = Logger.level()
      Logger.configure(level: :debug)

      on_exit(fn ->
        :telemetry.detach(handler)
        Logger.configure(level: level)
      end)

      log =
        capture_log(fn ->
          key!("a")
          {:ok, ["a", "sys:store"]} = DatabaseBacked.list_active_subjects()
          {:ok, _} = DatabaseBacked.attest("a")
          send(test, {:wrapped, for([wrapped] <- q("SELECT kms_wrapped_key FROM kms_subject_key"), do: wrapped)})
          Repo.query!("SELECT 'the control statement'", [], log: :debug)
        end)

      assert_received {:wrapped, [_, _] = keys}
      events = drain([])

      # POSITIVE CONTROL: the log and the event are listened to, and the test's own read of the column is in the events
      assert log =~ "the control statement"
      assert Enum.any?(events, fn event -> Enum.any?(keys, &(:binary.match(event, &1) != :nomatch)) end)

      [own | store_events] = Enum.reverse(events) |> Enum.drop_while(&(:binary.match(&1, hd(keys)) == :nomatch))
      assert :binary.match(own, hd(keys)) != :nomatch

      for key <- keys do
        for event <- store_events, do: assert(:binary.match(event, key) == :nomatch)
        for form <- [inspect(key), inspect(key, limit: :infinity), Base.encode16(key), Base.encode16(key, case: :lower)], do: refute(log =~ form)
        refute inspect(Repo.all(Samen.Kms.SubjectKeyRow, log: false), limit: :infinity, printable_limit: :infinity) =~ inspect(key, limit: :infinity)
      end
    end
  end

  defp drain(events) do
    receive do
      {:query, event} -> drain([event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  describe "the first key" do
    test "starts the store, whose identity stays when the master key changes and differs from another store's" do
      assert {:error, :store_missing} = DatabaseBacked.store_id()
      assert subjects() == []
      key!("a")
      assert subjects() == ["a", "sys:store"]
      assert {:ok, id} = DatabaseBacked.store_id()
      assert id =~ ~r/\A[0-9a-f]{64}\z/

      FakeWrapper.rotate("k2")
      key!("b")
      assert {:ok, ^id} = DatabaseBacked.store_id()

      FakeWrapper.outage(true)
      assert {:error, :unavailable} = DatabaseBacked.store_id()
      FakeWrapper.outage(false)

      q("ALTER TABLE kms_subject_key DISABLE TRIGGER USER")
      q("DELETE FROM kms_subject_key")
      assert {:ok, other} = DatabaseBacked.store_id(create?: true)
      refute other == id
      assert {:ok, ^other} = DatabaseBacked.store_id()
    end

    test "is not made beside live vault rows, or in a database bound to another store" do
      q(@live, ["active"])
      assert {:error, :unavailable} = DatabaseBacked.generate_subject_key("a")
      assert {:error, :unavailable} = DatabaseBacked.store_id(create?: true)
      assert {:error, :keys_missing} = DatabaseBacked.store_status()
      q("DELETE FROM pii_vault")

      q("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'another', now())")
      assert {:error, :unavailable} = DatabaseBacked.generate_subject_key("a")
      assert {:error, :keys_missing} = DatabaseBacked.store_status()
      assert subjects() == []
      q("DELETE FROM kms_store_binding")

      # POSITIVE CONTROL: erased rows need no key, and the same call makes one
      q(@live, ["shredded"])
      assert {:ok, _} = DatabaseBacked.generate_subject_key("a")
      assert subjects() == ["a", "sys:store"]
    end

    test "sys:store is a reserved subject: it is not erased" do
      key!("a")
      assert Kms.reserved_subject?("sys:store")
      assert {:error, :reserved_subject} = Kms.shred("sys:store")
      assert {:ok, %{state: :shredded}} = Kms.shred("a")
    end
  end

  describe "the master key" do
    test "another master key under a known name makes no key and opens none" do
      key!("a")
      replace_master_key()

      assert {:error, :decrypt_failed} = DatabaseBacked.unwrap("a")
      assert {:error, :unavailable} = DatabaseBacked.generate_subject_key("b")
      assert {:error, :master_key_mismatch} = DatabaseBacked.store_status()
      assert subjects() == ["a", "sys:store"]
    end

    test "without it nothing is opened or made, and what a row states is still said" do
      key!("a")
      key!("b")
      FakeWrapper.outage(true)

      assert {:error, :unavailable} = DatabaseBacked.unwrap("a")
      assert {:error, :unavailable} = DatabaseBacked.pseudonym("a", "a")
      assert {:error, :unavailable} = DatabaseBacked.generate_subject_key("c")
      assert {:error, :unavailable} = DatabaseBacked.store_status()

      assert {:ok, %{state: :active}} = DatabaseBacked.attest("a")
      assert {:ok, %{state: :absent}} = DatabaseBacked.attest("c")
      assert {:ok, %{state: :shredded}} = DatabaseBacked.shred("b")
      refute DatabaseBacked.key_material_present?("b")

      FakeWrapper.outage(false)
      assert {:ok, _} = DatabaseBacked.unwrap("a")
      assert :ok = DatabaseBacked.store_status()
    end

    test "a version that keys are wrapped under and the wrapper lacks is named by the status" do
      key!("a")
      FakeWrapper.rotate("k2")
      key!("b")
      assert :ok = DatabaseBacked.store_status()

      FakeWrapper.drop("k1")
      assert {:error, :unavailable} = DatabaseBacked.unwrap("a")
      assert {:ok, _} = DatabaseBacked.unwrap("b")
      assert {:error, :master_key_version_missing} = DatabaseBacked.store_status()

      # a version nobody's key is under any more is not missed; the store's own key is, by its own name
      for subject <- ["a", "sys:store"], do: {:ok, _} = DatabaseBacked.shred(subject)
      assert {:error, :store_key_unreadable} = DatabaseBacked.store_status()
    end

    test "a fleet handle key is not replaced while the master key is away" do
      {:ok, handle} = Samen.Fleet.SubjectKey.hmac("app", "org")
      FakeWrapper.outage(true)
      assert {:error, :unavailable} = Samen.Fleet.SubjectKey.hmac("app", "org")
      assert {:error, :unavailable} = Samen.Fleet.SubjectKey.hmac("second", "org")
      FakeWrapper.outage(false)
      assert {:ok, ^handle} = Samen.Fleet.SubjectKey.hmac("app", "org")
      assert subjects() == ["flt:subject:app", "sys:store"]
    end
  end

  describe "erasing" do
    test "clears the wrapped key and keeps the first and the last version on the tombstone" do
      key!("a")
      assert {:ok, %{attestation_id: id, km_version: nil}} = DatabaseBacked.shred("a")
      assert [["shredded", nil, "k1", "k1", ^id]] = q("SELECT kms_state, kms_wrapped_key, kms_version, kms_first_version, kms_attestation_id FROM kms_subject_key WHERE kms_subject_id = 'a'")
      assert {:ok, ["a"]} = DatabaseBacked.list_shredded_subjects()
      assert {:ok, ["sys:store"]} = DatabaseBacked.list_active_subjects()
    end

    test "that the database did not carry out is not reported as done" do
      key!("a")
      q("CREATE FUNCTION swallow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$")
      q("CREATE TRIGGER a_swallow BEFORE UPDATE ON kms_subject_key FOR EACH ROW EXECUTE FUNCTION swallow()")
      assert {:error, :key_material_not_destroyed} = DatabaseBacked.shred("a")
      assert DatabaseBacked.key_material_present?("a")

      q("DROP TRIGGER a_swallow ON kms_subject_key")
      assert {:ok, %{state: :shredded}} = DatabaseBacked.shred("a")
    end

    test "of a subject without a key is absent, and leaves no tombstone" do
      key!("a")
      assert {:error, :absent} = DatabaseBacked.shred("nobody")
      assert subjects() == ["a", "sys:store"]
    end

    test "is complete with respect to backups only when the declared retention has passed" do
      before = Application.fetch_env(:samen_core, :kms_key_backup_retention_days)
      on_exit(fn -> if match?({:ok, _}, before), do: Application.put_env(:samen_core, :kms_key_backup_retention_days, elem(before, 1)), else: Application.delete_env(:samen_core, :kms_key_backup_retention_days) end)

      key!("a")
      {:ok, attestation} = DatabaseBacked.shred("a")
      Application.delete_env(:samen_core, :kms_key_backup_retention_days)
      assert Vault.backup_exposure(attestation) == :retention_not_declared
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
      assert {:pending, _} = Vault.backup_exposure(attestation)
      assert Vault.backup_exposure(attestation, now: DateTime.add(attestation.destroyed_at, 31, :day)) == :complete
    end
  end

  test "a key that was moved to the file store is neither present, absent nor destroyed here" do
    key!("a")
    q("UPDATE kms_subject_key SET kms_state = 'exported', kms_wrapped_key = NULL WHERE kms_subject_id = 'a'")

    for answer <- [DatabaseBacked.attest("a"), DatabaseBacked.unwrap("a"), DatabaseBacked.shred("a"), DatabaseBacked.generate_subject_key("a")] do
      assert answer == {:error, :unavailable}
    end

    assert DatabaseBacked.key_material_present?("a")
    assert {:ok, ["sys:store"]} = DatabaseBacked.list_active_subjects()
    assert {:ok, []} = DatabaseBacked.list_shredded_subjects()
  end

  test "the vault stores, reveals and erases through it, and binds the database to it" do
    assert {:ok, token} = Vault.store_field("person", :pii_name, :name, "Grace", Repo)
    assert {:ok, "Grace"} = Vault.reveal(Samen.Masked.new(token, :pii_name), Repo, subject_id: "person")
    {:ok, id} = DatabaseBacked.store_id()
    assert {:bound, ^id} = Binding.state(Repo)

    assert {:ok, _} = Vault.shred("person")
    assert {:error, :shredded} = Vault.reveal(Samen.Masked.new(token, :pii_name), Repo, subject_id: "person")
    assert {:error, :shredded} = Vault.store_field("person", :pii_name, :name, "Grace", Repo)
    assert {:ok, _} = Vault.store_field("another", :pii_name, :name, "Ada", Repo)
  end

  describe "a production build" do
    test "starts on the adapter when its wrapper is ready; a setting that is no key store is refused with both named" do
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :prod end)
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :dev end)

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.NoSuchStore)
      error = assert_raise RuntimeError, fn -> capture_log(fn -> Kms.assert_prod_adapter_ready!(fn -> :prod end) end) end
      assert error.message =~ "Samen.Kms.FileBacked or Samen.Kms.DatabaseBacked"
      refute error.message =~ "SAMEN_KMS_KEY_DIR is an absolute path"
    end
  end

  describe "a store that cannot be read" do
    test "is unavailable everywhere, and no key is said to be gone" do
      key!("a")
      {:ok, _} = DatabaseBacked.shred("a")
      refute DatabaseBacked.key_material_present?("a")

      Application.delete_env(:samen_core, :vault_repo)

      for answer <- [
            DatabaseBacked.attest("a"),
            DatabaseBacked.unwrap("a"),
            DatabaseBacked.shred("a"),
            DatabaseBacked.generate_subject_key("a"),
            DatabaseBacked.list_active_subjects(),
            DatabaseBacked.list_shredded_subjects(),
            DatabaseBacked.store_id()
          ] do
        assert answer == {:error, :unavailable}
      end

      assert DatabaseBacked.key_material_present?("a")
      assert {:error, :vault_repo_missing} = DatabaseBacked.store_status()
    end

    test "names the missing tables, and a repo that is not running" do
      assert :ok = DatabaseBacked.store_status()
      q("DELETE FROM samen_schema_version WHERE sch_component = 'samen_kms_store'")
      assert {:error, :tables_missing} = DatabaseBacked.store_status()

      Application.put_env(:samen_core, :vault_repo, Samen.SchemaScratch.Repo)
      assert {:error, :database_unreadable} = DatabaseBacked.store_status()
      assert {:error, :unavailable} = DatabaseBacked.attest("a")
    end
  end
end
