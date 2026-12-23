defmodule Samen.KmsDatabaseCopyTest do
  @moduledoc """
  The managed key store (ADR-057) keeps wrapped keys in the database, so a copy of the database is a copy of the keys. Physical:
  every copy is made with `CREATE DATABASE ... TEMPLATE`. `LiveRepo` is the database in use, `CopyRepo` a copy taken earlier.
  """
  # MUTATION_OWNS: samen_core/lib/samen/kms/database_backed.ex
  # MUTATION_OWNS: samen_core/lib/samen/kms/fingerprint.ex
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias Samen.{Erasure, Kms, Vault}
  alias Samen.Kms.{Binding, DatabaseBacked, ErasureList, Fingerprint, Reconcile}
  alias Samen.NoPlaintextPii.Context
  alias Samen.NoPlaintextPii.Tiers.PostShred.BackupPitr
  alias SamenCore.Support.FakeWrapper

  defmodule LiveRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  defmodule CopyRepo do
    @moduledoc false
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  setup_all do
    config = Keyword.take(SamenCore.TestRepo.config(), [:hostname, :port, :username, :password, :database, :socket_dir, :socket])
    template = config[:database] <> "_scratch_copybase_1"
    cfg = Keyword.put(config, :database, template)
    :ok = Samen.TestDb.reset!(cfg)
    start_repo!(LiveRepo, config, template)
    Samen.SchemaScratch.migrate(LiveRepo, Path.expand("../priv/test_repo/migrations", __DIR__))
    stop_repo(LiveRepo)
    on_exit(fn -> Samen.TestDb.drop!(cfg) end)
    {:ok, config: config, template: template}
  end

  setup %{config: config, template: template} do
    n = System.unique_integer([:positive])
    live = "#{config[:database]}_scratch_mlive_#{n}"
    copy = "#{config[:database]}_scratch_mcopy_#{n}"
    copy_db!(config, template, live)
    start_repo!(LiveRepo, config, live)
    start_supervised!({FakeWrapper, ["k1"]})

    saved = Map.new([:vault_repo, :kms_adapter, :kms_wrapper], &{&1, Application.get_env(:samen_core, &1)})
    use_managed(LiveRepo)
    Fingerprint.hold(nil)

    on_exit(fn ->
      Fingerprint.hold(nil)
      System.delete_env("SAMEN_ERASURES_DATABASE_URL")
      for {k, v} <- saved, do: if(v == nil, do: Application.delete_env(:samen_core, k), else: Application.put_env(:samen_core, k, v))
      for repo <- [LiveRepo, CopyRepo], do: Binding.reset(repo)
      for repo <- [LiveRepo, CopyRepo], do: stop_repo(repo)
      for db <- [live, copy], do: Samen.TestDb.drop!(Keyword.put(config, :database, db))
    end)

    {:ok, live: live, copy: copy}
  end

  defp use_managed(repo) do
    Application.put_env(:samen_core, :vault_repo, repo)
    Application.put_env(:samen_core, :kms_adapter, DatabaseBacked)
    Application.put_env(:samen_core, :kms_wrapper, FakeWrapper)
  end

  defp copy_db!(config, from, to) do
    :ok = Samen.TestDb.drop!(Keyword.put(config, :database, to))
    {:ok, admin} = Postgrex.start_link(Keyword.put(config, :database, "postgres"))
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{to}" TEMPLATE "#{from}"), [], timeout: 60_000)
    GenServer.stop(admin)
  end

  defp start_repo!(repo, config, db) do
    Application.put_env(:samen_core, repo, Keyword.merge(config, database: db, pool_size: 3, log: false))
    {:ok, _} = repo.start_link()
  end

  defp stop_repo(repo) do
    if pid = Process.whereis(repo), do: Supervisor.stop(pid)
  catch
    :exit, _ -> :ok
  end

  # a copy of the live database as it is now, opened as `CopyRepo`
  defp copy!(%{config: config, live: live, copy: copy}) do
    stop_repo(CopyRepo)
    stop_repo(LiveRepo)
    copy_db!(config, live, copy)
    start_repo!(LiveRepo, config, live)
    start_repo!(CopyRepo, config, copy)
  end

  defp person(name) do
    id = "#{name}-#{System.unique_integer([:positive])}"
    {:ok, _} = Vault.store_field(id, :pii_email, :emails, id <> "@example.test", LiveRepo)
    id
  end

  defp erase!(id, repo \\ LiveRepo), do: {:ok, _} = Erasure.shred(id, repo: repo)

  # the findings of the backup check for `id` over the live database and one copy, by the database they are about
  defp oracle(id) do
    for f <- BackupPitr.check(%Context{repo: LiveRepo, subject_id: id, pitr_repos: [CopyRepo], resources: [], vault_routed: MapSet.new(), non_pii_exempt: MapSet.new(), deps: []}), f.subject != "kms_store_backups", into: %{}, do: {f.subject, f}
  end

  describe "the destruction oracle over a copy of the database" do
    test "a copy made before the erasure still holds the person's key; one made after it does not", ctx do
      ada = person("ada")
      bob = person("bob")
      copy!(ctx)
      erase!(ada)

      # the live store says that the key is destroyed, and that is true of the live database only
      assert {:error, :shredded} = DatabaseBacked.unwrap(ada)
      assert %{"live" => %{severity: :pass}, "pitr_snapshot_1" => %{severity: :violation, detail: detail}} = oracle(ada)
      assert detail =~ "this copy still holds the subject's wrapped key"
      assert {:leaks, [_]} = Vault.scan_pitr_key_absent(ada, CopyRepo)

      copy!(ctx)
      assert %{"live" => %{severity: :pass}, "pitr_snapshot_1" => %{severity: :pass, detail: detail}} = oracle(ada)
      refute detail =~ "a restore brings back ciphertext, never the key"
      assert detail =~ "it holds no wrapped key of this person"

      # a person whose key is there is a finding in both
      assert %{"live" => %{severity: :violation}, "pitr_snapshot_1" => %{severity: :violation}} = oracle(bob)
    end

    test "a copy from before the app had the store holds no key, and one that cannot be asked proves nothing", ctx do
      ada = person("ada")
      erase!(ada)
      copy!(ctx)
      assert {:ok, false} = DatabaseBacked.key_in_copy(CopyRepo, ada)
      CopyRepo.query!("DROP TABLE kms_subject_key")
      assert {:ok, :key_absent} = Vault.scan_pitr_key_absent(ada, CopyRepo)

      CopyRepo.query!("CREATE TABLE kms_subject_key (something text)")
      assert {:error, :unavailable} = DatabaseBacked.key_in_copy(CopyRepo, ada)
      assert {:leaks, [leak]} = Vault.scan_pitr_key_absent(ada, CopyRepo)
      assert leak =~ "cannot prove the key is absent"
    end

    test "a key store that keeps no key in the database is not asked about a copy" do
      assert Kms.ask(Samen.Kms.FileBacked, :key_in_copy, [LiveRepo, "a"], :not_asked) == :not_asked
      refute Kms.ask(DatabaseBacked, :key_in_copy, [LiveRepo, "a"], :not_asked) == :not_asked
    end
  end

  describe "keys destroyed again by a command" do
    # someone this database holds a completed erasure of, whose key is present
    defp erased_with_a_key do
      id = person("eve")

      LiveRepo.query!("UPDATE pii_vault SET state = 'shredded' WHERE subject_id = $1", [id])
      other = person("other")
      erase!(other)

      LiveRepo.query!("UPDATE era_erasure_report SET era_subject_id = $1 WHERE era_subject_id = $2", [id, other])
      id
    end

    test "are all there again when the audit event cannot be written, and the message says so" do
      id = erased_with_a_key()
      person("bob")
      assert %{reshred: [^id]} = Reconcile.report(LiveRepo)

      LiveRepo.query!("ALTER TABLE aud_chain RENAME TO aud_chain_hidden")
      error = catch_error(Reconcile.reshred!(LiveRepo, 1, Reconcile.digest([id])))
      assert Exception.message(error) =~ "the keys of 1 subject(s) were not shredded, because the audit event could not be written; nothing was changed"
      assert {:ok, _} = DatabaseBacked.unwrap(id)

      LiveRepo.query!("ALTER TABLE aud_chain_hidden RENAME TO aud_chain")
      assert {:ok, %{count: 1}} = Reconcile.reshred!(LiveRepo, 1, Reconcile.digest([id]))
      assert {:error, :shredded} = DatabaseBacked.unwrap(id)
    end
  end

  # ---- a restored database -------------------------------------------------------------------------------------------------

  defp prod, do: [env_reader: fn -> :prod end]

  # the start of the app on `repo`, in production unless said otherwise: `:started`, or what it is refused with
  defp start(repo, opts \\ prod()) do
    use_managed(repo)
    Fingerprint.hold(nil)

    try do
      Kms.start_check!(opts)
      :started
    rescue
      e in Kms.StartRefused -> e.message
    end
  end

  defp url(config, db) do
    auth = if config[:password] in [nil, ""], do: config[:username], else: "#{config[:username]}:#{config[:password]}"
    "postgres://#{auth}@#{config[:hostname] || "localhost"}:#{config[:port] || 5432}/#{db}"
  end

  defp after_restore(argv, set) do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    push = fn line -> Agent.update(agent, &[line | &1]) end
    argv = argv ++ ["--count", to_string(length(set)), "--set", Reconcile.digest(set)]
    code = Reconcile.command(:after_restore, argv, %{out: push, err: push}, repo: CopyRepo, app: "acme", derive: [resources: []])
    {code, agent |> Agent.get(&Enum.reverse/1) |> Enum.join("\n")}
  end

  defp record(repo), do: repo.query!("SELECT kms_fingerprint, kms_restore FROM kms_store_state").rows

  # ada is erased after the copy was taken, which is then opened as the restored database
  defp restored(ctx) do
    ada = person("ada")
    bob = person("bob")
    assert start(LiveRepo) == :started
    copy!(ctx)
    erase!(ada)
    {ada, bob}
  end

  describe "a database restored into another one" do
    test "does not start in production until its erasures are applied again, and then it does", ctx do
      {ada, bob} = restored(ctx)
      # what the check is for: the restored database can read her again
      use_managed(CopyRepo)
      assert {:ok, _} = DatabaseBacked.unwrap(ada)

      text = start(CopyRepo)
      assert text =~ "this database is not the one on record (the id of the database)"
      assert text =~ "kms.after_restore"
      assert start(CopyRepo) == text
      # the database in use is not concerned
      assert start(LiveRepo) == :started

      use_managed(CopyRepo)
      System.put_env("SAMEN_ERASURES_DATABASE_URL", url(ctx.config, ctx.live))
      assert {1, _} = after_restore(["--from-database"], [])
      assert start(CopyRepo) == text

      assert {0, out} = after_restore(["--from-database"], [ada])
      assert out =~ "applied the erasure of 1 subject(s) again"
      assert out =~ "this database is on record as the one in use"
      assert {:error, :shredded} = DatabaseBacked.unwrap(ada)
      assert {:ok, _} = DatabaseBacked.unwrap(bob)
      assert start(CopyRepo) == :started
      assert [[_, %{"source" => "database", "reapplied" => 1}]] = record(CopyRepo)
    end

    test "starts elsewhere than in production, with the finding in the log", ctx do
      restored(ctx)
      log = capture_log(fn -> assert start(CopyRepo, env_reader: fn -> :dev end) == :started end)
      assert log =~ "this database is not the one on record"
      assert Fingerprint.read() == {:changed, ["database"]}
      refute capture_log(fn -> assert start(LiveRepo) == :started end) =~ "on record"
      assert Fingerprint.read() == :same
    end

    test "in which nothing was lost is accepted with a reason, which the audit log keeps", ctx do
      restored(ctx)
      use_managed(CopyRepo)
      assert {1, _} = after_restore(["--no-other-source"], [])
      assert start(CopyRepo) =~ "not the one on record"

      assert {0, out} = after_restore(["--no-other-source", "--reason", "the provider moved the database"], [])
      # what the framework cannot know it says
      assert out =~ "the key store was restored with the database: an erasure made after the backup is not in it and is not found"
      assert start(CopyRepo) == :started
      assert [%{event: "erasures_reapplied", detail: detail}] = Samen.Reveal.Grants.audit_for("kms:reconcile", repo: CopyRepo)
      assert detail =~ "the provider moved the database"
      assert [[_, %{"source" => "none"} = run]] = record(CopyRepo)
      refute inspect(run) =~ "provider"
    end

    test "is still refused after a run that left an erasure undone, or that could not record it", ctx do
      {ada, _bob} = restored(ctx)
      use_managed(CopyRepo)
      System.put_env("SAMEN_ERASURES_DATABASE_URL", url(ctx.config, ctx.live))

      CopyRepo.query!("CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no'; END $$")
      CopyRepo.query!("CREATE TRIGGER a_refuse BEFORE UPDATE ON kms_subject_key FOR EACH ROW EXECUTE FUNCTION refuse()")
      assert {1, out} = after_restore(["--from-database"], [ada])
      assert out =~ "not completed for 1 subject(s)"
      refute out =~ "on record as the one in use"
      assert start(CopyRepo) =~ "not the one on record"
      CopyRepo.query!("DROP TRIGGER a_refuse ON kms_subject_key")

      CopyRepo.query!("CREATE TRIGGER a_refuse BEFORE UPDATE ON kms_store_state FOR EACH ROW EXECUTE FUNCTION refuse()")
      assert {1, out} = after_restore(["--from-database"], [ada])
      assert out =~ "applied the erasure of 1 subject(s) again"
      assert out =~ "could not be recorded as the one in use; run the command again"
      assert start(CopyRepo) =~ "not the one on record"
      CopyRepo.query!("DROP TRIGGER a_refuse ON kms_store_state")

      assert {0, out} = after_restore(["--from-database"], [])
      assert out =~ "nothing to do"
      assert start(CopyRepo) == :started
    end

    test "a run that stops at its bound leaves it refused; the next one finishes", ctx do
      {ada, bob} = restored(ctx)
      erase!(bob)
      use_managed(CopyRepo)
      list = Path.join(Mix.Project.build_path(), "erasures-#{System.unique_integer([:positive])}.txt")
      on_exit(fn -> File.rm(list) end)
      assert {:ok, 2} = ErasureList.write(LiveRepo, list)

      [first, second] = Enum.sort([ada, bob])
      run = fn set, opts -> Samen.Kms.AfterRestore.reapply!(CopyRepo, {:list, list}, 1, Reconcile.digest(set), [derive: [resources: []]] ++ opts) end
      assert {:ok, %{truncated?: true, on_record: :not_yet}} = run.([first], max: 1)
      assert start(CopyRepo) =~ "not the one on record"
      assert {:ok, %{truncated?: false, on_record: :ok}} = run.([second], max: 1)
      assert start(CopyRepo) == :started
    end

    test "a key destroyed on the earlier database without a completed erasure is found there too", ctx do
      {_ada, bob} = restored(ctx)
      # an erasure that destroyed the key and was stopped before its report
      {:ok, _} = Kms.shred(bob)
      {:ok, source} = ErasureList.read_database(LiveRepo)
      assert [%{outcome: "shredded", attestation_id: "db-" <> _}] = Enum.filter(source.entries, &(&1.subject_id == bob))
      assert length(source.entries) == 2
    end
  end

  describe "what a database is recognised by" do
    test "the first start records it; a later one changes nothing on record and names what is another value" do
      assert Fingerprint.state(LiveRepo) == :not_recorded
      assert start(LiveRepo) == :started
      assert [[%{"system" => system, "timeline" => timeline, "database" => oid} = first, nil]] = record(LiveRepo)
      assert [[^system, ^oid]] = LiveRepo.query!("SELECT system_identifier::text, d.oid::text FROM pg_control_system(), pg_database d WHERE datname = current_database()").rows
      assert timeline =~ ~r/\A[0-9A-F]{8}\z/

      at = LiveRepo.query!("SELECT kms_fingerprint_at FROM kms_store_state").rows
      assert start(LiveRepo) == :started
      assert [[^first, nil]] = record(LiveRepo)
      assert LiveRepo.query!("SELECT kms_fingerprint_at FROM kms_store_state").rows == at

      # a replica that took over, a restore to a point in time: the same cluster on another timeline
      for {name, word} <- [{"timeline", "its timeline"}, {"system", "the identifier of the cluster"}] do
        LiveRepo.query!("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint || jsonb_build_object($1::text, 'another')", [name])
        assert start(LiveRepo) =~ "not the one on record (#{word})"
        assert Fingerprint.state(LiveRepo) == {:changed, [name]}
        LiveRepo.query!("UPDATE kms_store_state SET kms_fingerprint = $1", [first])
        assert start(LiveRepo) == :started
      end
    end

    test "a value the app's role may not read is said to be unavailable, never that all is well; once readable it is recorded", ctx do
      role = "samen_probe_#{System.unique_integer([:positive])}"
      sql = fn text -> LiveRepo.query!(text) end
      for text <- ["CREATE ROLE #{role}", "GRANT ALL ON ALL TABLES IN SCHEMA public TO #{role}", "REVOKE EXECUTE ON FUNCTION pg_control_system() FROM PUBLIC"], do: sql.(text)

      on_exit(fn ->
        {:ok, admin} = Postgrex.start_link(Keyword.put(ctx.config, :database, ctx.live))
        Postgrex.query!(admin, "DROP OWNED BY #{role}", [])
        Postgrex.query!(admin, "DROP ROLE #{role}", [])
        GenServer.stop(admin)
      end)

      LiveRepo.checkout(fn ->
        sql.("SET ROLE #{role}")
        log = capture_log(fn -> assert start(LiveRepo) == :started end)
        assert log =~ "restore detection is not available: the identifier of the cluster cannot be read"
        assert Fingerprint.read() == {:not_available, ["system"]}
        # what can be read is compared all the same
        sql.("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint || '{\"timeline\": \"another\"}'")
        assert start(LiveRepo) =~ "not the one on record (its timeline)"
        sql.("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint - 'timeline'")
        sql.("RESET ROLE")
      end)

      assert start(LiveRepo) == :started
      assert Fingerprint.read() == :same
      assert [[%{"system" => _, "timeline" => _, "database" => _}, nil]] = record(LiveRepo)
    end
  end

  describe "a running app" do
    test "learns within its next look that the database was replaced, says it once, and goes on" do
      assert start(LiveRepo) == :started
      assert Fingerprint.refresh() == :same
      LiveRepo.query!("UPDATE kms_store_state SET kms_fingerprint = kms_fingerprint || '{\"timeline\": \"another\"}'")

      assert capture_log(fn -> assert Fingerprint.refresh() == {:changed, ["timeline"]} end) =~ "this database is not the one on record"
      refute capture_log(fn -> assert Fingerprint.refresh() == {:changed, ["timeline"]} end) =~ "on record"
      assert {:ok, _} = DatabaseBacked.generate_subject_key("someone")

      assert capture_log(fn -> assert Fingerprint.refresh(deadline_ms: 0) == :failed end)
      stop_repo(LiveRepo)
      assert Fingerprint.refresh() == :failed
      assert Fingerprint.read() == :failed
    end

    test "looks with every pass over the database it started on, and a key store without such a record is never asked" do
      Binding.Refresher.notify(self())
      LiveRepo.query!("INSERT INTO kms_store_state (kms_fingerprint) VALUES ('{\"database\": \"another\"}')")
      Binding.Refresher.watch(LiveRepo)
      send(Binding.Refresher, :pass)
      assert_receive {:binding_refreshed, LiveRepo}, 5_000
      assert Fingerprint.read() == {:changed, ["database"]}

      Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
      assert Fingerprint.refresh() == nil
      assert Fingerprint.read() == nil
      assert Kms.ask(Samen.Kms.FileBacked, :restore_state, [], :not_asked) == :not_asked
    end
  end
end
