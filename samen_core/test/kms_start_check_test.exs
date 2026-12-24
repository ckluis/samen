defmodule Samen.KmsStartCheckTest do
  @moduledoc """
  An app on the managed key store (ADR-057) starts only when its keys can be opened: every reason it is refused for, each beside
  a start that goes on. The check runs where the server starts (`Samen.Schema.Status.checked/4`) and where a server command
  starts (`Samen.Identity.AccountBoot.start!/3`); a key store command runs all the same, because it is the way out.
  A key store without a check of its own, such as the file store, starts as before.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/store_health.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/database_backed.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/store_words.ex
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Identity.AccountBoot
  alias Samen.Kms
  alias Samen.Kms.{Binding, DatabaseBacked, Keyring, StoreWords}
  alias Samen.Schema.Status
  alias SamenCore.Support.FakeWrapper
  alias SamenCore.TestRepo, as: Repo

  @live "INSERT INTO pii_vault (token, subject_id, vault_name, field_name, ciphertext, label, state, inserted_at, updated_at) VALUES ('vt_00000000000000000000000000000001', 'someone', 'v', 'f', 'c', 'l', 'active', now(), now())"
  @settings [:vault_repo, :kms_adapter, :kms_wrapper]

  defmodule Bare do
    @moduledoc false
    # a key store without a check of its own and without words of its own
  end

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!({FakeWrapper, ["k1"]})
    before = for key <- @settings, do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :vault_repo, Repo)
    Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
    Binding.reset(Repo)

    on_exit(fn ->
      Binding.reset(Repo)
      Samen.Kms.RecordedLost.reset(Repo)

      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)
  end

  defp q(sql, params \\ []), do: Repo.query!(sql, params).rows
  defp key!(subject), do: {:ok, _} = DatabaseBacked.generate_subject_key(subject)

  # Start as the server does. `:started`, or the message of the refusal; a refused start leaves no supervisor running.
  defp start(opts \\ []) do
    {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)

    try do
      assert {:ok, ^supervisor} = Status.checked({:ok, supervisor}, Repo, true, opts)
      Samen.Kms.RecordedLost.await_idle()
      Supervisor.stop(supervisor)
      :started
    rescue
      e in Kms.StartRefused ->
        refute Process.alive?(supervisor)
        e.message
    end
  end

  # what both starts say, the server's and a server command's
  defp refusal do
    {message, log} = with_log(fn -> start() end)
    assert is_binary(message), "the app started"
    assert log =~ message
    assert message =~ "Samen.Kms refuses to start"

    capture_log(fn ->
      assert_raise Kms.StartRefused, message, fn -> AccountBoot.start!(:samen_core, Repo) end
      # a key store command starts and says it in its own report
      assert :ok = AccountBoot.start!(:samen_core, Repo, binding: :report)
    end)

    message
  end

  defp started?, do: with_log(fn -> start() end) |> elem(0) == :started and AccountBoot.start!(:samen_core, Repo) == :ok

  describe "the app starts" do
    test "on a store that has made no key yet, on one that holds the keys, and with a second master key in the keyring" do
      assert started?()
      key!("a")
      assert started?()
      FakeWrapper.rotate("k2")
      key!("b")
      assert started?()
    end

    test "and the check makes no key and changes no row" do
      assert started?()
      assert q("SELECT count(*) FROM kms_subject_key") == [[0]]
      key!("a")
      before = q("SELECT * FROM kms_subject_key ORDER BY 1") ++ q("SELECT * FROM kms_key_version")
      assert started?()
      assert q("SELECT * FROM kms_subject_key ORDER BY 1") ++ q("SELECT * FROM kms_key_version") == before
    end
  end

  describe "the app is refused" do
    test "with a master key that is not the one recorded under its name" do
      key!("a")
      assert started?()
      stop_supervised!(FakeWrapper)
      start_supervised!({FakeWrapper, ["k1"]})
      text = refusal()
      assert text =~ "the master key k1 is not the one this database recorded under that name"
      # a key service has no variable to name
      refute text =~ "SAMEN_KMS_MASTER_KEYS"
      assert {:error, :master_key_mismatch} = DatabaseBacked.store_status()
    end

    test "without a master key that people's keys are wrapped under: it names the version and how many people" do
      for subject <- ["a", "b", "gone"], do: key!(subject)
      {:ok, _} = DatabaseBacked.shred("gone")
      FakeWrapper.rotate("k2")
      key!("c")
      assert started?()

      FakeWrapper.drop("k1")
      text = refusal()
      assert text =~ "the master key k1 is not among the master keys of this app, and the keys of 2 people are wrapped under it"
      refute text =~ "k2"
      # nobody can be told that a missing key is made again
      assert text =~ "No other key opens them"
    end

    test "without a master key that only the app's own keys are wrapped under" do
      key!("sys:bidx")
      FakeWrapper.rotate("k2")
      key!("a")
      FakeWrapper.drop("k1")
      assert refusal() =~ "the master key k1 is not among the master keys of this app, and 2 keys of the app itself are wrapped under it"
      {:ok, _} = DatabaseBacked.shred("sys:bidx")
      assert refusal() =~ "and 1 key of the app itself is wrapped under it"
    end

    test "with a retired master key still among its master keys; taken away, the app starts" do
      key!("a")
      FakeWrapper.rotate("k2")
      key!("b")
      for subject <- ["a", "sys:store"], do: rewrap(subject, "k1", "k2")
      assert started?()

      q("UPDATE kms_key_version SET kms_retired_at = '2026-01-02T03:04:05Z' WHERE kms_version = 'k1'")
      text = refusal()
      assert text =~ "The master key k1 was retired on 2026-01-02 and is still among the master keys of this app"
      assert {:error, :master_key_retired} = DatabaseBacked.store_status()

      FakeWrapper.drop("k1")
      assert started?()
    end

    test "when the store's own key does not open under the master key that is there" do
      key!("a")
      key!("b")
      assert started?()
      q("UPDATE kms_subject_key SET kms_wrapped_key = (SELECT kms_wrapped_key FROM kms_subject_key WHERE kms_subject_id = 'b') WHERE kms_subject_id = 'sys:store'")
      assert refusal() =~ "the key store's own key does not open"
      assert {:error, :store_key_unreadable} = DatabaseBacked.store_status()
    end

    test "without the tables" do
      assert started?()
      q("DELETE FROM samen_schema_version WHERE sch_component = 'samen_kms_store'")
      text = refusal()
      assert text =~ "the tables of the managed key store are not in this database"
      assert text =~ "Samen.Kms.StoreSchema"
    end

    test "with an empty store beside live protected data, and no key is made" do
      assert started?()
      q(@live)
      text = refusal()
      assert text =~ "the managed key store is empty and this database holds data whose keys are in another key store"
      assert text =~ "restore"
      assert q("SELECT count(*) FROM kms_subject_key") == [[0]]
    end

    test "with an empty store in a database that is bound to another key store" do
      q("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'another', now())")
      assert refusal() =~ "the managed key store is empty and this database holds data whose keys are in another key store"
      q("DELETE FROM kms_store_binding")
      assert started?()
    end

    test "when the wrapper cannot be used: with the wrapper's own words" do
      key!("a")
      FakeWrapper.outage(true)
      assert refusal() =~ "The key service does not answer."
      FakeWrapper.outage(false)
      assert started?()
    end

    test "without a repo, and with one that does not answer" do
      Application.delete_env(:samen_core, :vault_repo)
      assert refusal() =~ "config :samen_core, :vault_repo"
      Application.put_env(:samen_core, :vault_repo, Samen.SchemaScratch.Repo)
      assert refusal() =~ "the database does not answer"
      Application.put_env(:samen_core, :vault_repo, Repo)
      assert started?()
    end
  end

  # what a rotation does to one row
  defp rewrap(subject, from, to) do
    [[wrapped]] = q("SELECT kms_wrapped_key FROM kms_subject_key WHERE kms_subject_id = $1", [subject])
    {:ok, dek} = FakeWrapper.unwrap(subject, from, wrapped)
    {:ok, ^to, wrapped} = FakeWrapper.wrap(subject, dek)
    q("UPDATE kms_subject_key SET kms_wrapped_key = $1, kms_version = $2 WHERE kms_subject_id = $3", [wrapped, to, subject])
  end

  describe "with a key service beside the keepers' master key, the refusal of a start names" do
    setup do
      entry = Keyring.generate_entry("k1")
      stop_supervised!(FakeWrapper)
      start_supervised!({FakeWrapper, ["s1"]})
      Keyring.forget()
      System.put_env(Keyring.variable(), entry)

      on_exit(fn ->
        System.delete_env(Keyring.variable())
        Keyring.forget()
      end)

      Application.put_env(:samen_core, :kms_wrapper, [Samen.Kms.Wrapper.Local, FakeWrapper])
      key!("ada")
      Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper, Samen.Kms.Wrapper.Local])
      key!("bob")
      assert :started = start()
      {:ok, entry: entry}
    end

    test "the variable for a key people keep, and the service for one it holds, when it is missing" do
      Application.put_env(:samen_core, :kms_wrapper, [FakeWrapper])
      text = refusal()
      assert text =~ "the master key k1 is not among"
      assert text =~ "Put k1 back from the copy you keep outside the database (SAMEN_KMS_MASTER_KEYS)"

      Application.put_env(:samen_core, :kms_wrapper, [Samen.Kms.Wrapper.Local])
      text = refusal()
      assert text =~ "the master key s1 is not among"
      assert text =~ "Name s1 again among the keys of the key service that holds it"
      refute text =~ "copy you keep"
    end

    test "the version, when its wrapper has a cause of its own for it" do
      assert Samen.Kms.StoreHealth.message({:throttled, %{version: "s1"}}) == "The master key s1 cannot be used. The master keys of the managed key store could not be used (throttled)."
      assert Samen.Kms.StoreHealth.message({:throttled, %{}}) == "The master keys of the managed key store could not be used (throttled)."
    end

    test "the variable for a key people keep only, when it is another one or retired" do
      stop_supervised!(FakeWrapper)
      start_supervised!({FakeWrapper, ["s1"]})
      text = refusal()
      assert text =~ "the master key s1 is not the one this database recorded"
      refute text =~ "SAMEN_KMS_MASTER_KEYS"
      Keyring.forget()
      System.put_env(Keyring.variable(), Keyring.generate_entry("k1"))
      text = refusal()
      assert text =~ "the master key k1 is not the one this database recorded"
      assert text =~ "SAMEN_KMS_MASTER_KEYS"
    end
  end

  describe "the keyring of the environment" do
    setup do
      variable = Keyring.variable()
      Application.delete_env(:samen_core, :kms_wrapper)
      Keyring.forget()

      on_exit(fn ->
        System.delete_env(variable)
        Keyring.forget()
      end)

      {:ok, variable: variable}
    end

    test "that a production build refuses is refused before the database starts, naming the variable and the command", %{variable: variable} do
      entry = Keyring.generate_entry("k1")
      short = "k1:" <> Base.url_encode64("too short", padding: false)

      for {value, words} <- [
            {"", "it is not set"},
            {"garbage", "entry 1 is not a name"},
            {short, "entry 1 is not 32 bytes"},
            {entry <> "," <> entry, "two entries have the same name or the same key"}
          ] do
        System.put_env(variable, value)
        log = capture_log(fn -> send(self(), {:error, assert_raise(RuntimeError, fn -> Kms.assert_prod_adapter_ready!(fn -> :prod end) end)}) end)
        assert_received {:error, error}
        assert error.message =~ variable
        assert error.message =~ String.replace(words, "entry 1 is not 32", "the key of entry 1 is not 32")
        assert error.message =~ "mix samen.kms.generate_master_key"
        refute error.message =~ "SAMEN_KMS_KEY_DIR"
        refute error.message <> log =~ entry
      end

      # a good keyring passes this step
      Keyring.forget()
      System.put_env(variable, entry)
      assert :ok = Kms.assert_prod_adapter_ready!(fn -> :prod end)
    end

    test "that lacks the recorded key, or holds another under its name, is named with the variable to put right", %{variable: variable} do
      first = Keyring.generate_entry("k1")
      System.put_env(variable, first)
      key!("a")
      assert started?()

      for {value, words} <- [
            {Keyring.generate_entry("k1"), "Put the right key back under k1 (SAMEN_KMS_MASTER_KEYS)"},
            {Keyring.generate_entry("k2"), "the keys of 1 person are wrapped under it. No other key opens them. Put k1 back from the copy you keep outside the database (SAMEN_KMS_MASTER_KEYS)"}
          ] do
        Keyring.forget()
        System.put_env(variable, value)
        text = refusal()
        assert text =~ words
        refute text =~ value |> String.split(":") |> List.last()
      end

      Keyring.forget()
      System.put_env(variable, first)
      assert started?()
    end

    test "that cannot be read refuses the start outside production too; a good one starts", %{variable: variable} do
      System.put_env(variable, "garbage")
      assert refusal() =~ variable
      System.put_env(variable, Keyring.generate_entry("k1"))
      assert started?()
    end
  end

  describe "another key store" do
    test "has no check of its own: the file store and an adapter without one start, whatever the managed store's tables hold" do
      q(@live)
      assert refusal() =~ "is empty"

      for adapter <- [Samen.Kms.FileBacked, Bare] do
        Application.put_env(:samen_core, :kms_adapter, adapter)
        assert :ok = Kms.start_check!()
      end

      refute function_exported?(Samen.Kms.FileBacked, :start_check, 1)
    end

    test "is spoken of in its own words" do
      assert StoreWords.of(Samen.Kms.FileBacked) == StoreWords.of(Bare)
      assert StoreWords.of("not a module") == StoreWords.of(Bare)
      managed = StoreWords.of(DatabaseBacked)
      assert Map.keys(managed) == Map.keys(StoreWords.of(Bare))
      for {_name, text} <- Map.delete(managed, :shred_rolls_back?), do: refute(text =~ ~r/directory|SAMEN_KMS_KEY_DIR/)

      mismatch = {:mismatch, %{database: String.duplicate("a", 64), store: String.duplicate("b", 64)}}
      assert Binding.describe(mismatch) =~ "the managed key store configured now is the key store bbbbbbbb"
      refute Binding.describe(mismatch) =~ "SAMEN_KMS_KEY_DIR"
      refute Binding.dev_remedy() =~ "directory"

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
      assert Binding.describe(mismatch) =~ "the key directory configured now is the key store bbbbbbbb; point SAMEN_KMS_KEY_DIR at the directory"
    end

    test "every cause the managed store names is described in words that fit it" do
      for cause <- [:vault_repo_missing, :tables_missing, :master_key_mismatch, :master_key_version_missing, :master_key_retired, :store_key_unreadable, :keys_missing, :database_unreadable] do
        text = Kms.describe_store_status(cause)
        refute text =~ "is not healthy"
        refute text =~ "directory"
      end

      assert Kms.describe_store_status(:not_configured) == "no key directory is configured"
      assert Kms.describe_store_status(:unreadable) == "the key directory cannot be read"
    end
  end
end
