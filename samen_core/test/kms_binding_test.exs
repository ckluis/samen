defmodule Samen.KmsBindingTest do
  @moduledoc """
  The database and its key store belong together (`Samen.Kms.Binding`).

  Every test makes its own two real `Samen.Kms.FileBacked` stores in directories it creates and removes (never the shared
  key directory of the suite) and works in the shared sandbox, so the binding row and the vault rows of a test roll back.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Samen.Kms
  alias Samen.Kms.Binding
  alias Samen.Kms.FileBacked
  alias Samen.Kms.Reconcile
  alias Samen.Vault
  alias Samen.Vault.VaultRow

  @repo SamenCore.TestRepo
  @base Path.join(Mix.Project.build_path(), "kms_binding_test")

  setup do
    Samen.TestSandbox.shared!(@repo)
    FileBacked.simulate_outage(false)
    Binding.reset(@repo)

    id = System.unique_integer([:positive])
    a = store!(Path.join(@base, "a#{id}"))
    b = store!(Path.join(@base, "b#{id}"))
    saved_dir = Application.get_env(:samen_core, :kms_key_dir)
    saved_adapter = Application.get_env(:samen_core, :kms_adapter)
    Application.put_env(:samen_core, :kms_adapter, FileBacked)
    use_store(a)
    # the vault of this test is empty (the sandbox rolls the delete back)
    @repo.delete_all(VaultRow)
    @repo.query!("DELETE FROM kms_store_binding")

    on_exit(fn ->
      Application.put_env(:samen_core, :kms_key_dir, saved_dir)
      if saved_adapter, do: Application.put_env(:samen_core, :kms_adapter, saved_adapter), else: Application.delete_env(:samen_core, :kms_adapter)
      FileBacked.simulate_outage(false)
      Binding.reset(@repo)
      File.rm_rf!(a)
      File.rm_rf!(b)
    end)

    {:ok, a: a, b: b}
  end

  defp store!(dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    :ok = Samen.Kms.KeyDir.create_master_key!(dir)
    dir
  end

  defp prod, do: fn -> :prod end
  defp use_store(dir), do: Application.put_env(:samen_core, :kms_key_dir, dir)
  defp subj, do: "kbd-#{System.unique_integer([:positive])}"
  defp write(s), do: Vault.store_field(s, :pii_email, :emails, "a@example.test", @repo)
  defp store_id, do: elem(Kms.store_id(), 1)
  defp binding_rows, do: @repo.query!("SELECT store_id FROM kms_store_binding").rows
  defp dek(dir, s), do: Path.join([dir, "subjects", s <> ".dek"])

  defp io do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    push = fn kind -> fn line -> Agent.update(agent, &[{kind, line} | &1]) end end
    {%{out: push.(:out), err: push.(:err)}, fn -> agent |> Agent.get(& &1) |> Enum.reverse() end}
  end

  # a database that was running before the binding existed: rows, no binding row
  defp unbound_with_rows(a) do
    s = subj()
    {:ok, _} = write(s)
    @repo.query!("DELETE FROM kms_store_binding")
    {s, a}
  end

  describe "the identity of a store" do
    test "is 64 hex digits, the same for the same store, another for another store, and does not contain the master key", %{a: a, b: b} do
      id = store_id()
      assert id =~ ~r/\A[0-9a-f]{64}\z/
      assert store_id() == id
      refute String.contains?(id, Base.encode16(File.read!(Path.join(a, "master.key")), case: :lower))
      use_store(b)
      assert store_id() != id
      use_store(a)
      assert store_id() == id
    end

    test "an adapter without store_id has no binding, said plainly" do
      assert Kms.store_id(Samen.Kms.AwsKmsDynamo) == {:error, :not_supported}
      assert Kms.store_id(Samen.Kms.InMemory) == {:error, :not_supported}
      assert Binding.state(@repo, adapter: Samen.Kms.InMemory) == :unsupported
      assert Binding.describe(:unsupported) =~ "not supported"
      # no fake id: a first key of such an adapter writes no binding row
      assert :ok = Binding.guard_key_creation(@repo, adapter: Samen.Kms.InMemory)
      assert binding_rows() == []
    end

    defmodule IdOk do
      @moduledoc false
      def store_id, do: {:ok, "abcdef0123"}
    end

    defmodule IdEmpty do
      @moduledoc false
      def store_id, do: {:ok, ""}
    end

    defmodule IdNotText do
      @moduledoc false
      def store_id, do: {:ok, 12_345}
    end

    defmodule IdOddAnswer do
      @moduledoc false
      def store_id, do: :ok
    end

    defmodule IdError do
      @moduledoc false
      def store_id, do: {:error, :broken}
    end

    defmodule IdWithOptions do
      @moduledoc false
      def store_id(opts), do: {:ok, "opts:" <> inspect(opts[:create?])}
      def store_id, do: {:ok, "no-options"}
    end

    test "an adapter's answer is an identity only when it is a non-empty text" do
      assert Kms.store_id(IdOk) == {:ok, "abcdef0123"}
      assert Kms.store_id(IdEmpty) == {:error, :unavailable}
      assert Kms.store_id(IdNotText) == {:error, :unavailable}
      assert Kms.store_id(IdOddAnswer) == {:error, :unavailable}
      assert Kms.store_id(IdError) == {:error, :broken}
      assert Kms.store_id(IdWithOptions, create?: true) == {:ok, "opts:true"}
      assert Kms.store_id(:not_a_loaded_module_at_all) == {:error, :not_supported}
      assert Kms.store_id("not a module") == {:error, :not_supported}
    end

    test "a store that cannot be read has no identity", %{a: a} do
      File.rm!(Path.join(a, "master.key"))
      assert {:error, :unavailable} = Kms.store_id()
      capture_log(fn -> assert {:unknown, :unavailable} = Binding.state(@repo) end)
    end
  end

  describe "the first key binds" do
    test "a database whose vault holds no row is bound by its first key, to the store that made it" do
      assert Binding.state(@repo) == {:unbound, :empty}
      assert {:ok, _} = write(subj())
      assert binding_rows() == [[store_id()]]
      assert Binding.state(@repo) == {:bound, store_id()}
    end

    test "a development store that does not exist yet is made by the first key, and the database is bound to it", %{b: b} do
      fresh = Path.join(@base, "fresh#{System.unique_integer([:positive])}")
      File.mkdir_p!(fresh)
      File.chmod!(fresh, 0o700)
      use_store(fresh)
      refute File.exists?(Path.join(fresh, "master.key"))
      assert {:ok, _} = write(subj())
      assert File.regular?(Path.join(fresh, "master.key"))
      assert binding_rows() == [[store_id()]]
      File.rm_rf!(fresh)
      assert b
    end

    test "the row is written once: a second key leaves it as it is" do
      {:ok, _} = write(subj())
      [[first]] = binding_rows()
      {:ok, _} = write(subj())
      assert binding_rows() == [[first]]
    end

    test "a database whose vault already holds rows is NOT bound by a new key", %{a: a} do
      {_s, _} = unbound_with_rows(a)
      assert Binding.state(@repo) == {:unbound, :rows}
      assert {:ok, _} = write(subj())
      assert binding_rows() == []
      assert Binding.state(@repo) == {:unbound, :rows}
    end

    test "a sealed or key_lost row counts as a row: nothing is bound over it" do
      s = subj()
      {:ok, _} = write(s)
      @repo.query!("DELETE FROM kms_store_binding")
      @repo.update_all(from(v in VaultRow, where: v.subject_id == ^s), set: [state: "key_lost"])
      assert {:ok, _} = write(subj())
      assert binding_rows() == []
    end

    test "the row rolls back with the transaction that wrote it, and the next first key binds again" do
      assert {:error, :rolled_back} =
               @repo.transaction(fn ->
                 {:ok, _} = write(subj())
                 assert [[_]] = binding_rows()
                 @repo.rollback(:rolled_back)
               end)

      assert binding_rows() == []
      assert Binding.state(@repo) == {:unbound, :empty}
      {:ok, _} = write(subj())
      assert [[_]] = binding_rows()
    end

    test "two first writes with the same store end with the one row" do
      assert :ok = Binding.guard_key_creation(@repo)
      assert :ok = Binding.guard_key_creation(@repo)
      assert [[_]] = binding_rows()
    end

    test "the table missing: serves as it did, binds nothing, says so" do
      @repo.query!("DROP TABLE kms_store_binding")
      assert Binding.state(@repo) == :no_table
      assert {:ok, _} = write(subj())
      assert Binding.describe(:no_table) =~ "kms_store_binding"
      assert {:error, :no_table} = Binding.bind(@repo)
    end
  end

  describe "a key store that belongs to another database" do
    setup %{b: b} do
      s = subj()
      {:ok, _} = write(s)
      use_store(b)
      {:ok, subject: s}
    end

    test "is a mismatch that names both identifiers" do
      assert {:mismatch, %{database: db, store: st}} = Binding.state(@repo)
      assert db != st
      line = Binding.describe({:mismatch, %{database: db, store: st}})
      assert line =~ binary_part(db, 0, 8)
      assert line =~ binary_part(st, 0, 8)
      assert line =~ "SAMEN_KMS_KEY_DIR"
      refute line =~ db
    end

    test "a vault write that would make a key refuses, in every environment, and makes no key", %{b: b} do
      s = subj()
      log = capture_log(fn -> assert {:error, :key_store_mismatch} = write(s) end)
      refute File.exists?(dek(b, s))
      assert @repo.aggregate(from(v in VaultRow, where: v.subject_id == ^s), :count) == 0
      assert log =~ "key_store_mismatch"
    end

    test "the store this database was bound to takes keys again", %{a: a} do
      use_store(a)
      assert {:ok, _} = write(subj())
    end

    test "a production start refuses, naming both identifiers and the remedy" do
      {:mismatch, %{database: db, store: st}} = Binding.state(@repo)

      error = assert_raise Binding.Refused, fn -> capture_log(fn -> Binding.boot_check!(@repo, env_reader: prod()) end) end
      assert error.message =~ binary_part(db, 0, 8)
      assert error.message =~ binary_part(st, 0, 8)
      assert error.message =~ "SAMEN_KMS_KEY_DIR"
      assert error.message =~ "no command binds a database to another key store"
    end

    test "the application start stops the supervisor it just started in production" do
      {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
      Process.flag(:trap_exit, true)
      assert_raise Binding.Refused, fn -> capture_log(fn -> Samen.Schema.Status.checked({:ok, sup}, @repo, true, env_reader: prod()) end) end
      refute Process.alive?(sup)
    end

    test "outside production a start warns and goes on" do
      log = capture_log(fn -> assert :ok = Binding.boot_check!(@repo, env_reader: fn -> :dev end) end)
      assert log =~ "MISMATCH"
    end

    test "a server command refuses in production, not elsewhere" do
      assert_raise Binding.Refused, fn -> capture_log(fn -> Binding.assert_matches!(@repo, env_reader: prod()) end) end
      assert :ok = Binding.assert_matches!(@repo, env_reader: fn -> :dev end)
    end

    test "Reconcile says NOT USABLE, lists nothing as lost, and its writers refuse", %{b: b, subject: s} do
      # a live subject whose key is not in the store the directory holds now: lost, were the store the right one
      report = Reconcile.report(@repo)
      assert report.store == {:error, :store_mismatch}
      assert {:mismatch, _} = report.binding
      assert report.lost == []
      refute File.exists?(dek(b, s))

      assert {:error, {:store_not_healthy, :store_mismatch}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest)
      assert {:error, {:store_not_healthy, :store_mismatch}} = Reconcile.reshred!(@repo, 0, report.reshred_digest)
      assert {:error, {:mismatch, _}} = Reconcile.bind!(@repo, 1)
      assert Enum.all?(binding_rows(), &(&1 != [store_id()]))
    end

    test "the report command prints NOT USABLE and the binding line" do
      {out, lines} = io()
      assert 0 = Reconcile.command(:report, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "key store: NOT USABLE"
      assert text =~ "key store binding: MISMATCH"
    end

    test "kms.bind refuses and says there is no re-bind" do
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, ["--count", "1"], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "refused"
      assert text =~ "no command binds a database to another key store"
    end
  end

  describe "a database that is not bound and holds rows (running before the binding existed)" do
    setup %{a: a} do
      {s, _} = unbound_with_rows(a)
      {:ok, subject: s}
    end

    test "serves: reads and writes work, no key is bound", %{subject: s} do
      assert {:ok, _} = write(s)
      assert Binding.state(@repo) == {:unbound, :rows}
      assert binding_rows() == []
    end

    test "the start-up log, the doctor row and the line say not bound" do
      log = capture_log(fn -> assert :ok = Binding.boot_check!(@repo, env_reader: prod()) end)
      assert log =~ "key store not bound"
      assert Binding.describe({:unbound, :rows}) =~ "kms.bind"
    end

    test "the cached state is read from a supervised child, never by the caller" do
      assert Binding.read(@repo) == :not_read
      Binding.await_idle()
      assert {:ok, {:unbound, :rows}} = Binding.read(@repo)
    end

    test "Reconcile's writers refuse until it is bound", %{subject: s} do
      report = Reconcile.report(@repo)
      assert report.binding == {:unbound, :rows}
      assert {:error, {:store_not_bound, :rows}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest)
      assert {:error, {:store_not_bound, :rows}} = Reconcile.reshred!(@repo, 0, report.reshred_digest)
      {out, lines} = io()
      assert 1 = Reconcile.command(:accept_lost_keys, ["--count", "0", "--set", report.lost_digest], out, repo: @repo, app: "acme")
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "not bound to its key store"
      assert s
    end

    test "the report names the command that binds" do
      {out, lines} = io()
      assert 0 = Reconcile.command(:report, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "key store not bound"
      assert text =~ "mix acme.kms.bind --count"
    end
  end

  describe "kms.bind" do
    setup %{a: a} do
      {s, _} = unbound_with_rows(a)
      {:ok, subject: s}
    end

    test "binds when the store is healthy and every live subject's key is present, on the exact count", %{subject: s} do
      s2 = subj()
      {:ok, _} = write(s2)
      @repo.query!("DELETE FROM kms_store_binding")

      assert {:error, {:count_mismatch, 2}} = Reconcile.bind!(@repo, 1)
      assert {:error, {:count_mismatch, 2}} = Reconcile.bind!(@repo, 3)
      assert binding_rows() == []

      assert {:ok, %{bound: :now, subjects: 2}} = Reconcile.bind!(@repo, 2)
      assert binding_rows() == [[store_id()]]
      assert Binding.state(@repo) == {:bound, store_id()}
      assert s
      assert [_] = Samen.Reveal.Grants.audit_for("kms:reconcile", repo: @repo) |> Enum.filter(&(&1.event == "key_store_bound"))
    end

    test "every live subject is counted once, in pages, whatever the page size and the number of its rows" do
      # five live subjects, one with two rows; a subject recorded lost sorts before them and is not live
      {:ok, _} = Vault.store_field("aaa-lost", :pii_email, :emails, "l@example.test", @repo)
      @repo.update_all(from(v in VaultRow, where: v.subject_id == "aaa-lost"), set: [state: "key_lost"])
      subjects = for i <- 1..4, do: "kbp-#{i}"
      for s <- subjects, do: {:ok, _} = write(s)
      {:ok, _} = Vault.store_field("kbp-1", :pii_name, :full_name, "Alice Anders", @repo)
      total = 1 + 4 + 1 - 1
      @repo.query!("DELETE FROM kms_store_binding")
      live = @repo.one(from(v in VaultRow, where: v.state == "active", select: count(v.subject_id, :distinct)))
      assert live == total

      for page <- [1, 2, 3, 5, 500] do
        assert {:error, {:count_mismatch, ^live}} = Reconcile.bind!(@repo, live + 1, page_size: page)
        assert {:error, {:count_mismatch, ^live}} = Reconcile.bind!(@repo, live - 1, page_size: page)
      end

      assert {:ok, %{bound: :now, subjects: ^live}} = Reconcile.bind!(@repo, live, page_size: 2)
    end

    test "a live subject on a later page whose key is gone is found" do
      s = for i <- 1..5, do: "kbq-#{i}"
      for x <- s, do: {:ok, _} = write(x)
      @repo.query!("DELETE FROM kms_store_binding")
      File.rm!(dek(Application.get_env(:samen_core, :kms_key_dir), "kbq-5"))
      live = @repo.one(from(v in VaultRow, where: v.state == "active", select: count(v.subject_id, :distinct)))
      assert {:error, {:subjects_missing, 1}} = Reconcile.bind!(@repo, live, page_size: 2)
    end

    test "when the audit event cannot be written the database is not bound" do
      @repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")
      result = Reconcile.bind!(@repo, 1)
      @repo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert {:error, {:audit_failed, _}} = result
      assert binding_rows() == []

      # control: with the chain back the same call binds
      assert {:ok, %{bound: :now}} = Reconcile.bind!(@repo, 1)
    end

    test "the writers work after it is bound" do
      assert {:ok, _} = Reconcile.bind!(@repo, 1)
      report = Reconcile.report(@repo)
      assert {:ok, %{count: 0}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest)
    end

    test "refuses while the key of a live subject is not in the store, naming how many, and changes nothing", %{a: a, subject: s} do
      File.rm!(dek(a, s))
      assert {:error, {:subjects_missing, 1}} = Reconcile.bind!(@repo, 1)
      assert binding_rows() == []
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, ["--count", "1"], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "1 live subject(s)"
      assert text =~ "mix acme.kms.report"
    end

    test "a live subject whose key was destroyed (a tombstone) is not present either", %{subject: s} do
      {:ok, _} = Kms.shred(s)
      assert {:error, {:subjects_missing, 1}} = Reconcile.bind!(@repo, 1)
      assert binding_rows() == []
    end

    test "refuses on a store that is not healthy" do
      FileBacked.simulate_outage(true)
      assert {:error, {:store_not_healthy, _}} = Reconcile.bind!(@repo, 1)
      FileBacked.simulate_outage(false)
      assert binding_rows() == []
    end

    test "refuses for an adapter without an identity" do
      assert {:error, :not_supported} = Reconcile.bind!(@repo, 1, adapter: Samen.Kms.InMemory)
    end

    test "bound already: nothing changes, exit 0" do
      assert {:ok, _} = Reconcile.bind!(@repo, 1)
      [[id]] = binding_rows()
      assert {:ok, %{bound: :already}} = Reconcile.bind!(@repo, 99)
      assert binding_rows() == [[id]]
    end

    test "without a count it prints the count to pass and changes nothing" do
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "mix acme.kms.bind --count 1"
      assert binding_rows() == []
      {out, lines} = io()
      assert 0 = Reconcile.command(:bind, ["--count", "1"], out, repo: @repo, app: "acme")
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "bound this database"
    end

    test "a bound database without a count says it is already bound and exits 0" do
      assert {:ok, _} = Reconcile.bind!(@repo, 1)
      {out, lines} = io()
      assert 0 = Reconcile.command(:bind, [], out, repo: @repo, app: "acme")
      assert [{:out, "already bound" <> _}] = lines.()
    end

    test "the release form prints the eval line" do
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, [], out, repo: @repo, app: "acme", form: :release)
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "bin/acme eval 'Acme.Release.kms_bind([\"--count\", \"1\"])'"
    end

    test "--set is not accepted" do
      {out, _lines} = io()
      assert 1 = Reconcile.command(:bind, ["--count", "1", "--set", "x"], out, repo: @repo, app: "acme")
      assert binding_rows() == []
    end
  end

  describe "the cached state" do
    defmodule Reader do
      @moduledoc false
      def state(_repo, _opts) do
        Agent.update(:kms_binding_reader_calls, &(&1 + 1))
        Application.fetch_env!(:samen_core, :kms_binding_test_state)
      end
    end

    setup do
      {:ok, _} = Agent.start_link(fn -> 0 end, name: :kms_binding_reader_calls)
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_test_state) end)
      :ok
    end

    defp calls, do: Agent.get(:kms_binding_reader_calls, & &1)

    test "a read of a probe never queries; bound, mismatch and unsupported are read once" do
      for state <- [{:bound, "ab12cd34" <> String.duplicate("0", 56)}, :unsupported] do
        Binding.reset(@repo)
        Agent.update(:kms_binding_reader_calls, fn _ -> 0 end)
        Application.put_env(:samen_core, :kms_binding_test_state, state)
        assert Binding.read(@repo) == :not_read
        assert {:ok, ^state} = Binding.refresh(@repo, reader: Reader)
        assert {:ok, ^state} = Binding.read(@repo)
        assert {:ok, ^state} = Binding.read(@repo)
        Binding.await_idle()
        assert calls() == 1
      end
    end

    test "a state that can still change is read again once it is old; a final one never is" do
      Application.put_env(:samen_core, :kms_binding_ttl_ms, 0)
      Application.put_env(:samen_core, :kms_binding_reader, Reader)
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_ttl_ms) && Application.delete_env(:samen_core, :kms_binding_reader) end)

      for {state, rereads?} <- [
              {{:unbound, :rows}, true},
              {{:unbound, :empty}, true},
              {{:bound, "ab12cd34" <> String.duplicate("0", 56)}, false},
              {{:mismatch, %{database: "ab12cd34" <> String.duplicate("0", 56), store: "ef56ab12" <> String.duplicate("0", 56)}}, false},
              {:unsupported, false}
            ] do
        Binding.reset(@repo)
        Agent.update(:kms_binding_reader_calls, fn _ -> 0 end)
        Application.put_env(:samen_core, :kms_binding_test_state, state)
        assert {:ok, ^state} = Binding.refresh(@repo, reader: Reader)
        for _ <- 1..3, do: (Binding.read(@repo); Binding.await_idle())
        assert (calls() > 1) == rereads?
      end
    end

    test "a read that fails or misses its deadline is :failed, never a stale value" do
      Application.put_env(:samen_core, :kms_binding_test_state, :unsupported)
      assert {:ok, :unsupported} = Binding.refresh(@repo, reader: Reader)

      defmodule Slow do
        @moduledoc false
        def state(_repo, _opts), do: Process.sleep(2_000)
      end

      capture_log(fn -> assert :failed = Binding.refresh(@repo, reader: Slow, deadline_ms: 10) end)
      assert Binding.read(@repo) == :failed

      defmodule Boom do
        @moduledoc false
        def state(_repo, _opts), do: raise("x")
      end

      capture_log(fn -> assert :failed = Binding.refresh(@repo, reader: Boom) end)
    end
  end

  describe "mix samen.doctor --db" do
    defp binding_row, do: Mix.Tasks.Samen.Doctor.report(repo: @repo) |> Enum.find(&(&1.plane == "kms_store_binding"))

    test "has a row for every state, and none without a repo", %{a: a, b: b} do
      assert binding_row().status =~ "not bound yet"
      {:ok, _} = write(subj())
      assert binding_row().status == "bound to this key store (#{Binding.short(store_id())})"
      use_store(b)
      assert binding_row().status =~ "MISMATCH"
      use_store(a)
      @repo.query!("DELETE FROM kms_store_binding")
      assert binding_row().status =~ "key store not bound"
      assert Mix.Tasks.Samen.Doctor.report() |> Enum.all?(&(&1.plane != "kms_store_binding"))
      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.InMemory)
      assert binding_row().status =~ "not supported"
    end
  end
end
