defmodule Samen.KmsBindingTest do
  @moduledoc """
  The database and its key store belong together (`Samen.Kms.Binding`).

  Every test makes its own two real `Samen.Kms.FileBacked` stores in directories it creates and removes (never the shared
  key directory of the suite) and works in the shared sandbox, so the binding row and the vault rows of a test roll back.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure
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
    # a repo another module left with the refresher would be read by this file's readers, on this file's interval
    for repo <- :sys.get_state(Binding.Refresher).repos, do: Binding.reset(repo)
    # a refresh of this file waits for its read: the deadline is the subject of one test, which passes its own (`deadline_ms: 10`)
    Application.put_env(:samen_core, :kms_binding_deadline_ms, :infinity)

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
      Application.delete_env(:samen_core, :kms_binding_deadline_ms)
      Application.put_env(:samen_core, :kms_key_dir, saved_dir)
      if saved_adapter, do: Application.put_env(:samen_core, :kms_adapter, saved_adapter), else: Application.delete_env(:samen_core, :kms_adapter)
      FileBacked.simulate_outage(false)
      Binding.reset(@repo)
      File.rm_rf!(a)
      File.rm_rf!(b)
    end)

    {:ok, a: a, b: b}
  end

  defp flush_refreshed do
    receive do
      {:binding_refreshed, _} -> flush_refreshed()
    after
      0 -> :ok
    end
  end

  defp store!(dir) do
    # a directory of an earlier run that was stopped before it cleaned up must not be taken for this test's own
    File.rm_rf!(dir)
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

  # the consent a person gives: the number of live subjects the dry run prints
  defp bind!(count, opts \\ []), do: Reconcile.bind!(@repo, count, opts)

  defp bind_args(count), do: ["--count", "#{count}"]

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
      File.rm_rf!(fresh)
      File.mkdir_p!(fresh)
      File.chmod!(fresh, 0o700)
      use_store(fresh)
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
      assert {:error, {:mismatch, _}} = bind!(1)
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
      assert 1 = Reconcile.command(:bind, bind_args(1), out, repo: @repo, app: "acme")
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

      assert {:error, {:count_mismatch, 2}} = bind!(1)
      assert {:error, {:count_mismatch, 2}} = bind!(3)
      assert binding_rows() == []

      assert {:ok, %{bound: :now, subjects: 2}} = bind!(2)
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
        assert {:error, {:count_mismatch, ^live}} = bind!(live + 1, page_size: page)
        assert {:error, {:count_mismatch, ^live}} = bind!(live - 1, page_size: page)
      end

      assert {:ok, %{bound: :now, subjects: ^live}} = bind!(live, page_size: 2)
    end

    test "a live subject on a later page whose key is gone is found" do
      s = for i <- 1..5, do: "kbq-#{i}"
      for x <- s, do: {:ok, _} = write(x)
      @repo.query!("DELETE FROM kms_store_binding")
      File.rm!(dek(Application.get_env(:samen_core, :kms_key_dir), "kbq-5"))
      live = @repo.one(from(v in VaultRow, where: v.state == "active", select: count(v.subject_id, :distinct)))
      assert {:error, {:subjects_missing, 1}} = bind!(live, page_size: 2)
    end

    test "when the audit event cannot be written the database is not bound" do
      @repo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")
      result = bind!(1)
      @repo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert {:error, {:audit_failed, _}} = result
      assert binding_rows() == []

      # control: with the chain back the same call binds
      assert {:ok, %{bound: :now}} = bind!(1)
    end

    test "the writers work after it is bound" do
      assert {:ok, _} = bind!(1)
      report = Reconcile.report(@repo)
      assert {:ok, %{count: 0}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest)
    end

    test "refuses while the key of a live subject is not in the store, naming how many, and changes nothing", %{a: a, subject: s} do
      File.rm!(dek(a, s))
      assert {:error, {:subjects_missing, 1}} = bind!(1)
      assert binding_rows() == []
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, bind_args(1), out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "1 live subject(s)"
      assert text =~ "mix acme.kms.report"
    end

    test "a live subject whose key was destroyed (a tombstone) is not present either", %{subject: s} do
      {:ok, _} = Kms.shred(s)
      assert {:error, {:subjects_missing, 1}} = bind!(1)
      assert binding_rows() == []
    end

    test "refuses on a store that is not healthy" do
      FileBacked.simulate_outage(true)
      assert {:error, {:store_not_healthy, _}} = bind!(1)
      FileBacked.simulate_outage(false)
      assert binding_rows() == []
    end

    test "refuses for an adapter without an identity" do
      assert {:error, :not_supported} = bind!(1, adapter: Samen.Kms.InMemory)
    end

    test "bound already: nothing changes, exit 0" do
      assert {:ok, _} = bind!(1)
      [[id]] = binding_rows()
      assert {:ok, %{bound: :already}} = bind!(99)
      assert binding_rows() == [[id]]
    end

    test "without a count it prints the count to pass and changes nothing" do
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "mix acme.kms.bind --count 1"
      assert binding_rows() == []
      {out, lines} = io()
      assert 0 = Reconcile.command(:bind, bind_args(1), out, repo: @repo, app: "acme")
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "bound this database"
    end

    test "a bound database without a count says it is already bound and exits 0" do
      assert {:ok, _} = bind!(1)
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

    defmodule HeldReader do
      @moduledoc false
      def state(_repo, _opts) do
        send(:kms_binding_held_reader_test, {:reading, self()})

        receive do
          :release -> {:mismatch, %{database: "ab12cd34" <> String.duplicate("0", 56), store: "ef56ab12" <> String.duplicate("0", 56)}}
        end
      end
    end

    test "a reset joins a refresh that is running: the state that refresh read is not remembered after the reset" do
      Process.register(self(), :kms_binding_held_reader_test)
      Binding.reset(@repo)
      :ok = Binding.refresh_async(@repo, reader: HeldReader)
      assert_receive {:reading, reader}

      reset = Task.async(fn -> Binding.reset(@repo) end)
      send(reader, :release)
      assert Task.await(reset) == :ok
      Binding.await_idle()

      refute Binding.cached_mismatch?(@repo)
      # control: the same refresh with no reset after it is remembered
      :ok = Binding.refresh_async(@repo, reader: HeldReader)
      assert_receive {:reading, reader}
      send(reader, :release)
      Binding.await_idle()
      assert Binding.cached_mismatch?(@repo)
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

  # ---- round 2 ------------------------------------------------------------------------------------------------------

  defp lost_live_subject(a) do
    s = subj()
    {:ok, _} = write(s)
    File.rm!(dek(a, s))
    s
  end

  defp accept!(count, opts \\ []), do: Reconcile.accept_lost_keys!(@repo, count, Reconcile.report(@repo).lost_digest, opts)

  describe "a key store with the same subject ids and other key material" do
    setup %{a: a, b: b} do
      {present, _} = unbound_with_rows(a)
      lost = lost_live_subject(a)
      @repo.query!("DELETE FROM kms_store_binding")
      # another deployment's directory: it holds `sys:bidx` and, under the same subject id, a key of its own
      use_store(b)
      {:ok, _} = FileBacked.generate_subject_key(present)
      {:ok, _} = FileBacked.generate_subject_key("sys:bidx")
      {:ok, present: present, lost: lost}
    end

    test "the report calls the store foreign and says how many keys are present", %{present: present} do
      report = Reconcile.report(@repo)
      assert report.store_proof == :foreign
      assert report.proof_counts == %{present: 1, checked: 2, truncated?: false}

      {out, lines} = io()
      assert 0 = Reconcile.command(:report, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "keys present for 1 of 2 live subjects"
      assert text =~ "not this database's"
      assert present
    end

    test "recording lost keys is refused, also with the total-loss consent, and writes nothing" do
      report = Reconcile.report(@repo)
      before = @repo.all(from(v in VaultRow, order_by: v.token, select: {v.token, v.state}))
      assert {:error, :store_not_this_database} = Reconcile.accept_lost_keys!(@repo, length(report.lost), report.lost_digest)
      assert {:error, :store_not_this_database} = Reconcile.accept_lost_keys!(@repo, length(report.lost), report.lost_digest, store_holds_no_key: true)
      assert @repo.all(from(v in VaultRow, order_by: v.token, select: {v.token, v.state})) == before
    end

    test "kms.bind is refused and writes nothing", %{lost: lost} do
      @repo.delete_all(from(v in VaultRow, where: v.subject_id == ^lost))
      assert {:error, :store_not_this_database} = bind!(1)
      assert binding_rows() == []
    end

    test "control: the store that holds this database's keys proves it and binds", %{a: a, lost: lost} do
      use_store(a)
      assert Reconcile.report(@repo).store_proof == :present
      assert {:ok, %{count: 1}} = accept!(1)
      assert {:ok, %{bound: :now, subjects: 1}} = bind!(1)
      assert lost
    end
  end

  describe "a deployment that is not bound yet records a lost key, then binds" do
    setup %{a: a} do
      {_present, _} = unbound_with_rows(a)
      lost = lost_live_subject(a)
      @repo.query!("DELETE FROM kms_store_binding")
      {:ok, lost: lost}
    end

    test "the report lists the lost subject, and says the store holds a key of this database", %{lost: lost} do
      report = Reconcile.report(@repo)
      assert report.binding == {:unbound, :rows}
      assert report.lost == [lost]
      assert report.store_proof == :present
    end

    test "accept works, the erasure completes as key_lost, and the bind then works", %{lost: lost} do
      assert {:error, {:subjects_missing, 1}} = bind!(2)
      assert {:ok, %{count: 1, subjects: [^lost]}} = accept!(1)
      assert {:ok, %{report: %{outcome: "key_lost"}}} = Erasure.shred(lost)
      # recorded lost is not live: the bind counts the one subject whose key is present
      assert {:ok, %{bound: :now, subjects: 1}} = bind!(1)
      assert binding_rows() == [[store_id()]]
    end

    test "the bind refusal points at the order", %{lost: lost} do
      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, bind_args(2), out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "kms.report"
      assert text =~ "kms.accept_lost_keys"
      assert lost
    end

    test "the table missing: accept works as it did before the migration", %{lost: lost} do
      @repo.query!("DROP TABLE kms_store_binding")
      assert Reconcile.report(@repo).binding == :no_table
      assert {:ok, %{count: 1, subjects: [^lost]}} = accept!(1)
    end

    test "a store of another database (no live subject's key present): the writer refuses, naming the extra consent, and writes nothing", %{b: b} do
      use_store(b)
      report = Reconcile.report(@repo)
      assert report.store_proof == :none
      before = @repo.all(from(v in VaultRow, order_by: v.token, select: {v.token, v.state}))

      assert {:error, :store_holds_no_key} = accept!(length(report.lost))
      assert @repo.all(from(v in VaultRow, order_by: v.token, select: {v.token, v.state})) == before

      assert {:ok, %{count: n}} = accept!(length(report.lost), store_holds_no_key: true)
      assert n == length(report.lost)
    end

    test "reshred has no total-loss form: it refuses on a store that holds no key of this database", %{b: b} do
      use_store(b)
      report = Reconcile.report(@repo)
      assert {:error, :store_holds_no_key} = Reconcile.reshred!(@repo, 0, report.reshred_digest, store_holds_no_key: true)
    end

    test "control: on the store that holds this database's keys a reshred of nothing is accepted", %{a: a} do
      use_store(a)
      report = Reconcile.report(@repo)
      assert {:ok, %{count: 0}} = Reconcile.reshred!(@repo, 0, report.reshred_digest)
    end

    test "the report says so in words before any list, and shows the line with the extra consent", %{b: b} do
      use_store(b)
      {out, lines} = io()
      assert 0 = Reconcile.command(:report, [], out, repo: @repo, app: "acme")
      [first_lines | _] = [lines.() |> Enum.map_join("\n", &elem(&1, 1))]
      {words, _} = :binary.match(first_lines, "holds no key of this database")
      {list, _} = :binary.match(first_lines, "subjects whose key is missing while their data is live")
      assert words < list
      assert first_lines =~ "--store-holds-no-key"

      {out2, lines2} = io()
      assert 1 = Reconcile.command(:accept_lost_keys, ["--count", "1", "--set", "000000000000"], out2, repo: @repo, app: "acme")
      assert lines2.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "--store-holds-no-key"
    end

    test "the extra consent is a flag of the command, and the release form prints it too", %{b: b} do
      use_store(b)
      report = Reconcile.report(@repo)
      n = length(report.lost)
      {out, lines} = io()
      assert 1 = Reconcile.command(:accept_lost_keys, ["--count", "#{n}", "--set", report.lost_digest], out, repo: @repo, app: "acme", form: :release)
      assert lines.() |> Enum.map_join("\n", &elem(&1, 1)) =~ "--store-holds-no-key"
      {out2, _} = io()
      assert 0 = Reconcile.command(:accept_lost_keys, ["--count", "#{n}", "--set", report.lost_digest, "--store-holds-no-key"], out2, repo: @repo, app: "acme")
    end

    test "a mismatch still refuses (the database is bound to the other store)", %{b: b} do
      use_store(b)
      {:ok, _} = capture_log(fn -> :ok end) && {:ok, :unused}
      use_store(b)
      @repo.query!("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'ab' || repeat('0', 62), now() AT TIME ZONE 'utc')")
      assert {:error, {:store_not_healthy, :store_mismatch}} = accept!(0)
    end
  end

  describe "the proof that a store belongs to a database that is not bound, read in pages" do
    setup %{a: a} do
      subs = for i <- 1..5, do: "kbz-#{i}"
      for s <- subs, do: {:ok, _} = write(s)
      @repo.query!("DELETE FROM kms_store_binding")
      {:ok, subs: subs, a: a}
    end

    test "a subject with several live rows is one subject in the counts", %{subs: subs} do
      {:ok, _} = Vault.store_field("kbz-2", :pii_name, :full_name, "Alice Anders", @repo)
      {:ok, _} = Vault.store_field("kbz-2", :pii_phone, :phones, "+15550000000", @repo)

      for page <- [1, 2, 3, 500] do
        assert %{present: 5, checked: 5, truncated?: false} == Reconcile.report(@repo, page_size: page).proof_counts, "page_size #{page}"
      end

      assert length(subs) == 5
    end

    test "the key of the last live subject is found on a later page, whatever the page size", %{subs: subs, a: a} do
      for s <- Enum.take(subs, 4), do: File.rm!(dek(a, s))
      for page <- [1, 2, 3, 5, 500], do: assert(Reconcile.report(@repo, page_size: page).store_proof == :present, "page_size #{page}")
    end

    test "no live subject's key present is :none, also when the subjects fill the pages exactly", %{subs: subs, a: a} do
      for s <- subs, do: File.rm!(dek(a, s))
      for page <- [1, 2, 3, 5, 500], do: assert(Reconcile.report(@repo, page_size: page).store_proof == :none, "page_size #{page}")
    end

    test "at most max live subjects are looked at: none present among them is :unknown, not :none; a key among them proves", %{subs: subs, a: a} do
      for s <- subs, do: File.rm!(dek(a, s))
      report = Reconcile.report(@repo, max: 2)
      assert report.store_proof == :unknown
      assert report.proof_counts == %{present: 0, checked: 2, truncated?: true}
      assert report.proof_counts == Reconcile.report(@repo, max: 2, page_size: 1).proof_counts

      # as many live subjects as max: all of them were looked at, nothing is cut off
      assert %{store_proof: :none, proof_counts: %{checked: 5, truncated?: false}} = Reconcile.report(@repo, max: 5)
      assert %{store_proof: :none, proof_counts: %{checked: 5, truncated?: false}} = Reconcile.report(@repo, max: 5, page_size: 5)

      # a subject recorded lost after the last live one is not more live subjects
      {:ok, _} = Vault.store_field("zzz-lost", :pii_email, :emails, "l@example.test", @repo)
      @repo.update_all(from(v in VaultRow, where: v.subject_id == "zzz-lost"), set: [state: "key_lost"])
      assert %{store_proof: :none, proof_counts: %{checked: 5, truncated?: false}} = Reconcile.report(@repo, max: 5)

      {:ok, _} = FileBacked.generate_subject_key("kbz-1")
      assert %{store_proof: :foreign, proof_counts: %{present: 1, truncated?: true}} = Reconcile.report(@repo, max: 2)
    end

    test "a subject recorded lost is not live: its key does not prove the store", %{subs: subs, a: a} do
      for s <- Enum.take(subs, 4), do: File.rm!(dek(a, s))
      @repo.update_all(from(v in VaultRow, where: v.subject_id == "kbz-5"), set: [state: "key_lost"])
      assert Reconcile.report(@repo).store_proof == :none
    end

    test "nothing live: :no_live, which a record of nothing accepts and a reshred refuses" do
      @repo.delete_all(VaultRow)
      report = Reconcile.report(@repo)
      assert report.store_proof == :no_live
      assert {:ok, %{count: 0}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest)
      assert {:error, :nothing_live_to_prove} = Reconcile.reshred!(@repo, 0, report.reshred_digest)
    end

    test "a binding that cannot be read refuses the writers by name", %{} do
      report = Reconcile.report(@repo, adapter: Samen.KmsBindingTest.IdError)
      assert {:unknown, :broken} = report.binding
      assert {:error, {:store_not_bound, {:unknown, :broken}}} = Reconcile.accept_lost_keys!(@repo, 0, report.lost_digest, adapter: Samen.KmsBindingTest.IdError)
      assert {:error, {:store_not_bound, {:unknown, :broken}}} = Reconcile.reshred!(@repo, 0, report.reshred_digest, adapter: Samen.KmsBindingTest.IdError)
    end

    test "the report in the none case prints only the line with the extra consent", %{subs: subs, a: a} do
      for s <- subs, do: File.rm!(dek(a, s))
      {out, lines} = io()
      assert 0 = Reconcile.command(:report, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "--store-holds-no-key"
      refute text =~ "to record them as lost"
    end

    test "kms.bind takes its count and bound alone: --set and the extra consent are refused" do
      args = bind_args(5)
      {out, _} = io()
      assert 1 = Reconcile.command(:bind, args ++ ["--set", "000000000000"], out, repo: @repo, app: "acme")
      assert 1 = Reconcile.command(:bind, args ++ ["--store-holds-no-key"], out, repo: @repo, app: "acme")
      assert binding_rows() == []
      assert 0 = Reconcile.command(:bind, args, out, repo: @repo, app: "acme")
    end
  end

  describe "the cached mismatch" do
    test "a bound state in the cache does not stop a write" do
      {:ok, _} = write(subj())
      assert {:ok, _} = Binding.refresh(@repo)
      assert {:ok, {:bound, _}} = Binding.read(@repo)
      refute Binding.cached_mismatch?(@repo)
      assert {:ok, _} = write(subj())
    end

    test "with no vault repo configured nothing is cached to ask" do
      assert {:ok, _} = Binding.refresh(@repo)
      saved = Application.get_env(:samen_core, :vault_repo)
      Application.delete_env(:samen_core, :vault_repo)
      on_exit(fn -> Application.put_env(:samen_core, :vault_repo, saved) end)
      refute Binding.cached_mismatch_configured?()
    end

    test "a state that is missing or failed is due to be read again; a final one is not" do
      Binding.reset(@repo)
      assert Binding.refresh_due?(@repo)
      {:ok, _} = write(subj())
      assert {:ok, _} = Binding.refresh(@repo)
      assert {:ok, {:bound, _}} = Binding.read(@repo)
      refute Binding.refresh_due?(@repo)

      defmodule Boom2 do
        @moduledoc false
        def state(_repo, _opts), do: raise("x")
      end

      Binding.reset(@repo)
      capture_log(fn -> assert :failed = Binding.refresh(@repo, reader: Boom2) end)
      assert Binding.refresh_due?(@repo)
    end

    test "no state read yet is not a mismatch" do
      Binding.reset(@repo)
      refute Binding.cached_mismatch?(@repo)
    end
  end

  describe "every key creation asks the binding" do
    setup %{a: a, b: b} do
      {:ok, _} = write(subj())
      use_store(b)
      {:ok, a: a, b: b}
    end

    test "the blind-index key: a mismatch refuses and creates nothing", %{b: b} do
      assert {:error, :key_store_mismatch} = capture_log(fn -> send(self(), {:r, Samen.Auth.BlindIndex.ensure_bidx_key(&Mix.env/0, resources: [], domains: [])}) end) && receive(do: ({:r, r} -> r))
      refute File.exists?(dek(b, "sys:bidx"))
    end

    test "the fleet subject key: a mismatch refuses and creates nothing", %{b: b} do
      assert {:error, :key_store_mismatch} = Samen.Fleet.SubjectKey.fetch("flt-app-1")
      refute File.exists?(dek(b, "flt:subject:flt-app-1"))
    end

    test "the fleet credential wrap: a mismatch refuses and creates nothing", %{b: b} do
      assert {:error, :key_store_mismatch} = Samen.Fleet.Registry.register_app(SamenCore.Support.FleetFixture, %{slug: "mm-#{System.unique_integer([:positive])}", display_name: "x"}, Samen.Fleet.AdminActor.new("a"))
      assert Path.wildcard(Path.join([b, "subjects", "flt:credential:*"])) == []
    end

    test "control: the store the database is bound to makes each of them", %{a: a} do
      use_store(a)
      assert :ok = Samen.Auth.BlindIndex.ensure_bidx_key(&Mix.env/0, resources: [], domains: [])
      assert {:ok, _} = Samen.Fleet.SubjectKey.fetch("flt-app-2")
      assert {:ok, _} = Samen.Fleet.Registry.register_app(SamenCore.Support.FleetFixture, %{slug: "ok-#{System.unique_integer([:positive])}", display_name: "x"}, Samen.Fleet.AdminActor.new("a"))
    end

    test "no source outside the guarded modules calls generate_subject_key" do
      allowed = ~w(vault.ex auth/blind_index.ex fleet/subject_key.ex fleet/registry.ex kms/file_backed.ex kms/in_memory.ex kms/aws_kms_dynamo.ex kms.ex)

      offenders =
        for path <- Path.wildcard(Path.expand("../lib/**/*.ex", __DIR__)),
            rel = Path.relative_to(path, Path.expand("../lib/samen", __DIR__)),
            rel not in allowed,
            File.read!(path) =~ ~r/\.generate_subject_key\(/,
            do: rel

      assert offenders == []

      for rel <- ~w(vault.ex auth/blind_index.ex fleet/subject_key.ex fleet/registry.ex) do
        assert File.read!(Path.expand("../lib/samen/" <> rel, __DIR__)) =~ ~r/Binding\.guard_(key_creation|configured)/, rel
      end
    end

    test "a write under an :active key refuses when the boot-time state is a mismatch", %{a: a, b: b} do
      # the subject has a key that unwraps in the store in use (b) and rows in the vault: only the binding refuses the write
      s = subj()
      use_store(a)
      {:ok, _} = write(s)
      use_store(b)
      {:ok, _} = FileBacked.generate_subject_key(s)
      assert {:ok, _} = Binding.refresh(@repo)
      assert {:ok, {:mismatch, _}} = Binding.read(@repo)
      assert {:error, :key_store_mismatch} = capture_log(fn -> send(self(), {:r, write(s)}) end) && receive(do: ({:r, r} -> r))

      # control: the same write, before the node has read the mismatch, goes through
      Binding.reset(@repo)
      assert {:ok, _} = write(s)
    end
  end

  describe "a first write that loses a race" do
    test "the loser is refused and makes no key file", %{a: a} do
      Application.put_env(:samen_core, :kms_binding_before_write, fn repo ->
        repo.query!("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'cd' || repeat('0', 62), now() AT TIME ZONE 'utc')")
      end)

      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_before_write) end)
      s = subj()
      capture_log(fn -> assert {:error, :key_store_mismatch} = write(s) end)
      refute File.exists?(dek(a, s))
      assert [[id]] = binding_rows()
      assert String.starts_with?(id, "cd")
    end

    test "bind/2 that loses the race is refused and changes no row" do
      seam = fn repo -> repo.query!("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'ef' || repeat('0', 62), now() AT TIME ZONE 'utc')") end
      assert {:error, {:mismatch, %{database: "ef" <> _, store: store}}} = Binding.bind(@repo, before_write: seam)
      assert store == store_id()
      assert [["ef" <> _]] = binding_rows()
    end
  end

  describe "kms.bind checks every live subject" do
    setup %{a: a} do
      {_s, _} = unbound_with_rows(a)
      :ok
    end

    test "the dry run attests every key and prints the count to pass" do
      plan = Reconcile.bind_plan(@repo)
      assert %{count: 1, missing: 0} = plan

      {out, lines} = io()
      assert 1 = Reconcile.command(:bind, [], out, repo: @repo, app: "acme")
      text = lines.() |> Enum.map_join("\n", &elem(&1, 1))
      assert text =~ "mix acme.kms.bind --count 1"
      refute text =~ "as-of"
      assert binding_rows() == []
    end

    test "a count of 0 on a database with live subjects refuses and writes nothing" do
      assert {:error, {:count_mismatch, 1}} = bind!(0)
      {out, _} = io()
      assert 1 = Reconcile.command(:bind, ["--count", "0"], out, repo: @repo, app: "acme")
      assert binding_rows() == []
    end

    test "a count that is not the number of live subjects refuses" do
      assert {:error, {:count_mismatch, 1}} = bind!(2)
      assert binding_rows() == []
      assert {:ok, %{bound: :now, subjects: 1}} = bind!(1)
    end

    test "a subject whose key file is missing refuses, however recent the subject is", %{a: a} do
      recent = "zzz-" <> subj()
      {:ok, _} = write(recent)
      File.rm!(dek(a, recent))
      for page <- [1, 2, 500], do: assert({:error, {:subjects_missing, 1}} = bind!(2, page_size: page), "page_size #{page}")
      assert binding_rows() == []
    end

    test "a subject written between the scan and the lock stops the bind, which changes nothing" do
      hook = fn -> {:ok, _} = write(subj()) end
      assert {:error, :snapshot_changed} = bind!(1, after_scan: hook)
      assert binding_rows() == []
    end

    test "one subject erased and another written between the scan and the lock (the same count) stops the bind" do
      [s] = @repo.all(from(v in VaultRow, where: v.state == "active", distinct: true, select: v.subject_id))

      hook = fn ->
        @repo.update_all(from(v in VaultRow, where: v.subject_id == ^s), set: [state: "shredded"])
        {:ok, _} = write(subj())
      end

      assert {:error, :snapshot_changed} = bind!(1, after_scan: hook)
      assert binding_rows() == []
    end

    test "a subject that leaves the live set between the scan and the lock stops the bind" do
      [s] = @repo.all(from(v in VaultRow, where: v.state == "active", distinct: true, select: v.subject_id))
      hook = fn -> @repo.update_all(from(v in VaultRow, where: v.subject_id == ^s), set: [state: "shredded"]) end
      assert {:error, :snapshot_changed} = bind!(1, after_scan: hook)
      assert binding_rows() == []
    end

    defmodule Counting do
      @moduledoc false
      @behaviour Samen.Kms
      defdelegate generate_subject_key(s), to: Samen.Kms.FileBacked
      defdelegate unwrap(s), to: Samen.Kms.FileBacked
      defdelegate shred(s), to: Samen.Kms.FileBacked
      defdelegate key_material_present?(s), to: Samen.Kms.FileBacked
      defdelegate pseudonym(a, b), to: Samen.Kms.FileBacked
      defdelegate backups_disabled?(), to: Samen.Kms.FileBacked
      defdelegate list_active_subjects(), to: Samen.Kms.FileBacked
      defdelegate store_status(), to: Samen.Kms.FileBacked
      defdelegate store_id(), to: Samen.Kms.FileBacked
      def attest(s) do
        send(Application.fetch_env!(:samen_core, :kms_binding_test_pid), {:attest, s})
        Samen.Kms.FileBacked.attest(s)
      end
    end

    test "the keys are attested outside the transaction and the lock: every attest comes before the lock is taken" do
      Application.put_env(:samen_core, :kms_binding_test_pid, self())
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_test_pid) end)
      for _ <- 1..3, do: {:ok, _} = write(subj())
      plan = Reconcile.bind_plan(@repo, adapter: Counting)
      test_pid = self()

      assert {:ok, %{bound: :now}} =
               Reconcile.bind!(@repo, plan.count, adapter: Counting, page_size: 2, in_lock: fn -> send(test_pid, :lock_taken) end)

      {:messages, messages} = Process.info(self(), :messages)
      attests = Enum.count(messages, &match?({:attest, _}, &1))
      lock_at = Enum.find_index(messages, &(&1 == :lock_taken))
      assert attests >= plan.count
      assert lock_at == attests
      assert Enum.at(messages, lock_at - 1) |> elem(0) == :attest
    end

    defmodule BidxYes do
      @moduledoc false
      def indexed_values(_opts), do: :values
    end

    defmodule BidxNone do
      @moduledoc false
      def indexed_values(_opts), do: :none
    end

    defmodule BidxUnknown do
      @moduledoc false
      def indexed_values(_opts), do: :unknown
    end

    test "no live subject: the store must hold what the database already depends on (sys:bidx)", %{a: a} do
      @repo.delete_all(VaultRow)
      assert Reconcile.bind_plan(@repo).count == 0

      assert {:error, {:blind_index_key_missing, "sys:bidx"}} = bind!(0, blind_index: BidxYes)
      assert {:error, {:blind_index_key_missing, :unknown}} = bind!(0, blind_index: BidxUnknown)
      assert binding_rows() == []

      # with no value indexed, nothing is depended on; with the key present, it is there
      assert {:ok, %{bound: :now, subjects: 0}} = bind!(0, blind_index: BidxNone)
      @repo.query!("DELETE FROM kms_store_binding")
      {:ok, _} = Samen.Kms.FileBacked.generate_subject_key("sys:bidx")
      assert {:ok, %{bound: :now}} = bind!(0, blind_index: BidxYes)
      assert a
    end
  end

  defmodule DownRepo do
    @moduledoc false
    def query!(_sql, _params \\ []), do: raise(DBConnection.ConnectionError, "the database is down")
    def exists?(_q), do: raise(DBConnection.ConnectionError, "the database is down")
    def transaction(_fun), do: raise(DBConnection.ConnectionError, "the database is down")
  end

  describe "a database error keeps the contracts" do
    test "state and the key creation guard answer unavailable, they do not raise" do
      capture_log(fn ->
        assert {:unknown, :database} = Binding.state(DownRepo)
        assert {:error, :unavailable} = Binding.guard_key_creation(DownRepo)
        assert {:error, :unavailable} = Binding.bind(DownRepo)
      end)
    end

    test "a vault write whose binding cannot be read returns {:error, :unavailable} and makes no key", %{a: a} do
      @repo.query!("ALTER TABLE kms_store_binding RENAME COLUMN store_id TO store_id_hidden")
      s = subj()
      capture_log(fn -> assert {:error, :unavailable} = write(s) end)
      refute File.exists?(dek(a, s))
    end

    test "the start-up check raises Refused for a database it cannot read, as the other boot reads do" do
      error = assert_raise Binding.Refused, fn -> capture_log(fn -> Binding.boot_check!(DownRepo, env_reader: fn -> :dev end) end) end
      assert error.message =~ "could not be read"
    end
  end

  describe "what a developer is told" do
    test "a mismatch outside production names the dev key directory and the reset", %{b: b} do
      {:ok, _} = write(subj())
      use_store(b)
      log = capture_log(fn -> Binding.boot_check!(@repo, env_reader: fn -> :dev end) end)
      assert log =~ "mix ecto.drop"
      assert log =~ "mix setup"
      assert log =~ FileBacked.key_dir()
    end

    test "the table missing says the migration is not applied", %{} do
      assert Binding.describe(:no_table) =~ "migration"
    end

    defmodule IdEcho do
      @moduledoc false
      def store_id(opts) do
        send(Application.fetch_env!(:samen_core, :kms_binding_test_pid), {:store_id_opts, opts})
        {:ok, "echo"}
      end
    end

    test "the identity of the store is asked with the environment the caller names", %{} do
      Application.put_env(:samen_core, :kms_binding_test_pid, self())
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_test_pid) end)
      reader = fn -> :dev end
      assert {:unbound, _} = Binding.state(@repo, adapter: IdEcho, env_reader: reader)
      assert_received {:store_id_opts, opts}
      assert opts[:env_reader] == reader
    end
  end

  describe "the first automatic bind checks what the database already depends on" do
    test "blind-index values and no sys:bidx in the store: the first key is refused and binds nothing" do
      assert {:error, {:blind_index_key_missing, "sys:bidx"}} = Binding.guard_key_creation(@repo, blind_index: Samen.KmsBindingTest.BidxYes)
      assert binding_rows() == []
    end

    test "control: with sys:bidx in the store, or no blind-index value, the first key binds" do
      {:ok, _} = FileBacked.generate_subject_key("sys:bidx")
      assert :ok = Binding.guard_key_creation(@repo, blind_index: Samen.KmsBindingTest.BidxYes)
      assert [[_]] = binding_rows()
      @repo.query!("DELETE FROM kms_store_binding")
      assert :ok = Binding.guard_key_creation(@repo, blind_index: Samen.KmsBindingTest.BidxNone)
      assert [[_]] = binding_rows()
    end
  end

  describe "the test seams are not production switches" do
    test "a vault repo that is not configured is not a binding that can be skipped in production" do
      saved = Application.get_env(:samen_core, :vault_repo)
      Application.delete_env(:samen_core, :vault_repo)
      on_exit(fn -> Application.put_env(:samen_core, :vault_repo, saved) end)
      assert {:error, :unavailable} = Binding.guard_configured(env_reader: prod())
      assert :ok = Binding.guard_configured(env_reader: fn -> :dev end)
    end

    test "the seams are read only where the code is compiled for tests" do
      source = File.read!(Path.expand("../lib/samen/kms/binding.ex", __DIR__))
      assert source =~ "Application.compile_env(:samen_core, :binding_test_seams, false)"
      assert Regex.scan(~r/Application\.get_env\(:samen_core, :kms_binding_/, source) == [], "a seam is read through the gated reader only"
    end
  end

  describe "a node that read a mismatch writes nothing under a key either" do
    setup %{a: a, b: b} do
      s = subj()
      {:ok, _} = write(s)
      File.cp!(dek(a, s), dek(b, s))
      use_store(b)
      assert {:ok, _} = Binding.refresh(@repo)
      assert Binding.cached_mismatch?(@repo)
      {:ok, subject: s}
    end

    test "the audit chain encrypts no subject payload under it", %{subject: s} do
      attrs = %{org_id: "00000000-0000-4000-8000-000000000051", event_type: "probe", subject_id: s, subject_payload: "x", actor_id: "t", detail: "d"}
      assert {:error, {:subject_key_unavailable, :key_store_mismatch}} = Samen.AuditChain.append(attrs)
    end

    test "an erasure is refused with the honest error and records nothing", %{subject: s, a: a} do
      assert {:error, :key_store_mismatch} = Erasure.shred(s, repo: @repo)
      assert {:error, :key_store_mismatch} = Kms.shred(s)
      use_store(a)
      assert {:ok, %{state: :active}} = FileBacked.attest(s)
      assert @repo.aggregate(from(r in Samen.Erasure.Report, where: r.subject_id == ^s), :count) == 0
    end

    test "a key is destroyed in no store of another database; control: in the store of this one it is", %{subject: s, a: a, b: b} do
      assert {:error, :key_store_mismatch} = Kms.shred(s)
      assert File.exists?(dek(b, s))

      use_store(a)
      Binding.reset(@repo)
      assert {:ok, _} = Kms.shred(s)
      refute File.exists?(dek(a, s))
    end

    test "a fleet handle is refused with a key of the other store present; control: the store of this database derives one", %{a: a, b: b} do
      {:ok, _} = FileBacked.generate_subject_key("flt:subject:flt-app-10")
      assert File.exists?(dek(b, "flt:subject:flt-app-10"))
      assert {:error, :key_store_mismatch} = Samen.Fleet.SubjectKey.hmac("flt-app-10", "org")

      use_store(a)
      Binding.reset(@repo)
      assert {:ok, handle} = Samen.Fleet.SubjectKey.hmac("flt-app-10", "org")
      assert handle =~ ~r/\A[0-9a-f]{32}\z/
    end

    test "the fleet handle is derived from no key of it", %{b: b} do
      {:ok, _} = FileBacked.generate_subject_key("flt:subject:flt-app-9")
      assert File.exists?(dek(b, "flt:subject:flt-app-9"))
      assert {:error, :key_store_mismatch} = Samen.Fleet.SubjectKey.hmac("flt-app-9", "org")
    end
  end

  describe "the node's view of the binding refreshes on its own" do
    test "a binding made after the start is learned within one TTL, with no probe", %{a: a} do
      {_s, _} = unbound_with_rows(a)
      Application.put_env(:samen_core, :kms_binding_ttl_ms, 20)
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_ttl_ms) end)
      assert :ok = Binding.boot_check!(@repo, env_reader: fn -> :dev end)
      assert {:ok, {:unbound, :rows}} = Binding.read(@repo)
      refute Binding.cached_mismatch?(@repo)

      # another key store binds the database; nobody sends a probe to this node
      @repo.query!("INSERT INTO kms_store_binding (id, store_id, bound_at) VALUES (1, 'cd' || repeat('0', 62), now() AT TIME ZONE 'utc')")
      :ok = Samen.Kms.Binding.Refresher.notify(self())
      Samen.Kms.Binding.Refresher.watch(@repo)
      assert_receive {:binding_refreshed, @repo}, 5_000
      assert Binding.cached_mismatch?(@repo)
    end

    test "a process that asked to be told and ended is forgotten; control: a live one is kept" do
      :ok = Samen.Kms.Binding.Refresher.notify(self())
      {pid, ref} = spawn_monitor(fn -> Samen.Kms.Binding.Refresher.notify(self()) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
      # the refresher's own monitor message is ahead of this call only once it was delivered: wait for the state, bounded
      told = fn -> :sys.get_state(Samen.Kms.Binding.Refresher).notify end
      assert Enum.any?(1..200, fn _ -> pid not in told.() || (Process.sleep(5) && false) end)
      assert self() in told.()
    end

    test "a reset ends the watch: no later pass reads the state of the repo again", %{a: a} do
      {_s, _} = unbound_with_rows(a)
      Application.put_env(:samen_core, :kms_binding_ttl_ms, 20)
      on_exit(fn -> Application.delete_env(:samen_core, :kms_binding_ttl_ms) end)
      :ok = Samen.Kms.Binding.Refresher.notify(self())
      Samen.Kms.Binding.Refresher.watch(@repo)
      # positive control: the watched repo is passed over, again and again
      assert_receive {:binding_refreshed, @repo}, 5_000
      assert_receive {:binding_refreshed, @repo}, 5_000
      assert {:ok, {:unbound, :rows}} = Binding.read(@repo)

      Binding.reset(@repo)
      flush_refreshed()
      refute_receive {:binding_refreshed, @repo}, 200
      assert Binding.refresh_due?(@repo)
      assert :atomics.get(:persistent_term.get({Binding, :cell, @repo}), 2) == 0
    end
  end
end
