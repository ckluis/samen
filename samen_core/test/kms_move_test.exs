defmodule Samen.KmsMoveTest do
  @moduledoc """
  The keys of an app go from its key directory into the managed key store and back (ADR-057 §8), and every value opens at every
  step, those of people who joined in between included. What is not as it should be changes nothing, and each refusal stands beside
  the run that goes on.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/import.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/export.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/move.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/key_folder.ex
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  @moduletag :capture_log

  alias Samen.{Kms, Masked, Vault}
  alias Samen.Kms.{Binding, DatabaseBacked, Export, FileBacked, Fingerprint, Import, KeyFolder, Move, Reconcile}
  alias Samen.Reveal.Grants
  alias Samen.Vault.VaultRow
  alias SamenCore.Support.FakeWrapper
  alias SamenCore.TestRepo, as: Repo

  @settings [:vault_repo, :kms_adapter, :kms_wrapper, :kms_key_dir, :kms_key_backup_retention_days]
  @base Path.join(Mix.Project.build_path(), "kms_move_test")

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!({FakeWrapper, ["k1"]})
    before = for key <- @settings, do: {key, Application.fetch_env(:samen_core, key)}
    dir = Path.join(@base, "keys_#{System.unique_integer([:positive])}")
    File.mkdir_p!(@base)
    Application.put_env(:samen_core, :vault_repo, Repo)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
    Application.put_env(:samen_core, :kms_key_dir, dir)
    Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
    use_store(FileBacked)

    on_exit(fn ->
      Binding.reset(Repo)
      File.rm_rf!(dir)

      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    # an app on its key directory: two people, one erased one, and the key of the sign-in index
    tokens = %{"ada" => person("ada"), "bob" => person("bob")}
    person("gone")
    erase("gone")
    {:ok, _} = FileBacked.generate_subject_key("sys:bidx")
    {:ok, dir: dir, tokens: tokens}
  end

  # the app is configured for this store, as after a deploy
  defp use_store(adapter) do
    Binding.reset(Repo)
    Application.put_env(:samen_core, :kms_adapter, adapter)
  end

  defp q(sql, params \\ []), do: Repo.query!(sql, params).rows

  defp person(name) do
    {:ok, token} = Vault.store_field(name, :pii_email, :emails, name <> "@example.test", Repo)
    token
  end

  defp erase(name) do
    {:ok, attestation} = Vault.shred(name)
    Repo.update_all(from(v in VaultRow, where: v.subject_id == ^name), set: [state: "shredded"])
    attestation
  end

  defp opens?(name, token), do: Vault.reveal(%Masked{token: token, label: nil}, Repo, subject_id: name) == {:ok, name <> "@example.test"}
  defp states, do: Map.new(q("SELECT kms_subject_id, kms_state FROM kms_subject_key"), &List.to_tuple/1)
  defp bound_to, do: Binding.recorded(Repo)
  defp events, do: for(a <- Grants.audit_for("kms:move", repo: Repo), do: {a.event, a.detail}) |> Enum.reverse()
  defp file(dir, name), do: Path.join([dir, "subjects", name])
  defp listing(dir), do: for(path <- Path.wildcard(dir <> "/**/*"), File.regular?(path), do: {path, File.read!(path)})

  defp import!(dir, opts \\ []) do
    use_store(DatabaseBacked)
    {:ok, plan} = Import.plan(Repo, dir)
    {:ok, done} = Import.run!(Repo, dir, {length(plan.changes), Reconcile.digest(plan.changes)}, opts)
    done
  end

  defp consent(plan), do: {length(plan.changes), Reconcile.digest(plan.changes)}

  # the command as an operator runs it: {exit code, what it printed}
  defp run(task, argv, opts \\ []) do
    me = self()
    ref = make_ref()
    say = fn line -> send(me, {ref, line}) end
    code = Reconcile.command(task, argv, %{out: say, err: say}, [app: "acme"] ++ opts)
    {code, printed(ref, [])}
  end

  defp printed(ref, lines) do
    receive do
      {^ref, line} -> printed(ref, [line | lines])
    after
      0 -> lines |> Enum.reverse() |> Enum.join("\n")
    end
  end

  # the line a command printed for the next one, as arguments
  defp printed_line(out, task) do
    [_, args] = Regex.run(~r/mix samen\.kms\.#{task} (.*)/, out)
    String.split(args)
  end

  describe "the import" do
    test "brings every key and every erasure over as it is, and only reads the directory", %{dir: dir, tokens: tokens} do
      {:ok, before} = FileBacked.unwrap("ada")
      {:ok, erasure} = FileBacked.attest("gone")
      files = listing(dir)
      folder_id = bound_to()
      use_store(DatabaseBacked)

      assert {1, out} = run(:import, [])
      assert out =~ "to import: 3 key(s) and the record of 1 erased subject(s); every key opens; nothing was changed"
      assert states() == %{}
      assert {0, out} = run(:import, printed_line(out, :import))
      assert out =~ "imported 3 key(s) and the record of 1 erased subject(s)"

      use_store(DatabaseBacked)
      assert {:ok, ^before} = DatabaseBacked.unwrap("ada")
      for {name, token} <- tokens, do: assert(opens?(name, token))
      assert states() == %{"sys:store" => "active", "sys:bidx" => "active", "ada" => "active", "bob" => "active", "gone" => "shredded"}
      assert {:ok, %{state: :shredded, destroyed_at: at, attestation_id: id}} = DatabaseBacked.attest("gone")
      assert {id, DateTime.compare(at, erasure.destroyed_at)} == {erasure.attestation_id, :eq}
      assert listing(dir) == files

      # the database belongs to the managed store now, and only to it
      {:ok, store_id} = DatabaseBacked.store_id()
      assert {bound_to(), Binding.state(Repo)} == {store_id, {:bound, store_id}}
      refute store_id == folder_id
      assert :ok = Kms.start_check!()
      assert [{"keys_imported", "keys=3 erased=1 by=server_command"}] = events()
      assert {:ok, _} = DatabaseBacked.generate_subject_key("cleo")
      assert {1, out} = run(:import, [])
      assert out =~ "already holds the keys of this database"
    end

    test "after it a release configured for the key directory does not start in production", %{dir: dir} do
      assert :ok = Binding.boot_check!(Repo, env_reader: fn -> :prod end)
      import!(dir)
      use_store(FileBacked)
      assert_raise Binding.Refused, ~r/belongs to another database/, fn -> Binding.boot_check!(Repo, env_reader: fn -> :prod end) end
      assert {:error, :key_store_mismatch} = Vault.store_field("dan", :pii_email, :emails, "dan@example.test", Repo)
    end

    test "writes nothing when one key file, one tombstone or one name is damaged", %{dir: dir} do
      use_store(DatabaseBacked)
      {:ok, plan} = Import.plan(Repo, dir)
      folder_id = bound_to()

      for {name, damage} <- [{"bob.dek", "damaged"}, {"gone.tombstone", "{}"}, {".dek", "x"}] do
        path = file(dir, name)
        whole = File.read(path)
        File.write!(path, damage)
        assert {:error, {:damaged, [named]}} = Import.run!(Repo, dir, consent(plan))
        assert String.starts_with?(name, named)
        assert {:error, {:damaged, _}} = Import.plan(Repo, dir)
        assert {1, out} = run(:import, [])
        assert out =~ "cannot be read or are not the same on both sides"
        assert {states(), bound_to(), Move.record(Repo), events()} == {%{}, folder_id, nil, []}
        with {:ok, bytes} <- whole, do: File.write!(path, bytes)
        if whole == {:error, :enoent}, do: File.rm!(path)
      end

      # POSITIVE CONTROL: put right, it goes on
      assert {:ok, %{keys: 3, erased: 1}} = Import.run!(Repo, dir, consent(plan))
    end

    test "writes nothing when a key in the table is not the one in the directory", %{dir: dir} do
      use_store(DatabaseBacked)
      {:ok, plan} = Import.plan(Repo, dir)
      # the row of another person's key: it opens for nobody
      swap = fn -> q("UPDATE kms_subject_key SET kms_wrapped_key = (SELECT kms_wrapped_key FROM kms_subject_key WHERE kms_subject_id = 'ada') WHERE kms_subject_id = 'bob'") end
      assert {:error, {:damaged, ["bob"]}} = Import.run!(Repo, dir, consent(plan), after_write: swap)
      assert states() == %{}
      # a directory that gained a person since it was read
      extra = fn -> q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_wrapped_key, kms_version, kms_first_version) VALUES ('x', 'active', 'w', 'k1', 'k1')") end
      assert {:error, :store_in_use} = Import.run!(Repo, dir, consent(plan), after_write: extra)
      assert {:ok, _} = Import.run!(Repo, dir, consent(plan))
    end

    test "without an audit event changes nothing, and it writes no wrapped key to the log", %{dir: dir} do
      use_store(DatabaseBacked)
      {:ok, plan} = Import.plan(Repo, dir)
      folder_id = bound_to()
      q("ALTER TABLE aud_chain RENAME TO aud_chain_away")
      assert {:error, {:audit_failed, _}} = Import.run!(Repo, dir, consent(plan))
      assert {states(), bound_to(), Move.record(Repo)} == {%{}, folder_id, nil}
      q("ALTER TABLE aud_chain_away RENAME TO aud_chain")

      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)
      log = ExUnit.CaptureLog.capture_log(fn -> {:ok, _} = Import.run!(Repo, dir, consent(plan)) end)
      wrapped = for [wrapped] <- q("SELECT kms_wrapped_key FROM kms_subject_key WHERE kms_wrapped_key IS NOT NULL"), do: wrapped
      # POSITIVE CONTROL: a statement with a wrapped key among its values would show it
      shown = ExUnit.CaptureLog.capture_log(fn -> Repo.query!("SELECT $1::bytea", [hd(wrapped)], log: :debug) end)
      Logger.configure(level: level)
      logged = fn bytes -> bytes |> binary_part(0, 16) |> inspect(binaries: :as_binaries) |> String.trim_trailing(">>") end
      assert shown =~ logged.(hd(wrapped))
      for key <- wrapped, do: refute(log =~ logged.(key))
    end

    test "is refused while an app serves or another command runs, and for another set than the one agreed to", %{dir: dir} do
      use_store(DatabaseBacked)
      {:ok, plan} = Import.plan(Repo, dir)
      {n, set} = consent(plan)
      {:ok, app} = Repo.config() |> Keyword.drop([:pool, :name]) |> Keyword.put(:pool_size, 1) |> Postgrex.start_link()
      {k1, k2} = Samen.SingleNode.Lease.key()

      Postgrex.query!(app, "SELECT pg_advisory_lock_shared($1::int, $2::int)", [k1, k2])
      assert {1, out} = run(:import, ["--count", "#{n}", "--set", set])
      assert out =~ "an instance of the app is running on this database"
      Postgrex.query!(app, "SELECT pg_advisory_unlock_shared($1::int, $2::int)", [k1, k2])

      Postgrex.query!(app, "SELECT pg_advisory_lock(hashtext($1))", [Reconcile.lock_key()])
      assert {:error, :another_run_in_progress} = Import.run!(Repo, dir, {n, set})
      Postgrex.query!(app, "SELECT pg_advisory_unlock(hashtext($1))", [Reconcile.lock_key()])

      for other <- [{n + 1, set}, {n, "000000000000"}], do: assert({:error, {:consent, ^n, ^set}} = Import.run!(Repo, dir, other))
      assert states() == %{}
      assert {0, _} = run(:import, ["--count", "#{n}", "--set", set])
    end

    test "is refused from a directory that is not this database's, that is not complete, or that is not there", %{dir: dir} do
      # bob has two values and is one person
      {:ok, _} = Vault.store_field("bob", :pii_email, :emails, "bob@example.org", Repo)
      other = dir <> "_other"
      on_exit(fn -> File.rm_rf!(other) end)
      File.mkdir_p!(Path.join(other, "subjects"))
      File.write!(Path.join(other, "master.key"), :crypto.strong_rand_bytes(32))
      use_store(DatabaseBacked)

      assert {1, out} = run(:import, ["--from", other])
      assert out =~ "it is another key directory"
      assert {1, out} = run(:import, ["--from", dir <> "_nowhere"])
      assert out =~ "the verified key directory is gone"

      File.rename!(file(dir, "bob.dek"), other <> "/bob")
      assert {1, out} = run(:import, [])
      assert out =~ "1 subject(s) have live data and no key in the key directory"
      assert out =~ "\n  bob"
      File.rename!(other <> "/bob", file(dir, "bob.dek"))

      [[id]] = q("DELETE FROM kms_store_binding RETURNING store_id")
      assert {:error, _} = Import.plan(Repo, dir)
      q("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, $1, now())", [id])
      use_store(FileBacked)
      assert {:error, :not_the_managed_store} = Import.plan(Repo, dir)
      use_store(DatabaseBacked)
      assert {:ok, %{keys: 3}} = Import.plan(Repo, dir)
    end
  end

  describe "the key directory" do
    test "is read only when it is whole, and what is wrong with it has a name", %{dir: dir} do
      master = Path.join(dir, "master.key")
      subjects = Path.join(dir, "subjects")
      away = dir <> "_away"
      on_exit(fn -> File.rm_rf!(away) end)
      assert {:error, :directory_missing} = KeyFolder.open(away)

      File.rename!(master, away)
      assert {:error, :master_missing} = KeyFolder.open(dir)
      File.write!(master, "short")
      assert {:error, :master_wrong_size} = KeyFolder.open(dir)
      File.rm!(master)
      File.mkdir!(master)
      assert {:error, :unreadable} = KeyFolder.open(dir)
      File.rmdir!(master)
      File.rename!(away, master)

      File.rename!(subjects, away)
      assert {:error, :subjects_missing} = KeyFolder.open(dir)
      File.write!(subjects, "")
      assert {:error, :unreadable} = KeyFolder.open(dir)
      File.rm!(subjects)
      File.rename!(away, subjects)

      # a link, and a tombstone whose date or id is not text
      File.ln_s!(file(dir, "ada.dek"), file(dir, "linked.dek"))
      assert {:error, {:damaged, ["linked.dek"]}} = KeyFolder.open(dir)
      File.rm!(file(dir, "linked.dek"))
      whole = File.read!(file(dir, "gone.tombstone"))

      for {key, value} <- [{"attestation_id", 7}, {"destroyed_at", 7}] do
        File.write!(file(dir, "gone.tombstone"), whole |> Jason.decode!() |> Map.put(key, value) |> Jason.encode!())
        assert {:error, {:damaged, ["gone.tombstone"]}} = KeyFolder.open(dir)
      end

      File.write!(file(dir, "gone.tombstone"), whole)
      assert {:ok, folder} = KeyFolder.open(dir)
      assert Enum.sort(folder.keys) == ["ada", "bob", "sys:bidx"]
      assert Map.keys(folder.erased) == ["gone"]
      refute inspect(folder) =~ inspect(folder.master)
    end

    test "says so when a key cannot be removed", %{dir: dir} do
      {:ok, folder} = KeyFolder.open(dir)
      File.mkdir!(file(dir, "stuck.dek"))
      assert {:error, :key_material_not_destroyed} = KeyFolder.erase(folder, "stuck", DateTime.utc_now(), "a")
      assert :ok = KeyFolder.erase(folder, "bob", DateTime.utc_now(), "b")
      refute File.exists?(file(dir, "bob.dek"))
    end
  end

  describe "while the key directory of an import exists" do
    test "the erasure of a person is not complete; closing it needs the directory gone, and then its backups expire", %{dir: dir} do
      import!(dir)
      use_store(DatabaseBacked)
      later = DateTime.add(DateTime.utc_now(), 400 * 86_400, :second)
      erase("ada")

      # a person erased before the import has no key in the directory
      assert Vault.backup_exposure_for("gone", now: later) == :complete
      assert Vault.backup_exposure_for("ada", now: later) == :key_folder_open
      assert Vault.backup_exposure_message(:key_folder_open) =~ "the key directory its key was imported from still exists"
      assert Samen.Kms.Move.Command.doctor(Repo) =~ "OPEN since"
      assert Enum.any?(Mix.Tasks.Samen.Doctor.report(repo: Repo), &(&1.plane == "kms_import"))

      assert {1, out} = run(:import, ["close", "--folder-destroyed"])
      assert out =~ "the key directory #{dir} is still there"
      File.rm!(Path.join(dir, "master.key"))
      assert {1, _} = run(:import, ["close", "--folder-destroyed"])
      File.rm_rf!(dir)
      assert {1, "usage" <> _} = run(:import, ["close"])
      assert {0, out} = run(:import, ["close", "--folder-destroyed"])
      assert out =~ "The framework cannot check whether another copy exists"

      closed_at = Move.record(Repo)["closed_at"] |> DateTime.from_iso8601() |> elem(1)
      expiry = DateTime.add(closed_at, 30 * 86_400, :second)
      assert Vault.backup_exposure_for("ada") == {:pending, expiry}
      assert Vault.backup_exposure_for("ada", now: later) == :complete
      assert Samen.Kms.Move.Command.doctor(Repo) == nil
      refute Enum.any?(Mix.Tasks.Samen.Doctor.report(repo: Repo), &(&1.plane == "kms_import"))

      # there is no way back, and nothing to close
      assert {1, out} = run(:export, ["--to", dir])
      assert out =~ "the import is closed"
      assert {:error, {:no_open_import, :closed}} = Import.close!(Repo)
    end

    test "a store that was never imported into has no directory to wait for" do
      use_store(DatabaseBacked)
      q("DELETE FROM kms_store_binding")
      Repo.delete_all(VaultRow)
      person("new")
      erase("new")
      assert {:pending, _} = Vault.backup_exposure_for("new")
      assert {:error, {:no_open_import, :none}} = Import.close!(Repo)
      assert {1, out} = run(:export, [])
      assert out =~ "were not imported from a key directory"
    end
  end

  describe "the way back" do
    test "opens every value, those of people who joined included, and keeps those erased in between erased", %{dir: dir, tokens: tokens} do
      folder_id = bound_to()
      import!(dir)
      use_store(DatabaseBacked)
      tokens = Map.put(tokens, "cleo", person("cleo"))
      person("dan")
      erasures = for name <- ["bob", "dan"], do: {name, erase(name)}
      {:ok, dek} = DatabaseBacked.unwrap("cleo")

      assert {1, out} = run(:export, [])
      assert out =~ "to write to the key directory: 1 key(s) made and 2 subject(s) erased since the import"
      assert File.exists?(file(dir, "bob.dek"))
      assert {0, out} = run(:export, printed_line(out, :export))
      assert out =~ "backups of the database made since the import still hold the wrapped keys until they expire"

      # the managed store has no key left and starts no app
      assert Enum.sort(Enum.uniq(Map.values(states()))) == ["exported", "shredded"]
      assert q("SELECT count(*) FROM kms_subject_key WHERE kms_wrapped_key IS NOT NULL") == [[0]]
      Binding.reset(Repo)
      assert_raise Kms.StartRefused, ~r/went back to the key directory/, fn -> Kms.start_check!() end

      use_store(FileBacked)
      assert {:bound, ^folder_id} = Binding.state(Repo)
      assert :ok = Binding.boot_check!(Repo, env_reader: fn -> :prod end)
      for name <- ["ada", "cleo"], do: assert(opens?(name, tokens[name]))
      assert {:ok, ^dek} = FileBacked.unwrap("cleo")

      for {name, erasure} <- erasures do
        refute File.exists?(file(dir, name <> ".dek"))
        assert {:ok, %{state: :shredded, attestation_id: id, destroyed_at: at}} = FileBacked.attest(name)
        assert {id, DateTime.compare(at, erasure.destroyed_at)} == {erasure.attestation_id, :eq}
      end

      assert {"keys_exported", "keys=1 erased=2 by=server_command"} = List.last(events())

      # and in again: the rows that went back take their keys
      person("eve")
      assert %{keys: 4, erased: 3} = import!(dir)
      use_store(DatabaseBacked)
      for name <- ["ada", "cleo"], do: assert(opens?(name, tokens[name]))
      assert {:ok, ^dek} = DatabaseBacked.unwrap("cleo")
      assert {:error, :shredded} = DatabaseBacked.unwrap("bob")
      assert Move.state(Move.record(Repo)) == :open
    end

    test "is not followed by an import that brings an erased person back or loses one who went back", %{dir: dir} do
      import!(dir)
      use_store(DatabaseBacked)
      person("cleo")
      bob = File.read!(file(dir, "bob.dek"))
      erase("bob")
      {:ok, plan} = Export.plan(Repo, nil)
      {:ok, _} = Export.run!(Repo, nil, consent(plan))
      Binding.reset(Repo)
      tombstone = File.read!(file(dir, "bob.tombstone"))

      # an old copy of the directory, in which bob is not erased
      File.rm!(file(dir, "bob.tombstone"))
      File.write!(file(dir, "bob.dek"), bob)
      assert {:error, {:erased_here, ["bob"]}} = Import.plan(Repo, dir)
      File.rm!(file(dir, "bob.dek"))
      File.write!(file(dir, "bob.tombstone"), tombstone)

      cleo = File.read!(file(dir, "cleo.dek"))
      File.rm!(file(dir, "cleo.dek"))
      assert {:error, {:not_in_folder, ["cleo"]}} = Import.plan(Repo, dir)
      File.write!(file(dir, "cleo.dek"), cleo)
      assert {:ok, %{keys: 3, erased: 2}} = Import.plan(Repo, dir)
    end

    test "that stops after its files leaves the managed store in use, and the next run finishes", %{dir: dir} do
      import!(dir)
      use_store(DatabaseBacked)
      token = person("cleo")
      erase("bob")
      {:ok, plan} = Export.plan(Repo, nil)
      bound = bound_to()

      assert_raise RuntimeError, "killed", fn -> Export.run!(Repo, nil, consent(plan), after_files: fn -> raise "killed" end) end
      assert bound_to() == bound
      assert opens?("cleo", token)
      assert states()["cleo"] == "active"
      assert Move.state(Move.record(Repo)) == :open

      # a file that is not what was written is seen
      {:ok, plan} = Export.plan(Repo, nil)
      damage = fn -> File.write!(file(dir, "cleo.dek"), "damaged") end
      whole = File.read!(file(dir, "cleo.dek"))
      assert {:error, {:damaged, ["cleo"]}} = Export.run!(Repo, nil, consent(plan), after_files: damage)
      assert states()["cleo"] == "active"
      File.write!(file(dir, "cleo.dek"), whole)

      assert {:ok, %{keys: 0, erased: 0}} = Export.run!(Repo, nil, consent(plan))
      use_store(FileBacked)
      assert opens?("cleo", token)
      assert {:error, :shredded} = FileBacked.unwrap("bob")
    end

    test "is refused into another directory, one that was used since, one whose master key does not open its keys, and on a restored database", %{dir: dir} do
      import!(dir)
      use_store(DatabaseBacked)
      person("cleo")
      {:ok, plan} = Export.plan(Repo, nil)
      key = File.read!(file(dir, "ada.dek"))
      master = File.read!(Path.join(dir, "master.key"))

      File.write!(Path.join(dir, "master.key"), :crypto.strong_rand_bytes(32))
      assert {1, out} = run(:export, [])
      assert out =~ "it is another key directory"
      File.write!(Path.join(dir, "master.key"), master)

      File.write!(file(dir, "ada.dek"), Kms.Crypto.wrap(:crypto.strong_rand_bytes(32), :crypto.strong_rand_bytes(32)))
      assert {:error, {:damaged, ["ada"]}} = Export.run!(Repo, nil, consent(plan))
      # another key that does open
      File.write!(file(dir, "ada.dek"), Kms.Crypto.wrap(master, :crypto.strong_rand_bytes(32)))
      assert {:error, {:damaged, ["ada"]}} = Export.plan(Repo, nil)
      refute File.exists?(file(dir, "cleo.dek"))
      File.write!(file(dir, "ada.dek"), key)

      {:ok, folder} = KeyFolder.open(dir)
      :ok = KeyFolder.put_key(folder, "stranger", Kms.Crypto.generate_dek())
      assert {:error, {:folder_changed, ["stranger"]}} = Export.plan(Repo, nil)
      File.rm!(file(dir, "stranger.dek"))
      :ok = KeyFolder.erase(folder, "ada", DateTime.utc_now(), "file-x")
      assert {:error, {:folder_changed, ["ada"]}} = Export.run!(Repo, nil, consent(plan))
      File.rm!(file(dir, "ada.tombstone"))
      File.write!(file(dir, "ada.dek"), key)

      Fingerprint.record(Repo, %{})
      q("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint || '{\"database\": \"1\"}'")
      assert {:error, :restored} = Export.plan(Repo, nil)
      Fingerprint.record(Repo, %{})

      assert {:ok, %{keys: 1, erased: 0}} = Export.run!(Repo, nil, consent(plan))
    end
  end

  test "the two mix tasks run the commands, and their exit code is the command's", %{dir: dir} do
    use_store(DatabaseBacked)
    err = &ExUnit.CaptureIO.capture_io(:stderr, &1)
    assert err.(fn -> assert catch_exit(Mix.Tasks.Samen.Kms.Import.run(["--from", dir])) == {:shutdown, 1} end) =~ "to import: 3 key(s)"
    assert err.(fn -> assert catch_exit(Mix.Tasks.Samen.Kms.Export.run([])) == {:shutdown, 1} end) =~ "the key store is not usable"
  end

  test "a command it does not know prints the usage and changes nothing", %{dir: dir} do
    use_store(DatabaseBacked)

    for {task, argv} <- [{:import, ["--to", dir]}, {:export, ["--from", dir]}, {:import, ["--count", "4"]}, {:export, ["close", "--folder-destroyed"]}, {:import, ["now"]}, {:export, ["--all"]}] do
      assert {1, "usage" <> _} = run(task, argv)
    end

    assert states() == %{}
  end
end
