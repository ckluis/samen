defmodule Samen.KmsRotationTest do
  @moduledoc """
  The master key of the managed key store (ADR-057 §7) is changed while people are written and erased, a run that is stopped is
  finished by the next one, and an old master key is retired only when nothing and no backup needs it any more and both keepers
  have the new one. Every refusal stands beside the run that goes on.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/rotation.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/rotation/command.ex
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Samen.{Kms, Vault}
  alias Samen.Kms.{Binding, DatabaseBacked, Fingerprint, Keyring, Reconcile, Rotation, Wrapper}
  alias Samen.Reveal.Grants
  alias SamenCore.Support.FakeWrapper
  alias SamenCore.TestRepo, as: Repo

  @settings [:vault_repo, :kms_adapter, :kms_wrapper, :kms_key_backup_retention_days]
  @day 86_400

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!({FakeWrapper, ["k1"]})
    before = for key <- @settings, do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :vault_repo, Repo)
    Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
    Application.put_env(:samen_core, :kms_key_backup_retention_days, 30)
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

  defp person(name) do
    {:ok, _} = Vault.store_field(name, :pii_email, :emails, name <> "@example.test", Repo)
    name
  end

  defp dek(id), do: with({:ok, dek} <- DatabaseBacked.unwrap(id), do: dek)
  defp version_of(id), do: q("SELECT kms_version FROM kms_subject_key WHERE kms_subject_id = $1", [id]) |> List.flatten() |> hd()
  defp events, do: for(a <- Grants.audit_for("kms:rotation", repo: Repo), do: {a.event, a.detail}) |> Enum.reverse()

  # the command as an operator runs it: {exit code, what it printed}
  defp run(argv, opts \\ []) do
    me = self()
    ref = make_ref()
    say = fn line -> send(me, {ref, line}) end
    code = Reconcile.command(:rotation, argv, %{out: say, err: say}, [app: "acme"] ++ opts)
    {code, printed(ref, [])}
  end

  defp printed(ref, lines) do
    receive do
      {^ref, line} -> printed(ref, [line | lines])
    after
      0 -> lines |> Enum.reverse() |> Enum.join("\n")
    end
  end

  describe "a rotation" do
    test "wraps every live key again: every value opens, the store is the same store, and the old master key is not needed" do
      people = for n <- 1..5, do: person("p#{n}")
      before = Map.new(people, &{&1, dek(&1)})
      {:ok, store_id} = DatabaseBacked.store_id()
      assert {:bound, ^store_id} = Binding.state(Repo)

      FakeWrapper.rotate("k2")
      assert {1, out} = run(["rotate"])
      assert out =~ "6 key(s) are wrapped under another master key than k2; nothing was changed"
      assert out =~ "mix samen.kms.rotation rotate --to k2"
      assert version_of("p1") == "k1"

      assert {0, out} = run(["rotate", "--to", "k2"], page_size: 2)
      assert out =~ "wrapped 6 key(s) under k2"
      assert Enum.uniq(for id <- ["sys:store" | people], do: version_of(id)) == ["k2"]
      assert {"master_key_rotated", detail} = List.last(events())
      assert detail =~ "to=k2 rewrapped=6 left=0"

      FakeWrapper.drop("k1")
      assert Map.new(people, &{&1, dek(&1)}) == before
      assert DatabaseBacked.store_id() == {:ok, store_id}
      assert {:bound, ^store_id} = Binding.state(Repo)
      assert :ok = Kms.start_check!()
      assert {0, "opened 6 key(s)"} = run(["verify"], page_size: 2)
      # nothing is left to do, and the first version of a key stays on record
      assert {:ok, %{rewrapped: 0, failed: [], left: 0}} = Rotation.rewrap!(Repo, "k2")
      assert q("SELECT DISTINCT kms_first_version FROM kms_subject_key") == [["k1"]]
    end

    test "that is stopped half way leaves every key readable, and the next run finishes it" do
      people = for n <- 1..5, do: person("p#{n}")
      before = Map.new(people, &{&1, dek(&1)})
      FakeWrapper.rotate("k2")

      # stopped by the death of the run
      stop = fn id -> if id == "p3", do: raise("killed") end
      assert_raise RuntimeError, "killed", fn -> Rotation.rewrap!(Repo, "k2", before_save: stop) end
      assert {version_of("p2"), version_of("p3")} == {"k2", "k1"}
      assert Map.new(people, &{&1, dek(&1)}) == before
      assert q("SELECT kms_superseded_at FROM kms_key_version WHERE kms_version = 'k1'") == [[nil]]

      # stopped by a key service that no longer answers
      outage = fn id -> if id == "p3", do: FakeWrapper.outage(true) end
      assert {1, out} = run(["rotate", "--to", "k2"], before_save: outage)
      assert out =~ "stopped: the master keys could not be used (unavailable). 1 key(s) were wrapped under k2; every key still opens"
      FakeWrapper.outage(false)
      assert Map.new(people, &{&1, dek(&1)}) == before

      assert {0, _} = run(["rotate", "--to", "k2"])
      FakeWrapper.drop("k1")
      assert Map.new(people, &{&1, dek(&1)}) == before
    end

    test "leaves a person erased while it runs erased" do
      for id <- ["ada", "bob"], do: person(id)
      FakeWrapper.rotate("k2")
      erase = fn id -> if id == "ada", do: {:ok, _} = DatabaseBacked.shred("ada") end
      assert {:ok, %{rewrapped: 2, failed: [], left: 0}} = Rotation.rewrap!(Repo, "k2", before_save: erase)
      assert {:error, :shredded} = DatabaseBacked.unwrap("ada")
      assert q("SELECT kms_state, kms_wrapped_key, kms_version FROM kms_subject_key WHERE kms_subject_id = 'ada'") == [["shredded", nil, "k1"]]
      assert version_of("bob") == "k2"
    end

    test "names a key that does not open and wraps the others; the old version is not said to be replaced" do
      for id <- ["ada", "bob"], do: person(id)
      FakeWrapper.rotate("k2")
      q("UPDATE kms_subject_key SET kms_wrapped_key = 'damaged' WHERE kms_subject_id = 'ada'")
      assert {1, out} = run(["verify"])
      assert out =~ "opened 2 key(s)\n1 key(s) do not open:\n  ada: decrypt_failed"

      assert {1, out} = run(["rotate", "--to", "k2"])
      assert out =~ "wrapped 2 key(s) under k2\n1 key(s) do not open:\n  ada: decrypt_failed"
      refute out =~ "older keyring"
      assert version_of("bob") == "k2"
      assert Enum.any?(Rotation.obstacles(Repo, "k1"), &match?({:keys_left, 1, 0}, &1))
    end

    test "is refused to a version that is not the current one, on a restored database, while another command runs, and for another key store" do
      person("ada")
      FakeWrapper.rotate("k2")
      assert {1, out} = run(["rotate", "--to", "k1"])
      assert out =~ "the current master key is k2"

      Fingerprint.record(Repo, %{})
      q("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint || '{\"database\": \"1\"}'")
      assert {1, out} = run(["rotate", "--to", "k2"])
      assert out =~ "Apply the erasures made since the backup first: mix acme.kms.after_restore"
      Fingerprint.record(Repo, %{})

      {:ok, other} = Postgrex.start_link(Repo.config() |> Keyword.drop([:pool, :name]) |> Keyword.put(:pool_size, 1))
      Postgrex.query!(other, "SELECT pg_advisory_lock(hashtext($1))", [Reconcile.lock_key()])
      assert {1, out} = run(["rotate", "--to", "k2"])
      assert out =~ "another key store command is running"
      Postgrex.query!(other, "SELECT pg_advisory_unlock(hashtext($1))", [Reconcile.lock_key()])

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.InMemory)
      for argv <- [["rotate", "--to", "k2"], ["verify"], ["status"], ["retire", "k1"]], do: assert({1, "refused: only the managed key store" <> _} = run(argv))
      Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)

      assert version_of("ada") == "k1"
      assert {0, _} = run(["rotate", "--to", "k2"])
      assert version_of("ada") == "k2"
    end

    test "reports a key that does not open once, also at the edge of a page, and opens no key of an erased person" do
      for id <- ["ada", "bob", "cleo", "gone"], do: person(id)
      {:ok, _} = DatabaseBacked.shred("gone")
      FakeWrapper.rotate("k2")
      q("UPDATE kms_subject_key SET kms_wrapped_key = 'damaged' WHERE kms_subject_id = 'bob'")
      assert {:ok, %{opened: 3, failed: [{"bob", :decrypt_failed}]}} = Rotation.verify(Repo, page_size: 2)
      assert {:ok, %{rewrapped: 3, left: 1, failed: [{"bob", :decrypt_failed}]}} = Rotation.rewrap!(Repo, "k2", page_size: 2)
    end

    test "writes no wrapped key to the log" do
      person("ada")
      FakeWrapper.rotate("k2")
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)
      log = ExUnit.CaptureLog.capture_log(fn -> {:ok, _} = Rotation.rewrap!(Repo, "k2") end)
      wrapped = for [wrapped] <- q("SELECT kms_wrapped_key FROM kms_subject_key"), do: wrapped
      # POSITIVE CONTROL: a statement with a wrapped key among its values would show it
      shown = ExUnit.CaptureLog.capture_log(fn -> Repo.query!("SELECT $1::bytea", [hd(wrapped)], log: :debug) end)
      Logger.configure(level: level)
      assert shown =~ logged(hd(wrapped))
      for key <- wrapped, do: refute(log =~ logged(key))
    end

    test "without an audit event says so, and the next run records it" do
      person("ada")
      FakeWrapper.rotate("k2")
      q("ALTER TABLE aud_chain RENAME TO aud_chain_away")
      assert {:error, {:audit_failed, _}} = Rotation.rewrap!(Repo, "k2")
      assert :not_rotated in Rotation.obstacles(Repo, "k1")
      q("ALTER TABLE aud_chain_away RENAME TO aud_chain")
      assert {:ok, %{rewrapped: 0, left: 0}} = Rotation.rewrap!(Repo, "k2")
      refute :not_rotated in Rotation.obstacles(Repo, "k1")
    end
  end

  # how the first bytes of a value look in a logged statement
  defp logged(bytes), do: bytes |> binary_part(0, 16) |> inspect(binaries: :as_binaries) |> String.trim_trailing(">>")

  # `n` days after now
  defp later(n), do: DateTime.add(DateTime.utc_now(), n * @day, :second)

  # the causes in the way of retiring `version`, by name
  defp in_the_way(version, opts \\ []) do
    for o <- Rotation.obstacles(Repo, version, opts), do: if(is_tuple(o), do: elem(o, 0), else: o)
  end

  describe "a master key of a key service" do
    test "is retired when no key, no older version and no backup needs it, and no copy is asked for" do
      person("ada")
      gone = person("gone")
      assert in_the_way("k1") == [:current]
      assert in_the_way("k9") == [:unknown_version]

      FakeWrapper.rotate("k2")
      # before the first key under it as well
      assert in_the_way("k1") == [:keys_left, :still_held]
      person("bob")
      assert in_the_way("k1") == [:keys_left, :still_held]
      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      FakeWrapper.rotate("k3")
      {:ok, _} = Rotation.rewrap!(Repo, "k3")
      {:ok, _} = DatabaseBacked.shred(gone)

      assert in_the_way("k1") == [:backups, :still_held]
      assert in_the_way("k2") == [:older_version, :backups, :still_held]
      for version <- ["k1", "k2"], do: FakeWrapper.drop(version)

      # one day before the backups expire, and one after
      assert {1, out} = run(["retire", "k1", "--every-copy-destroyed"], now: later(29))
      assert out =~ "backups made before k1 was replaced may need it until"
      assert {:error, {:obstacles, [{:older_version, "k1"}]}} = Rotation.retire!(Repo, "k2", now: later(31))
      assert {1, out} = run(["retire", "k1"], now: later(31))
      assert out =~ "Only when the key service has deleted it, not while its deletion can still be cancelled"
      assert out =~ "mix samen.kms.rotation retire k1 --every-copy-destroyed\nnothing was changed"
      assert q("SELECT count(*) FROM kms_key_version WHERE kms_retired_at IS NOT NULL") == [[0]]

      assert {0, out} = run(["retire", "k1", "--every-copy-destroyed"], now: later(31))
      assert out =~ "k1 is retired"
      assert out =~ "The framework cannot check that"
      assert {"master_key_retired", "version=k1 by=server_command"} = List.last(events())
      assert in_the_way("k1") == [:retired]
      assert {:ok, _} = Rotation.retire!(Repo, "k2", now: later(31))
      assert :ok = Kms.start_check!()
      assert is_binary(dek("ada"))
    end

    test "is not retired while it is not declared how long backups are kept, and a leaked one can be retired before they expire, with a reason" do
      person("ada")
      FakeWrapper.rotate("k2")
      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      FakeWrapper.drop("k1")
      Application.delete_env(:samen_core, :kms_key_backup_retention_days)
      assert in_the_way("k1", now: later(900)) == [:retention_not_declared]
      # no backup is kept at all
      Application.put_env(:samen_core, :kms_key_backup_retention_days, 0)
      assert in_the_way("k1", now: later(1)) == []
      Application.delete_env(:samen_core, :kms_key_backup_retention_days)

      assert {1, "usage" <> _} = run(["retire", "k1", "--every-copy-destroyed", "--before-backups-expire"])
      assert {1, out} = run(["retire", "k1", "--every-copy-destroyed", "--before-backups-expire", "--reason", " "])
      assert out =~ "needs --reason with a text"
      assert {1, out} = run(["retire", "k1", "--every-copy-destroyed", "--before-backups-expire", "--reason", "ada@example.test"])
      assert out =~ "looks like personal data"
      assert {0, _} = run(["retire", "k1", "--every-copy-destroyed", "--before-backups-expire", "--reason", "the key was in a log"])
      assert {"master_key_retired", "version=k1 before_backups_expire=the key was in a log by=server_command"} = List.last(events())
    end

    test "waits for the backups of a key an older instance made and erased after the rotation" do
      person("ada")
      FakeWrapper.rotate("k2")
      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      # made under k1 by an instance that still had it as its current master key, and erased twenty days later
      q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_version, kms_first_version, kms_destroyed_at, kms_attestation_id) VALUES ('late', 'shredded', 'k1', 'k1', now() + interval '20 days', 'a')")
      FakeWrapper.drop("k1")
      assert in_the_way("k1", now: later(31)) == [:backups]
      assert in_the_way("k1", now: later(51)) == []
    end

    test "that takes keys again after it was replaced is not replaced until they are wrapped again" do
      person("ada")
      FakeWrapper.rotate("k2")
      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      [[first]] = q("SELECT kms_superseded_at FROM kms_key_version WHERE kms_version = 'k1'")
      assert first
      [[wrapped]] = q("SELECT kms_wrapped_key FROM kms_subject_key WHERE kms_subject_id = 'ada'")
      q("INSERT INTO kms_subject_key (kms_subject_id, kms_state, kms_wrapped_key, kms_version, kms_first_version) VALUES ('old', 'active', $1, 'k1', 'k1')", [wrapped])
      assert :keys_left in in_the_way("k1")
      # it does not open, so it stays, and the date of the first replacement is gone
      assert {:ok, %{left: 1, failed: [{"old", :decrypt_failed}]}} = Rotation.rewrap!(Repo, "k2")
      assert q("SELECT kms_superseded_at FROM kms_key_version WHERE kms_version = 'k1'") == [[nil]]
    end

    test "that is retired takes no key and starts no app" do
      person("ada")
      FakeWrapper.rotate("k2")
      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      FakeWrapper.drop("k2")
      # an instance that has only k1: its keys are refused once k1 is retired
      assert {:ok, _} = DatabaseBacked.generate_subject_key("before")
      {:ok, _} = DatabaseBacked.shred("before")
      q("UPDATE kms_key_version SET kms_retired_at = now() WHERE kms_version = 'k1'")
      assert {:error, :unavailable} = DatabaseBacked.generate_subject_key("after")
      assert q("SELECT count(*) FROM kms_subject_key WHERE kms_subject_id = 'after'") == [[0]]
    end

    test "has no keepers to ask" do
      person("ada")
      assert {:error, :no_copies_kept} = Rotation.confirm!(Repo, "k1", 1, {:stored, "k1:abc"})
      assert {0, out} = run(["status"])
      refute out =~ "keeper"
    end
  end

  describe "a master key two people keep" do
    setup do
      variable = Keyring.variable()
      before = System.get_env(variable)
      Application.put_env(:samen_core, :kms_wrapper, Wrapper.Local)

      on_exit(fn ->
        Keyring.forget()
        if before, do: System.put_env(variable, before), else: System.delete_env(variable)
      end)

      [k1, k2] = for name <- ["k1", "k2"], do: Keyring.generate_entry(name)
      deploy([k1])
      person("ada")
      {:ok, k1: k1, k2: k2}
    end

    # the app is given these master keys, the current one first
    defp deploy(entries) do
      Keyring.forget()
      System.put_env(Keyring.variable(), Enum.join(entries, ","))
    end

    defp confirm(version, keeper, copy), do: run(["confirm", version, "--keeper", to_string(keeper), "--stored"], read_copy: fn -> copy end)

    test "is retired after both have shown the new one, the backups have expired, it is out of the app and both have destroyed it", %{k1: k1, k2: k2} do
      deploy([k2, k1])
      assert {0, out} = run(["rotate", "--to", "k2"])
      # the command says what comes next
      assert out =~ "before k1 is retired: keeper 1 and keeper 2 has not shown a copy of k2"
      assert out =~ "mix samen.kms.rotation confirm k2 --keeper 1 --stored"

      # a keeper who keeps another key, or the old one under the new name, learns it now
      assert {1, out} = confirm("k2", 1, Keyring.generate_entry("k2"))
      assert out =~ "another key than the one this database uses under that name"
      assert {1, out} = confirm("k2", 1, k1)
      assert out =~ "is not one entry of that name"
      assert {1, _} = confirm("k2", 1, k2 <> "," <> k1)
      assert {0, out} = confirm("k2", 1, k2)
      assert out =~ "keeper 1 holds a copy of k2 that opens this database's keys"
      assert out =~ "keeper 2 has not shown a copy of k2"
      refute out =~ k2 |> String.split(":") |> List.last()
      assert in_the_way("k1", now: later(31)) == [:copies_not_shown, :still_held, :copies_not_destroyed]
      assert {0, _} = confirm("k2", 2, k2)

      # nobody destroys a copy that something still needs
      deploy([k2])
      assert {1, out} = run(["confirm", "k1", "--keeper", "1", "--destroyed"], now: later(29))
      assert out =~ "backups made before k1 was replaced may need it until"
      assert out =~ "nothing was changed"
      assert {1, _} = run(["retire", "k1", "--every-copy-destroyed"], now: later(31))
      assert {0, out} = run(["confirm", "k1", "--keeper", "1", "--destroyed"], now: later(31))
      assert out =~ "keeper 2 has not destroyed the copy of k1"
      assert {1, out} = run(["retire", "k1", "--every-copy-destroyed"], now: later(31))
      assert out =~ "keeper 2 has not destroyed the copy of k1"
      assert out =~ "k1 cannot be retired yet"
      assert {0, out} = run(["confirm", "k1", "--keeper", "2", "--destroyed"], now: later(31))
      assert out =~ "k1 can be retired. Only when every copy of it is destroyed, the one in the platform's secret store included"

      assert {0, _} = run(["retire", "k1", "--every-copy-destroyed"], now: later(31))
      assert {0, out} = run(["status"])
      assert out =~ ~r/k1: retired on \d{4}-\d\d-\d\d; it wraps the keys of 0 people and 0 of the app's own/
      assert out =~ ~r/k2: current; it wraps the keys of 1 people and 1 of the app's own\n  keeper 1: copy shown on/
      refute out =~ "to do"
      assert for({event, _} <- events(), do: event) == ~w(master_key_rotated master_key_copy_shown master_key_copy_shown master_key_copy_destroyed master_key_copy_destroyed master_key_retired)

      # the old one never comes back
      deploy([k2, k1])
      assert_raise Kms.StartRefused, ~r/The master key k1 was retired on/, fn -> Kms.start_check!() end
    end

    test "is asked for when it is in use, and one that no key needs is not", %{k1: k1, k2: k2} do
      k3 = Keyring.generate_entry("k3")
      deploy([k2, k1])
      # the new one has wrapped nothing yet
      assert {:copies_not_shown, "k2", [1, 2]} in Rotation.obstacles(Repo, "k1")

      {:ok, _} = Rotation.rewrap!(Repo, "k2")
      deploy([k3, k2, k1])
      person("bob")
      # k2 still wraps a key and k3 is the current one
      assert for({:copies_not_shown, version, _} <- Rotation.obstacles(Repo, "k1"), do: version) == ["k2", "k3"]
      {:ok, _} = Rotation.rewrap!(Repo, "k3")
      assert for({:copies_not_shown, version, _} <- Rotation.obstacles(Repo, "k1"), do: version) == ["k3"]
      assert for({:copies_not_shown, version, _} <- Rotation.obstacles(Repo, "k2"), do: version) == ["k3"]
    end

    test "can be shown before it has wrapped a key", %{k1: k1, k2: k2} do
      deploy([k2, k1])
      assert {0, _} = confirm("k2", 1, k2)
      assert {:copies_not_shown, "k2", [2]} in Rotation.obstacles(Repo, "k1")
    end

    test "is asked for from the first day, and the lines of a release are the release's", %{k1: k1} do
      assert {0, out} = run(["status"], form: :release, release: "Acme.Release")
      assert out =~ "to do: keeper 1 and keeper 2 has not shown a copy of k1"
      assert out =~ ~s|bin/acme eval 'Acme.Release.kms_rotation(["confirm", "k1", "--keeper", "1", "--stored"])'|
      for keeper <- [1, 2], do: assert({0, _} = confirm("k1", keeper, k1))
      assert {0, out} = run(["status"])
      refute out =~ "to do"
      assert {1, "refused: this database has no key under that name" <> _} = confirm("k7", 1, k1)
    end

    test "that leaked: both keepers destroy it before the backups expire, with the reason", %{k1: k1, k2: k2} do
      deploy([k2, k1])
      {0, _} = run(["rotate", "--to", "k2"])
      for keeper <- [1, 2], do: {0, _} = confirm("k2", keeper, k2)
      deploy([k2])
      early = ["--before-backups-expire", "--reason", "the key leaked"]
      assert {1, _} = run(["confirm", "k1", "--keeper", "1", "--destroyed"])
      assert {0, out} = run(["confirm", "k1", "--keeper", "1", "--destroyed" | early])
      assert out =~ "mix samen.kms.rotation confirm k1 --keeper 2 --destroyed --before-backups-expire --reason 'the key leaked'"
      assert {0, _} = run(["confirm", "k1", "--keeper", "2", "--destroyed" | early])
      assert {1, _} = run(["retire", "k1", "--every-copy-destroyed"])
      assert {0, _} = run(["retire", "k1", "--every-copy-destroyed" | early])
    end
  end

  describe "keepers and a key service at once" do
    setup do
      variable = Keyring.variable()
      before = System.get_env(variable)
      stop_supervised!(FakeWrapper)
      start_supervised!({FakeWrapper, ["s1"]})

      on_exit(fn ->
        Keyring.forget()
        if before, do: System.put_env(variable, before), else: System.delete_env(variable)
      end)

      [k1, k2] = for name <- ["k1", "k2"], do: Keyring.generate_entry(name)
      deploy([k1])
      wrap_with([Wrapper.Local])
      person("ada")
      {:ok, k1: k1, k2: k2}
    end

    defp wrap_with(wrappers), do: Application.put_env(:samen_core, :kms_wrapper, wrappers)
    defp destroyed(version, keeper), do: run(["confirm", version, "--keeper", to_string(keeper), "--destroyed"], now: later(31))

    test "the app moves to the service: only the keepers' version asks them, and it still does when the app has no keepers left", %{k1: k1} do
      before = dek("ada")
      # the first deploy holds both and goes on with the keepers', the second puts the service in front
      wrap_with([Wrapper.Local, FakeWrapper])
      assert :ok = Kms.start_check!()
      assert Rotation.current() == {:ok, "k1"}
      wrap_with([FakeWrapper, Wrapper.Local])
      person("bob")
      assert version_of("bob") == "s1"
      assert dek("ada") == before

      assert {0, out} = run(["rotate", "--to", "s1"])
      refute out =~ "has not shown a copy"
      assert {0, "opened 3 key(s)"} = run(["verify"])
      assert dek("ada") == before
      assert {0, out} = run(["status"])
      assert out =~ ~r/k1: replaced on .*\n  keeper 1: has shown no copy\n  keeper 2: has shown no copy\ns1: current; [^\n]*\nbefore/
      # a copy of what the keepers hold is still taken, and nobody has one of the service's
      assert {0, _} = confirm("k1", 1, k1)
      assert {1, "refused: nobody keeps a copy of a master key that a key service holds" <> _} = confirm("s1", 1, "s1:x")

      wrap_with([FakeWrapper])
      assert :ok = Kms.start_check!()
      assert in_the_way("k1", now: later(31)) == [:copies_not_destroyed]
      assert {0, _} = confirm("k1", 2, k1)
      for keeper <- [1, 2], do: assert({0, _} = destroyed("k1", keeper))
      assert {1, out} = run(["retire", "k1"], now: later(31))
      assert out =~ "Only when every copy of it is destroyed, the one in the platform's secret store included"
      assert {0, _} = run(["retire", "k1", "--every-copy-destroyed"], now: later(31))
    end

    test "and back to the keepers: they show the new copy, and the service's version is retired without one", %{k1: k1, k2: k2} do
      wrap_with([FakeWrapper, Wrapper.Local])
      {0, _} = run(["rotate", "--to", "s1"])
      before = dek("ada")

      deploy([k2, k1])
      wrap_with([Wrapper.Local, FakeWrapper])
      # one transaction has one time: k2 is recorded a second after the others
      {:ok, "k2", check} = Wrapper.Local.wrap("sys:check", :crypto.hash(:sha256, "samen: the check value of a master key version"))
      q("INSERT INTO kms_key_version (kms_version, kms_check_value, kms_created_at) VALUES ('k2', $1, now() + interval '1 second')", [check])
      assert {0, out} = run(["rotate", "--to", "k2"])
      assert out =~ "keeper 1 and keeper 2 has not shown a copy of k2"
      assert dek("ada") == before
      for keeper <- [1, 2], do: assert({0, _} = confirm("k2", keeper, k2))
      deploy([k2])
      assert in_the_way("s1", now: later(31)) == [:older_version, :still_held]
      {:error, {:obstacles, _}} = Rotation.retire!(Repo, "s1", now: later(31))
      assert {1, out} = run(["retire", "s1"], now: later(31))
      assert out =~ "Take s1 out of the keys of the key service this app names"

      for keeper <- [1, 2], do: {0, _} = destroyed("k1", keeper)
      {:ok, _} = Rotation.retire!(Repo, "k1", now: later(31))
      wrap_with(Wrapper.Local)
      assert in_the_way("s1", now: later(31)) == []
      assert {1, out} = run(["retire", "s1"], now: later(31))
      assert out =~ "Only when the key service has deleted it"
      assert {:ok, _} = Rotation.retire!(Repo, "s1", now: later(31))
      assert :ok = Kms.start_check!()
      assert dek("ada") == before
    end

    test "a service that has wrapped nothing yet asks no keeper for its copy" do
      wrap_with([FakeWrapper, Wrapper.Local])
      refute :copies_not_shown in in_the_way("k1")
      assert {1, "refused: nobody keeps a copy" <> _} = confirm("s1", 1, "s1:x")
    end
  end

  test "mix samen.kms.rotation runs it, and its exit code is the command's" do
    person("ada")
    out = ExUnit.CaptureIO.capture_io(fn -> assert :ok = Mix.Tasks.Samen.Kms.Rotation.run(["status"]) end)
    assert out =~ "current master key: k1\nk1: current; it wraps the keys of 1 people and 1 of the app's own"
    assert ExUnit.CaptureIO.capture_io(:stderr, fn -> assert catch_exit(Mix.Tasks.Samen.Kms.Rotation.run(["retire", "k1"])) == {:shutdown, 1} end) =~ "k1 is the current master key"
  end

  test "a command it does not know prints the usage and changes nothing" do
    for argv <- [[], ["retire"], ["rotate", "k2"], ["confirm", "k1", "--keeper", "3", "--destroyed"], ["confirm", "k1", "--stored"], ["status", "--to", "k1"], ["verify", "--unknown"]] do
      assert {1, "usage" <> _} = run(argv)
    end
  end
end
