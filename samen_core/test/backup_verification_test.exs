defmodule Samen.Backup.VerificationTest do
  @moduledoc """
  L6 / T92 — backup VERIFICATION ("did the backup actually work?").

  Two layers:

    * PURE-LOGIC gate + fail-honest contract (always run, deterministic). These are
      the sabotage targets: neuter the verifier into claiming `:ok` on a
      corrupt/missing/unconfigured backup and the named cases below flip red.
    * A REAL `pg_dump` → `pg_restore` round-trip into a scratch database
      (done-criteria #1): a clean dump verifies `:ok`; a CORRUPTED dump and a
      MISSING dump both FAIL — the refutable control proving the check has teeth.
  """
  import Samen.VaultTokenAssert
  use ExUnit.Case, async: false

  alias Samen.Backup.Verification
  alias Samen.Backup.Restore.{NotConfigured, LocalPgDump, RestoredDatabase}

  # A stub restore target driven by an in-memory manifest, so the gate/alert logic
  # is tested without touching Postgres. `restore/2` returns a handle whose query
  # answers `manifest/2` from the configured map (keyed by the `FROM <table>` in
  # the generated SQL).
  defmodule StubRestore do
    @behaviour Samen.Backup.Restore
    @impl true
    def configured?(config), do: Map.get(config, :configured, true)

    @impl true
    def restore(%{restored: restored}, _scratch) do
      query = fn sql, _params ->
        [_, table] = Regex.run(~r/FROM (\w+) t/, sql)
        %{count: c, checksum: k} = Map.fetch!(restored, table)
        {:ok, %{rows: [[c, k]]}}
      end

      {:ok, %{query: query, cleanup: fn -> :ok end}}
    end

    def restore(%{restore_error: reason}, _scratch), do: {:error, reason}
  end

  defp expect(map), do: Map.new(map, fn {t, {c, k}} -> {t, %{count: c, checksum: k}} end)

  describe "pure gate — compare/2 fails closed" do
    test "identical manifests match" do
      m = expect(%{"a" => {3, "abc"}, "b" => {0, ""}})
      assert :ok == Verification.compare(m, m)
    end

    test "a short row count is a mismatch (a partial/corrupt restore)" do
      exp = expect(%{"a" => {3, "abc"}})
      got = expect(%{"a" => {2, "abc"}})
      assert {:mismatch, [{"a", %{expected: _, got: _}}]} = Verification.compare(exp, got)
    end

    test "a drifted checksum is a mismatch (content changed under an equal count)" do
      exp = expect(%{"a" => {3, "abc"}})
      got = expect(%{"a" => {3, "XYZ"}})
      assert {:mismatch, [{"a", _}]} = Verification.compare(exp, got)
    end

    test "a table missing from the restore is a mismatch" do
      exp = expect(%{"a" => {3, "abc"}, "b" => {1, "z"}})
      got = expect(%{"a" => {3, "abc"}})
      assert {:mismatch, [{"b", :missing_from_restore}]} = Verification.compare(exp, got)
    end
  end

  describe "verify/1 fail-honest contract" do
    test "unconfigured restore target returns {:error, :not_configured}, NEVER {:ok}" do
      assert {:error, :not_configured} =
               Verification.verify(adapter: NotConfigured, config: %{}, expected_manifest: %{})
    end

    test "a corrupt/missing artifact (restore step errors) surfaces as {:restore_failed, _}" do
      assert {:error, {:restore_failed, :artifact_gone}} =
               Verification.verify(
                 adapter: StubRestore,
                 config: %{restore_error: :artifact_gone},
                 expected_manifest: expect(%{"a" => {1, "x"}})
               )
    end

    test "a restore that does NOT match the manifest surfaces as {:verification_failed, _}" do
      assert {:error, {:verification_failed, diffs}} =
               Verification.verify(
                 adapter: StubRestore,
                 config: %{restored: %{"widget" => %{count: 2, checksum: "bad"}}},
                 expected_manifest: expect(%{"widget" => {5, "good"}})
               )

      assert [{"widget", %{expected: _, got: _}}] = diffs
    end

    test "a full matching round-trip returns {:ok, report}" do
      manifest = %{"widget" => %{count: 5, checksum: "good"}}

      assert {:ok, %{tables: 1}} =
               Verification.verify(
                 adapter: StubRestore,
                 config: %{restored: manifest},
                 expected_manifest: expect(%{"widget" => {5, "good"}})
               )
    end
  end

  describe "operator-plane alert (done-criteria #2)" do
    setup do
      ref = make_ref()

      :telemetry.attach(
        "bkp-fail-#{inspect(ref)}",
        [:samen, :backup, :verification, :failed],
        fn _event, meas, meta, pid -> send(pid, {:alert, meas, meta}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach("bkp-fail-#{inspect(ref)}") end)
      :ok
    end

    test "a failed verification raises the operator alert, token-blind (INV-2)" do
      assert {:error, {:verification_failed, _}} =
               Verification.verify(
                 adapter: StubRestore,
                 config: %{restored: %{"lead" => %{count: 0, checksum: ""}}},
                 expected_manifest: expect(%{"lead" => {9, "abc123"}})
               )

      assert_receive {:alert, %{count: 1}, meta}
      assert meta.kind == :verification_failed

      # Token-blind: the alert carries table names / counts / checksums only — no
      # vault token, no plaintext field value.
      refute_vault_token(inspect(meta))
    end

    test "an unconfigured target also raises the alert (never a silent green)" do
      assert {:error, :not_configured} =
               Verification.verify(adapter: NotConfigured, config: %{}, expected_manifest: %{})

      assert_receive {:alert, _, %{kind: :not_configured}}
    end
  end

  # --- REAL pg_dump → pg_restore round-trip (done-criteria #1) --------------------
  describe "real restore round-trip" do
    # per-lane suffix (ADR-053 P5): lanes must never share the source / scratch databases
    @src_db "samen_core_backup_src" <> System.get_env("SAMEN_TEST_DB_SUFFIX", "")
    @scratch_db "samen_core_backup_scratch" <> System.get_env("SAMEN_TEST_DB_SUFFIX", "")

    setup do
      unless LocalPgDump.configured?(%{dump_path: "x"}) do
        # pg tooling is a CLAUDE.md prerequisite; if genuinely absent, skip loudly.
        raise "pg_dump/pg_restore/createdb not available — required for L6 restore proof"
      end

      user = System.get_env("USER") || "postgres"
      dir = System.tmp_dir!()
      dump = Path.join(dir, "bkp_#{System.unique_integer([:positive])}.dump")

      # Build a real source DB with real rows.
      {drop_out, drop_code} = System.cmd("dropdb", ["--if-exists", @src_db], stderr_to_stdout: true)
      if drop_code != 0, do: raise("could not drop the source DB #{@src_db}: #{drop_out}")
      {_, 0} = System.cmd("createdb", [@src_db], stderr_to_stdout: true)

      seed = """
      CREATE TABLE bkp_widget (id int primary key, label text);
      INSERT INTO bkp_widget VALUES (1,'a'),(2,'b'),(3,'c'),(4,'d'),(5,'e');
      """

      {_, 0} = System.cmd("psql", ["-d", @src_db, "-v", "ON_ERROR_STOP=1", "-c", seed], stderr_to_stdout: true)

      # Expected manifest computed from the PRIMARY (source) — captured at backup time.
      {:ok, src} = Postgrex.start_link(hostname: "localhost", username: user, database: @src_db)
      expected = Verification.manifest(%{query: fn s, p -> q(src, s, p) end}, ["bkp_widget"])
      GenServer.stop(src)

      {_, 0} = System.cmd("pg_dump", ["-Fc", "-f", dump, @src_db], stderr_to_stdout: true)

      on_exit(fn ->
        File.rm(dump)
        for db <- [@src_db, @scratch_db] do
          {out, code} = System.cmd("dropdb", ["--if-exists", db], stderr_to_stdout: true)
          if code != 0, do: raise("could not drop #{db} in on_exit: #{out}")
        end
      end)

      %{dump: dump, expected: expected, user: user}
    end

    test "a CLEAN dump restores into a scratch DB and verifies :ok", %{dump: dump, expected: exp} do
      assert {:ok, %{tables: 1}} =
               Verification.verify(
                 adapter: LocalPgDump,
                 config: %{dump_path: dump, scratch_database: @scratch_db},
                 expected_manifest: exp
               )
    end

    test "a CORRUPTED dump FAILS verification (refutable control)", %{dump: dump, expected: exp} do
      corrupt = dump <> ".corrupt"
      File.cp!(dump, corrupt)
      # Truncate to the first 128 bytes — a torn artifact pg_restore cannot load.
      {:ok, fd} = File.open(corrupt, [:read, :write])
      data = IO.binread(fd, 128)
      File.close(fd)
      File.write!(corrupt, data)
      on_exit(fn -> File.rm(corrupt) end)

      assert {:error, reason} =
               Verification.verify(
                 adapter: LocalPgDump,
                 config: %{dump_path: corrupt, scratch_database: @scratch_db},
                 expected_manifest: exp
               )

      assert match?({:restore_failed, _}, reason) or match?({:verification_failed, _}, reason)
    end

    test "a MISSING dump artifact FAILS verification", %{expected: exp} do
      assert {:error, {:restore_failed, {:artifact_missing, _}}} =
               Verification.verify(
                 adapter: LocalPgDump,
                 config: %{dump_path: "/nonexistent/nope.dump", scratch_database: @scratch_db},
                 expected_manifest: exp
               )
    end
  end

  describe "nothing to compare" do
    test "a restore target without an expected manifest is refused before anything is restored" do
      for opts <- [[], [expected_manifest: %{}]] do
        config = %{restore_error: :was_asked_to_restore}
        assert {:error, :no_expected_manifest} = Verification.verify([adapter: StubRestore, config: config] ++ opts)
      end
    end
  end

  describe "a database that is restored already" do
    @primary_db "samen_core_backup_primary" <> System.get_env("SAMEN_TEST_DB_SUFFIX", "")
    @branch_db "samen_core_backup_branch" <> System.get_env("SAMEN_TEST_DB_SUFFIX", "")

    defmodule PrimaryRepo do
      use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
    end

    # answers `config/0` only: what the comparison with the primary reads
    defmodule HostedRepo do
      def config, do: [hostname: "ep-cool-1-pooler.eu.example.test", port: 5432, database: "app"]
    end

    setup do
      user = System.get_env("USER") || "postgres"
      host = SamenCore.TestRepo.config()[:hostname]
      seed = "CREATE TABLE b_row (id int primary key, at timestamptz); INSERT INTO b_row VALUES (1, '2026-01-02 03:04:05+00'), (2, now()); CREATE TABLE a_busy (n int)"

      for db <- [@primary_db, @branch_db] do
        {_, 0} = System.cmd("dropdb", ["--if-exists", "-h", host, db], stderr_to_stdout: true)
      end

      {_, 0} = System.cmd("createdb", ["-h", host, @primary_db], stderr_to_stdout: true)
      {_, 0} = System.cmd("psql", ["-h", host, "-d", @primary_db, "-v", "ON_ERROR_STOP=1", "-c", seed], stderr_to_stdout: true)
      # the branch is a copy at this point; its server default is another time zone than the primary's
      {_, 0} = System.cmd("createdb", ["-h", host, "-T", @primary_db, @branch_db], stderr_to_stdout: true)
      {_, 0} = System.cmd("psql", ["-h", host, "-d", @primary_db, "-c", "ALTER DATABASE #{@primary_db} SET timezone TO 'Asia/Tokyo'"], stderr_to_stdout: true)

      on_exit(fn ->
        for db <- [@primary_db, @branch_db] do
          {out, code} = System.cmd("dropdb", ["--if-exists", "--force", "-h", host, db], stderr_to_stdout: true)
          if code != 0, do: raise("could not drop #{db} in on_exit: #{out}")
        end
      end)

      start_supervised!({PrimaryRepo, hostname: host, username: user, database: @primary_db, pool_size: 1, log: false})
      config = %{url: "ecto://#{user}@#{host}/#{@branch_db}", primary: PrimaryRepo}
      Application.put_env(:samen_core, PrimaryRepo, hostname: host, database: @primary_db)
      on_exit(fn -> Application.delete_env(:samen_core, PrimaryRepo) end)
      %{config: config}
    end

    defp verify_branch(config, manifest), do: Verification.verify(adapter: RestoredDatabase, config: config, expected_manifest: manifest)

    test "the manifest of the primary covers every table, and the branch matches it", %{config: config} do
      manifest = Verification.capture(PrimaryRepo)
      assert %{"a_busy" => %{count: 0}, "b_row" => %{count: 2}} = manifest
      assert {:ok, %{tables: 2}} = verify_branch(config, manifest)
      assert ["b_row"] == PrimaryRepo |> Verification.capture(except: ["a_busy"]) |> Map.keys()
    end

    test "a row that the branch does not have is a difference, and the check writes nothing there", %{config: config} do
      PrimaryRepo.query!("INSERT INTO b_row VALUES (3, now())")
      assert {:error, {:verification_failed, [{"b_row", %{expected: %{count: 3}, got: %{count: 2}}}]}} = verify_branch(config, Verification.capture(PrimaryRepo))

      assert {:ok, %{query: query, cleanup: cleanup}} = RestoredDatabase.restore(config, %{})
      assert {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} = query.("INSERT INTO a_busy VALUES (1)", [])
      cleanup.()
    end

    test "the primary itself is refused as its own restore", %{config: config} do
      own = %{config | url: String.replace(config.url, @branch_db, @primary_db)}
      assert {:error, {:restore_failed, :same_as_primary}} = verify_branch(own, Verification.capture(PrimaryRepo))

      hosted = &RestoredDatabase.restore(%{url: "postgresql://u:secret@#{&1}/app", primary: HostedRepo}, %{})
      assert {:error, :same_as_primary} = hosted.("EP-cool-1.eu.example.test")
      assert {:error, :same_as_primary} = hosted.("ep-cool-1-pooler.eu.example.test:5432")
    end

    test "without a primary to compare with, a restored database is refused", %{config: config} do
      repo = Application.get_env(:samen_core, :repo)
      on_exit(fn -> if repo, do: Application.put_env(:samen_core, :repo, repo) end)
      Application.delete_env(:samen_core, :repo)
      assert {:error, :primary_unknown} = RestoredDatabase.restore(Map.delete(config, :primary), %{})
    end

    test "no address, a wrong one and one that nobody answers are errors without the password", %{config: config} do
      refute RestoredDatabase.configured?(%{})
      refute RestoredDatabase.configured?(%{url: ""})
      assert {:error, :not_configured} = verify_branch(%{}, %{"b_row" => %{count: 0, checksum: ""}})

      assert {:error, :invalid_url} = RestoredDatabase.restore(%{config | url: "postgresql://u:secret@host-without-database"}, %{})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, {:unreachable, DBConnection.ConnectionError}} = RestoredDatabase.restore(%{config | url: "postgresql://u:secret@127.0.0.1:1/app"}, %{})
      end)
    end
  end

  defp q(pid, sql, params) do
    case Postgrex.query(pid, sql, params) do
      {:ok, res} -> {:ok, %{rows: res.rows}}
      other -> other
    end
  end
end
