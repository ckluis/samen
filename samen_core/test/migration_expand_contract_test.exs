defmodule Samen.MigrationExpandContractTest do
  @moduledoc """
  T2.4: expand/contract migration tooling.

  Covers, with red paths + anti-tautology discrimination:

    * (a) additive expand helpers: `add_nullable_column` emits a reversible pair;
      `null: false` is rejected as non-additive.
    * (b) the DDL timeout posture: `expand_setup`/`contract_setup` emit
      `SET LOCAL lock_timeout='5s'` / `statement_timeout='15s'`; a live blocking-lock
      migration aborts on the lock_timeout instead of hanging (RED PATH + anti-tautology:
      without the posture there is no lock timeout, and the same ALTER waits on the lock).
    * (c) the carve-outs: `concurrent_index`/`chunked_backfill` REQUIRE
      `@disable_ddl_transaction true` and refuse otherwise; catalog_sync refuses
      UNDER it — proving the paired-migration composition (T1.2).
    * (d) `contract_ready?`: refuses before the bake window (RED PATH), runs after
      (anti-tautology: the same key with a long window is refused, with a short window
      is ready — the window is load-bearing, not the query).
    * the down/0 CI check catches an expand with a broken down (RED PATH via the
      `downcheck_broken` fixture) and passes the good fixture.
    * the OPT-IN `--min-expand` floor (`Mix.Tasks.Samen.Verify.Migrations.
      min_expand_violations/2`): floor declared and count 0 → violation naming
      `--min-expand`; floor declared and count meets it → no violation; no floor
      declared and count 0 → no violation (the opt-in property itself).
  """

  use ExUnit.Case, async: false

  alias SamenCore.TestRepo, as: Repo
  alias Samen.Migration.ExpandContract
  alias Samen.Migration.Meta

  @good_migrations Path.expand("fixtures/downcheck_good", __DIR__)
  @broken_migrations Path.expand("fixtures/downcheck_broken", __DIR__)
  @layered_migrations Path.expand("fixtures/downcheck_layered", __DIR__)
  @no_way_back_migrations Path.expand("fixtures/downcheck_no_way_back", __DIR__)
  @none_migrations Path.expand("fixtures/downcheck_none", __DIR__)
  @carveout_migrations Path.expand("fixtures/carveouts", __DIR__)

  # ---------------------------------------------------------------------------
  # (a) Additive expand helpers
  # ---------------------------------------------------------------------------

  describe "add_nullable_column" do
    test "rejects null: false as non-additive (contract-phase op)" do
      assert_raise ArgumentError, ~r/not additive/, fn ->
        ExpandContract.add_nullable_column(:some_table, :some_col, :text, null: false)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # (b) DDL timeout posture — emitted-SQL assertion (guards value drift)
  # ---------------------------------------------------------------------------

  describe "DDL timeout posture (emitted SQL)" do
    test "the posture emits exactly lock 5s / statement 15s (doc §runs 2b)" do
      {lock_sql, stmt_sql} = ExpandContract.__timeout_sql__()
      assert lock_sql == "SET LOCAL lock_timeout = '5s'"
      assert stmt_sql == "SET LOCAL statement_timeout = '15s'"
    end

    test "bake window conversion math is consistent" do
      {amount, unit} = Meta.bake_window()
      per = %{second: 1, minute: 60, hour: 3600, day: 86_400}
      assert Meta.bake_window_seconds() == amount * Map.fetch!(per, unit)
    end
  end

  # ---------------------------------------------------------------------------
  # (b') Raw diagnostic connections connect synchronously (flake F regression, T105)
  # ---------------------------------------------------------------------------

  describe "raw diagnostic connections are synchronously established (flake F, T105)" do
    test "start opts carry sync_connect, so the first query never races the async connect" do
      opts = raw_conn_opts()

      # Posture guard (RED-on-revert): remove `sync_connect: true` from the raw-conn opts
      # builder and this assertion is red. The class of raw-connection tests (vault/catalog/
      # prefixes/no-plaintext/agent-authoring/operator-plane migration) shared one race —
      # start_link connects asynchronously, so an immediate query could be dropped from the
      # checkout queue under suite load ("connection not available … dropped from queue").
      assert Keyword.get(opts, :sync_connect) == true,
             "raw diagnostic conns must block start_link until connected (flake F, T105)"

      # Behavioral proof (not a tautology): with sync_connect the connection is ready the
      # instant start_link returns, so a query under a HOSTILE 1ms checkout window still
      # serves. Reverting the fix (async connect) drops this checkout — the exact failure
      # observed at verify_vault_declared_parity_test:235 / this file's lock-abort test.
      {:ok, conn} = Postgrex.start_link(opts)

      try do
        assert %Postgrex.Result{rows: [[1]]} =
                 Postgrex.query!(conn, "SELECT 1", [], queue_target: 1, queue_interval: 1)
      after
        GenServer.stop(conn)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # (b) Live blocking-lock: aborts by lock_timeout instead of hanging (RED PATH + anti-tautology)
  # ---------------------------------------------------------------------------

  # Both tests hold the lock with a GATED holder: it keeps ACCESS EXCLUSIVE until the test sends
  # it `:release`, never for a fixed duration, so "the lock released early" is not a possible
  # explanation for anything below and no assertion rests on wall-clock margins.
  describe "lock_timeout live abort" do
    test "a migration-style DDL under the shipped lock_timeout aborts on the lock instead of hanging" do
      # Two real (non-sandbox) Postgrex connections against a throwaway table so a
      # held lock is truly held (the sandbox wraps everything in one rolled-back tx,
      # which would deadlock a two-connection lock scenario).
      {a, b} = start_raw_conns()

      try do
        Postgrex.query!(a, "DROP TABLE IF EXISTS lock_probe", [])
        Postgrex.query!(a, "CREATE TABLE lock_probe (id int)", [])

        holder = spawn_lock_holder(b, "lock_probe")

        # Connection A tries the same DDL WITH THE REAL POSTURE — the exact SQL the
        # expand/contract helpers emit (ExpandContract.__timeout_sql__/0), not a
        # hardcoded literal. This ties the test to the shipped value so the
        # anti-tautology probe (sabotage 635) actually breaks this test.
        {lock_sql, stmt_sql} = ExpandContract.__timeout_sql__()

        {elapsed_us, result} =
          :timer.tc(fn ->
            try do
              Postgrex.transaction(
                a,
                fn conn ->
                  Postgrex.query!(conn, lock_sql, [])
                  Postgrex.query!(conn, stmt_sql, [])
                  Postgrex.query!(conn, "ALTER TABLE lock_probe ADD COLUMN c text", [])
                end,
                timeout: 30_000
              )
            rescue
              e -> {:aborted, e}
            end
          end)

        assert match?({:aborted, _}, result),
               "expected the ALTER to abort under lock_timeout, got #{inspect(result)}"

        # The lock is held until released, so the ALTER can only end by a timeout, and
        # Postgres names which one: the lock_timeout (5s) fired, not the statement_timeout
        # (15s) and not the 30s client timeout. A disabled or larger lock_timeout fails here.
        {:aborted, err} = result
        assert Exception.message(err) =~ ~r/lock timeout/i

        # A timeout never fires early: under a 5s lock_timeout the abort takes at least that.
        # (A posture shrunk to milliseconds fails here.)
        elapsed_s = elapsed_us / 1_000_000

        assert elapsed_s >= 5.0,
               "aborted in #{Float.round(elapsed_s, 2)}s — the shipped lock_timeout is 5s"

        release_lock_holder(holder)
      after
        drop_and_stop({a, b}, "lock_probe")
      end
    end

    test "ANTI-TAUTOLOGY: WITHOUT the posture the same DDL waits on the held lock, and nothing else" do
      # The discriminating pair: the abort above must come from the posture's SET LOCAL, not
      # from the server (a server-wide lock_timeout would make it pass vacuously), and the lock
      # must be what the ALTER waits on.
      {a, b} = start_raw_conns()

      try do
        Postgrex.query!(a, "DROP TABLE IF EXISTS lock_probe2", [])
        Postgrex.query!(a, "CREATE TABLE lock_probe2 (id int)", [])

        # 1. Without the posture there is no lock timeout at all.
        assert %{rows: [["0"]]} = Postgrex.query!(a, "SHOW lock_timeout", []),
               "the server sets a lock_timeout of its own, so the abort test above proves nothing about the posture"

        %{rows: [[a_pid]]} = Postgrex.query!(a, "SELECT pg_backend_pid()", [])
        %{rows: [[b_pid]]} = Postgrex.query!(b, "SELECT pg_backend_pid()", [])
        holder = spawn_lock_holder(b, "lock_probe2")

        alter_task =
          Task.async(fn ->
            try do
              Postgrex.query!(a, "ALTER TABLE lock_probe2 ADD COLUMN c text", [], timeout: 30_000)
              :ok
            rescue
              e -> {:error, e}
            end
          end)

        # 2. The ALTER is blocked by the holder's lock — Postgres says so — and has not finished.
        assert :ok == await_blocked_by(a_pid, b_pid),
               "the un-timed ALTER was never blocked by the lock holder, so the abort test above would be vacuous"

        refute Task.yield(alter_task, 0)

        # 3. Released, the same ALTER completes: the lock was the only thing it waited on.
        release_lock_holder(holder)
        assert Task.await(alter_task, 20_000) == :ok
      after
        drop_and_stop({a, b}, "lock_probe2")
      end
    end
  end

  # ---------------------------------------------------------------------------
  # (c) Carve-out guards: concurrent_index / chunked_backfill require disabled tx
  # ---------------------------------------------------------------------------

  describe "carve-out DDL-transaction guards" do
    defmodule TxEnabledMig do
      def __migration__, do: [disable_ddl_transaction: false]
    end

    defmodule TxDisabledMig do
      def __migration__, do: [disable_ddl_transaction: true]
    end

    test "concurrent_index refuses when the DDL transaction is NOT disabled" do
      assert_raise RuntimeError, ~r/REQUIRE `@disable_ddl_transaction true`/, fn ->
        ExpandContract.concurrent_index(:t, [:c], caller: TxEnabledMig)
      end
    end

    test "concurrent_index refuses an option it does not build, by name" do
      assert_raise ArgumentError, ~r/does not build \[:using\]/, fn ->
        ExpandContract.concurrent_index(:t, [:c], caller: TxDisabledMig, using: "gin")
      end

      assert_raise ArgumentError, ~r/`where:` is empty/, fn ->
        ExpandContract.concurrent_index(:t, [:c], caller: TxDisabledMig, where: " ")
      end
    end

    test "chunked_backfill refuses when the DDL transaction is NOT disabled" do
      assert_raise RuntimeError, ~r/REQUIRE `@disable_ddl_transaction true`/, fn ->
        ExpandContract.chunked_backfill(Repo, :t, "c = 1", column: :c, caller: TxEnabledMig)
      end
    end

    test "catalog_sync REFUSES under @disable_ddl_transaction true (T1.2 composition)" do
      # The other half of the paired-migration pattern: a concurrent-index migration
      # (disabled tx) cannot carry catalog rows. This is Gate-0 fix #4, re-asserted
      # here to document the composition explicitly.
      assert_raise RuntimeError, ~r/REFUSES to run under @disable_ddl_transaction true/, fn ->
        Samen.Migration.__guard_ddl_transaction__!(TxDisabledMig)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # (d) contract_ready? — bake window gate (RED PATH + anti-tautology)
  # ---------------------------------------------------------------------------

  describe "contract_ready? bake-window gate" do
    setup do
      Samen.TestSandbox.shared!(Repo)
      :ok
    end

    test "refuses when no expand row exists (fail-closed)" do
      key = "ck-none-#{System.unique_integer([:positive])}"
      assert {:not_ready, {:no_expand_row, ^key}} = ExpandContract.contract_ready?(Repo, key)
    end

    test "RED PATH: refuses immediately after expand (window not elapsed)" do
      key = seed_expand()
      # 1-day window (default): a just-written expand row cannot be ready.
      assert {:not_ready, {:baking, elapsed, window}} =
               ExpandContract.contract_ready?(Repo, key, bake_window: {1, :day})

      assert elapsed >= 0
      assert window == 86_400
    end

    test "ready once the window has elapsed" do
      key = seed_expand()
      # Backdate the expand row 10 seconds, use a 5s window → ready.
      backdate_expand(key, 10)
      assert {:ready, elapsed} = ExpandContract.contract_ready?(Repo, key, bake_window: {5, :second})
      assert elapsed >= 5
    end

    test "ANTI-TAUTOLOGY: the SAME baked row is refused under a longer window, ready under a shorter one" do
      # Discriminating pair on the SAME row and SAME query — only the WINDOW differs.
      # If the gate were vacuous (always ready), the long-window refusal would not
      # happen. If it always refused, the short-window ready would not happen.
      key = seed_expand()
      backdate_expand(key, 30)

      assert {:ready, _} = ExpandContract.contract_ready?(Repo, key, bake_window: {10, :second})

      assert {:not_ready, {:baking, _, _}} =
               ExpandContract.contract_ready?(Repo, key, bake_window: {1, :hour})
    end
  end

  # ---------------------------------------------------------------------------
  # down/0 CI check (RED PATH: broken-down expand fixture)
  # ---------------------------------------------------------------------------

  describe "down/0 CI check (Samen.Migration.DownCheck)" do
    test "GREEN: exercises a well-formed expand's down/0 in a scratch DB" do
      {repo, config} = start_scratch_repo("dcgood")

      try do
        assert {:ok, checked} = Samen.Migration.DownCheck.run(repo, @good_migrations, log: false)
        # The expand migration (v20260102000000) was exercised; the un-phased base was not.
        assert 20_260_102_000_000 in checked
        refute 20_260_101_000_000 in checked
      after
        stop_scratch_repo(repo, config)
      end
    end

    test "RED PATH: flags an expand whose down/0 is broken/irreversible" do
      {repo, config} = start_scratch_repo("dcbroken")

      try do
        assert {:error, violations} =
                 Samen.Migration.DownCheck.run(repo, @broken_migrations, log: false)

        assert Enum.any?(violations, &(&1 =~ ~r/down\/0 FAILED|not a clean round trip/))
        assert Enum.any?(violations, &(&1 =~ "expand_broken_down"))
      after
        stop_scratch_repo(repo, config)
      end
    end

    test "expand discovery reads the declared phase from source; skips un-phased" do
      good = Samen.Migration.DownCheck.expand_migrations(@good_migrations)
      assert length(good) == 1
      assert hd(good).phase == :expand
      assert hd(good).name =~ "expand_add_color"

      # The base (un-phased) migration is not discovered as an expand.
      base_file =
        Path.join(@good_migrations, "20260101000000_create_base.exs")

      assert Samen.Migration.DownCheck.phase_of_file(base_file) == nil
    end

    test "a contract without a way back: the expands before it are exercised at the schema of their own day, those after it as ever" do
      {repo, config} = start_scratch_repo("dcnoback")

      try do
        assert {:ok, [20_260_102_000_000, 20_260_104_000_000]} = Samen.Migration.DownCheck.run(repo, @no_way_back_migrations, log: false)
        # it leaves the whole stack applied
        assert Ecto.Migrator.migrated_versions(repo) |> Enum.sort() == [20_260_101_000_000, 20_260_102_000_000, 20_260_103_000_000, 20_260_104_000_000]
      after
        stop_scratch_repo(repo, config)
      end
    end

    test "RED PATH: an expand from before such a contract whose down/0 is broken is flagged, and so is one from after it" do
      for {file, name} <- [{"20260102000000_expand_add_color.exs", "dcn_color"}, {"20260104000000_expand_add_size.exs", "dcn_size"}] do
        {repo, config} = start_scratch_repo("dcnoback")
        dir = Path.join(System.tmp_dir!(), "downcheck_#{System.unique_integer([:positive])}")
        File.cp_r!(@no_way_back_migrations, dir)
        path = Path.join(dir, file)
        File.write!(path, String.replace(File.read!(path), "remove(:#{name})", "remove(:dcn_other)"))

        try do
          assert {:error, [violation]} = Samen.Migration.DownCheck.run(repo, dir, log: false)
          assert violation =~ file
          assert violation =~ "down/0 FAILED"
        after
          stop_scratch_repo(repo, config)
          File.rm_rf!(dir)
        end
      end
    end

    # REGRESSION (T3.1): a NON-expand migration layered on TOP of an expand (a
    # scope-mount migration with a later version, as AddIdentityScope did to the demo's
    # expand) must not defeat the down-check. The old `:down, step: 1` peeled the newer
    # non-expand migration; the `:down, to: version - 1` fix rolls down THROUGH the
    # expand regardless. This fixture reproduces the exact scenario that broke demo/ci.sh.
    test "GREEN: exercises an expand's down/0 with a NON-expand migration layered on top" do
      {repo, config} = start_scratch_repo("dclayered")

      try do
        assert {:ok, checked} =
                 Samen.Migration.DownCheck.run(repo, @layered_migrations, log: false)

        # Only the expand (v…0102…) is exercised; the base and the layered-on-top
        # widget2 migration are un-phased and are NOT reported as checked expands.
        assert 20_260_102_000_000 in checked
        refute 20_260_101_000_000 in checked
        refute 20_260_103_000_000 in checked
      after
        stop_scratch_repo(repo, config)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # `--min-expand` floor (OPT-IN, per-gate) — pure, source-level, no scratch DB
  # ---------------------------------------------------------------------------

  describe "--min-expand floor (Mix.Tasks.Samen.Verify.Migrations.min_expand_violations/2)" do
    test "RED PATH: floor declared and discovered count is 0 -> violation naming --min-expand" do
      violations =
        Mix.Tasks.Samen.Verify.Migrations.min_expand_violations(@none_migrations, min_expand: 1)

      assert [violation] = violations
      assert violation =~ "--min-expand"
      assert violation =~ "observed 0"
      assert violation =~ "floor 1"
    end

    test "GREEN: floor declared and discovered count meets it -> no violation" do
      assert Mix.Tasks.Samen.Verify.Migrations.min_expand_violations(@good_migrations,
               min_expand: 1
             ) == []
    end

    test "GREEN (opt-in property): no floor declared and count is 0 -> no violation" do
      # This is the assertion an over-eager repo-wide fix breaks: absent the flag,
      # a zero-expand app must stay green — today's behaviour, byte-for-byte.
      assert Mix.Tasks.Samen.Verify.Migrations.min_expand_violations(@none_migrations, []) == []
    end
  end

  # ---------------------------------------------------------------------------
  # set_not_null/4 — CHECK NOT VALID -> VALIDATE -> SET NOT NULL -> drop the check
  # ---------------------------------------------------------------------------

  describe "set_not_null/4 and drop_not_null/4" do
    defmodule NnMig do
      def __migration__, do: [disable_ddl_transaction: true]
    end

    setup do
      Samen.TestSandbox.shared!(Repo)
      Repo.query!("CREATE TABLE nn_t (id serial PRIMARY KEY, a text, b text)")
      :ok
    end

    defp nullable?(column),
      do: Repo.query!("SELECT is_nullable FROM information_schema.columns WHERE table_name = 'nn_t' AND column_name = $1", [column]).rows == [["YES"]]

    defp check_constraints,
      do: Repo.query!("SELECT conname FROM pg_constraint WHERE conrelid = 'nn_t'::regclass AND contype = 'c'").rows

    test "refuses when the DDL transaction is NOT disabled (the check's ACCESS EXCLUSIVE would span the scan)" do
      assert_raise RuntimeError, ~r/REQUIRE `@disable_ddl_transaction true`/, fn ->
        ExpandContract.set_not_null(Repo, :nn_t, :a, caller: TxEnabledMigForNn)
      end
    end

    test "a column with no NULLs becomes NOT NULL and leaves no check constraint behind" do
      Repo.query!("INSERT INTO nn_t (a, b) VALUES ('x', 'y'), ('z', 'w')")
      assert nullable?("a")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      refute nullable?("a")
      assert nullable?("b")
      assert check_constraints() == []
      assert {:error, %Postgrex.Error{}} = Repo.query("INSERT INTO nn_t (a) VALUES (NULL)")
    end

    test "a backfill expression fills the NULLs it can answer for, in batches" do
      Repo.query!("INSERT INTO nn_t (a, b) SELECT NULL, 'from-b-' || g FROM generate_series(1, 25) g")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "b", chunk_size: 10)
      refute nullable?("a")
      assert Repo.query!("SELECT count(*) FROM nn_t WHERE a = b").rows == [[25]]
    end

    test "RED PATH: a NULL the backfill cannot answer for STOPS the migration, naming the count, and leaves the column's definition untouched (the answerable rows stay backfilled)" do
      Repo.query!("INSERT INTO nn_t (a, b) VALUES (NULL, 'has-b'), (NULL, NULL), (NULL, NULL), ('keep', 'k')")

      error =
        assert_raise RuntimeError, ~r/nn_t\.a still has 2 NULL row\(s\) and no correct value/, fn ->
          ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "b", chunk_size: 1)
        end

      # what the message says is what happened: the definition is untouched AND the backfill is reported as committed
      assert error.message =~ "definition was NOT altered"
      assert error.message =~ "temporary check constraint was dropped again"
      assert error.message =~ "HAVE been filled and stay filled"
      assert error.message =~ ~s(SELECT * FROM "nn_t" WHERE "a" IS NULL)
      refute error.message =~ "changes nothing"
      assert nullable?("a")
      # and nothing is left behind: the temporary check is gone
      assert check_constraints() == []
      # the row the expression could answer for WAS filled (committed), the unanswerable ones were not invented
      assert Repo.query!("SELECT count(*) FROM nn_t WHERE a IS NULL").rows == [[2]]
      assert Repo.query!("SELECT a FROM nn_t WHERE b = 'has-b'").rows == [["has-b"]]
    end

    test "the check goes on FIRST: a NULL written DURING the backfill is refused by the database, not counted-then-missed" do
      Repo.query!("CREATE TABLE nn_log (outcome text)")

      # a backfill expression that tries to slip a NULL row in while the backfill runs (the window between the count and
      # the constraint that the old order left open); `RETURN v` leaves the expression otherwise equal to `b`
      Repo.query!("""
      CREATE FUNCTION nn_slip(v text) RETURNS text LANGUAGE plpgsql AS $$
      BEGIN
        BEGIN
          INSERT INTO nn_t (a, b) VALUES (NULL, 'slipped-in');
          INSERT INTO nn_log VALUES ('accepted');
        EXCEPTION WHEN check_violation THEN
          INSERT INTO nn_log VALUES ('refused');
        END;
        RETURN v;
      END $$
      """)

      Repo.query!("INSERT INTO nn_t (a, b) VALUES (NULL, 'has-b')")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "nn_slip(b)", chunk_size: 10)

      outcomes = Repo.query!("SELECT DISTINCT outcome FROM nn_log").rows
      assert outcomes == [["refused"]], "the NULL insert during the backfill must be refused, got #{inspect(outcomes)}"
      assert Repo.query!("SELECT count(*) FROM nn_t WHERE b = 'slipped-in'").rows == [[0]]
      refute nullable?("a")
      assert check_constraints() == []
    end

    test "CONTROL: without the check a NULL written during the same backfill IS accepted (so the refusal above is the check's)" do
      Repo.query!("CREATE TABLE nn_log (outcome text)")

      Repo.query!("""
      CREATE FUNCTION nn_slip(v text) RETURNS text LANGUAGE plpgsql AS $$
      BEGIN
        BEGIN
          INSERT INTO nn_t (a, b) VALUES (NULL, 'slipped-in');
          INSERT INTO nn_log VALUES ('accepted');
        EXCEPTION WHEN check_violation THEN
          INSERT INTO nn_log VALUES ('refused');
        END;
        RETURN v;
      END $$
      """)

      Repo.query!("INSERT INTO nn_t (a, b) VALUES (NULL, 'has-b')")
      Repo.query!("UPDATE nn_t SET a = nn_slip(b) WHERE a IS NULL")
      assert Repo.query!("SELECT DISTINCT outcome FROM nn_log").rows == [["accepted"]]
    end

    test "a NULL the backfill cannot answer for raises even when other rows were backfilled first, and a re-run after the data fix completes" do
      Repo.query!("INSERT INTO nn_t (a, b) VALUES (NULL, 'has-b'), (NULL, NULL)")
      assert_raise RuntimeError, ~r/still has 1 NULL row/, fn -> ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "b") end
      assert check_constraints() == []

      Repo.query!("UPDATE nn_t SET b = 'fixed' WHERE b IS NULL")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "b")
      refute nullable?("a")
      assert check_constraints() == []
    end

    test "a re-run after EACH interruption point completes and leaves no constraint behind" do
      # (i) interrupted after step 1: the NOT VALID check is on, nothing else happened
      Repo.query!("INSERT INTO nn_t (a, b) VALUES ('x', 'y')")
      Repo.query!("ALTER TABLE nn_t ADD CONSTRAINT nn_t_a_nn_chk CHECK (a IS NOT NULL) NOT VALID")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      refute nullable?("a")
      assert check_constraints() == []
      Repo.query!("ALTER TABLE nn_t ALTER COLUMN a DROP NOT NULL")

      # (ii) interrupted mid-backfill: some rows filled, the NOT VALID check on, NULLs remain that the expression can answer for
      Repo.query!("DELETE FROM nn_t")
      Repo.query!("INSERT INTO nn_t (a, b) SELECT CASE WHEN g <= 5 THEN 'done' END, 'from-b-' || g FROM generate_series(1, 12) g")
      Repo.query!("ALTER TABLE nn_t ADD CONSTRAINT nn_t_a_nn_chk CHECK (a IS NOT NULL) NOT VALID")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, backfill: "b", chunk_size: 3)
      refute nullable?("a")
      assert check_constraints() == []
      Repo.query!("ALTER TABLE nn_t ALTER COLUMN a DROP NOT NULL")

      # (iii) interrupted after VALIDATE (a VALID check on a still-nullable column)
      Repo.query!("ALTER TABLE nn_t ADD CONSTRAINT nn_t_a_nn_chk CHECK (a IS NOT NULL) NOT VALID")
      Repo.query!("ALTER TABLE nn_t VALIDATE CONSTRAINT nn_t_a_nn_chk")
      assert nullable?("a")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      refute nullable?("a")
      assert check_constraints() == []
    end

    test "chunk_size and lock_timeout are validated before anything is touched" do
      for bad <- [0, -1, "5", nil] do
        assert_raise ArgumentError, ~r/:chunk_size must be a positive integer/, fn ->
          ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, chunk_size: bad)
        end
      end

      assert_raise ArgumentError, ~r/:lock_timeout must look like/, fn ->
        ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig, lock_timeout: "5s'; DROP TABLE nn_t; --")
      end

      assert check_constraints() == []
    end

    test "a leftover check from an interrupted run is replaced, and an already NOT NULL column passes through" do
      Repo.query!("INSERT INTO nn_t (a) VALUES ('x')")
      Repo.query!("ALTER TABLE nn_t ADD CONSTRAINT nn_t_a_nn_chk CHECK (a IS NOT NULL) NOT VALID")
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      assert check_constraints() == []
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      refute nullable?("a")
    end

    test "drop_not_null/4 is the reverse" do
      assert :ok = ExpandContract.set_not_null(Repo, :nn_t, :a, caller: NnMig)
      refute nullable?("a")
      assert :ok = ExpandContract.drop_not_null(Repo, :nn_t, :a, caller: NnMig)
      assert nullable?("a")
    end
  end

  # The ACCESS EXCLUSIVE statements of set_not_null/4 run under lock_timeout. LIVE: a held lock on a committed table (a
  # second, real connection; the sandbox would deadlock a two-connection scenario), released by the test, never by time.
  describe "set_not_null/4 lock_timeout (live)" do
    defmodule NnLiveMig do
      def __migration__, do: [disable_ddl_transaction: true]
    end

    test "a blocked lock aborts the step, says what it left (nothing), and a re-run after the lock is released completes" do
      Samen.TestSandbox.auto!(Repo)
      {a, b} = start_raw_conns()

      try do
        Postgrex.query!(a, "DROP TABLE IF EXISTS nn_live", [])
        Postgrex.query!(a, "CREATE TABLE nn_live (id serial PRIMARY KEY, a text)", [])
        # with row-level security on, the user of the tests is another one than the one of this connection
        [[tests]] = Repo.query!("SELECT current_user::text").rows
        Postgrex.query!(a, ~s(ALTER TABLE nn_live OWNER TO "#{tests}"), [])
        Postgrex.query!(a, "INSERT INTO nn_live (a) VALUES ('x')", [])

        holder = spawn_lock_holder(b, "nn_live")

        error =
          assert_raise RuntimeError, ~r/could not get the lock on nn_live within the lock timeout/, fn ->
            ExpandContract.set_not_null(Repo, :nn_live, :a, caller: NnLiveMig, lock_timeout: "300ms")
          end

        assert error.message =~ "nothing was changed"
        assert error.message =~ "Run the migration again"

        release_lock_holder(holder)

        # the timed-out step rolled back as a whole: no constraint, column still nullable
        assert Postgrex.query!(a, "SELECT conname FROM pg_constraint WHERE conrelid = 'nn_live'::regclass AND contype = 'c'", []).rows == []
        assert Postgrex.query!(a, "SELECT is_nullable FROM information_schema.columns WHERE table_name = 'nn_live' AND column_name = 'a'", []).rows == [["YES"]]

        # CONTROL: the very same call with the lock free completes, so the abort above was the held lock and nothing else
        assert :ok = ExpandContract.set_not_null(Repo, :nn_live, :a, caller: NnLiveMig, lock_timeout: "300ms")
        assert Postgrex.query!(a, "SELECT is_nullable FROM information_schema.columns WHERE table_name = 'nn_live' AND column_name = 'a'", []).rows == [["NO"]]
        assert Postgrex.query!(a, "SELECT conname FROM pg_constraint WHERE conrelid = 'nn_live'::regclass AND contype = 'c'", []).rows == []
      after
        drop_and_stop({a, b}, "nn_live")
      end
    end
  end

  defmodule TxEnabledMigForNn do
    def __migration__, do: [disable_ddl_transaction: false]
  end

  # ---------------------------------------------------------------------------
  # (c) Carve-outs run live: CONCURRENTLY build survives + chunked backfill fills
  # ---------------------------------------------------------------------------

  describe "carve-outs run outside the DDL transaction (live)" do
    @tag timeout: 120_000
    test "concurrent_index builds and chunked_backfill fills every row" do
      {repo, config} = start_scratch_repo("carveout")

      try do
        # `ignore_module_conflict` because the migrator recompiles fixtures per run.
        prev = Code.get_compiler_option(:ignore_module_conflict)
        Code.put_compiler_option(:ignore_module_conflict, true)

        try do
          # `migration_lock: false`: the Postgres advisory migration lock holds a
          # connection open for the whole run; a CREATE INDEX CONCURRENTLY build (its
          # own connection, outside any tx) can contend with it on a small scratch
          # pool and hang. Disabling the lock is safe here — a single test process is
          # the only migrator.
          Ecto.Migrator.run(repo, @carveout_migrations, :up,
            all: true,
            log: false,
            migration_lock: false
          )
        after
          Code.put_compiler_option(:ignore_module_conflict, prev || false)
        end

        # `where:` builds the partial index it asks for; the other one is whole.
        predicate = fn name ->
          repo.query!("SELECT pg_get_expr(i.indpred, i.indrelid) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = $1", [name]).rows
        end

        assert predicate.("cov_widget_part_cidx") == [["(cov_name IS NOT NULL)"]]
        assert predicate.("cov_widget_name_cidx") == [[nil]]

        # The CONCURRENTLY index survived the build (it exists).
        %{rows: idx_rows} =
          repo.query!(
            "SELECT indexname FROM pg_indexes WHERE tablename = 'cov_widget' " <>
              "AND indexname = 'cov_widget_name_cidx'",
            []
          )

        assert idx_rows == [["cov_widget_name_cidx"]]

        # The chunked backfill (chunk_size 10 over 25 rows → 3 chunks) filled every row.
        %{rows: [[unfilled]]} =
          repo.query!("SELECT count(*) FROM cov_widget WHERE cov_backfilled IS NULL", [])

        assert unfilled == 0

        %{rows: [[matched]]} =
          repo.query!("SELECT count(*) FROM cov_widget WHERE cov_backfilled = cov_name", [])

        assert matched == 25
      after
        stop_scratch_repo(repo, config)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp seed_expand do
    key = "ck-#{System.unique_integer([:positive])}"

    Repo.query!(
      "INSERT INTO #{Meta.table()} (smm_change_key, smm_phase, smm_expanded_at, smm_migration) " <>
        "VALUES ($1, 'expand', now(), 'TestExpand')",
      [key]
    )

    key
  end

  defp backdate_expand(key, seconds) do
    Repo.query!(
      "UPDATE #{Meta.table()} SET smm_expanded_at = now() - ($2 || ' seconds')::interval " <>
        "WHERE smm_change_key = $1",
      [key, to_string(seconds)]
    )
  end

  # --- raw (non-sandbox) Postgrex connections for the live-lock test ---

  # Raw (non-sandbox) Postgrex connection opts. `sync_connect: true` blocks start_link
  # until the socket is established so the first query never races the async connect under
  # accumulated suite load (flake F, T105) — the sanctioned structural fix, not a margin.
  defp raw_conn_opts do
    base = Repo.config()

    [
      hostname: Keyword.get(base, :hostname, "localhost"),
      username: Keyword.get(base, :username),
      password: Keyword.get(base, :password, ""),
      database: Keyword.fetch!(base, :database),
      pool_size: 1,
      sync_connect: true
    ]
  end

  defp start_raw_conns do
    {:ok, a} = Postgrex.start_link(raw_conn_opts())
    {:ok, b} = Postgrex.start_link(raw_conn_opts())
    {a, b}
  end

  # B first: closing it ends a lock holder's transaction (a failed test never released it),
  # so the DROP on A cannot queue behind the lock.
  defp drop_and_stop({a, b}, table) do
    GenServer.stop(b)
    safe_query(a, "DROP TABLE IF EXISTS #{table}")
    GenServer.stop(a)
  end

  # Takes ACCESS EXCLUSIVE on `table` over `conn` and holds it until `release_lock_holder/1`
  # (or the test process exits); returns once the lock is actually held.
  defp spawn_lock_holder(conn, table) do
    parent = self()

    holder =
      spawn(fn ->
        ref = Process.monitor(parent)

        Postgrex.transaction(
          conn,
          fn c ->
            Postgrex.query!(c, "LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE", [])
            send(parent, {:locked, self()})

            receive do
              {:release, from} -> send(from, {:released, self()})
              {:DOWN, ^ref, :process, _pid, _reason} -> :ok
            end
          end,
          timeout: :infinity
        )
      end)

    receive do
      {:locked, ^holder} -> holder
    after
      5_000 -> raise "lock holder failed to acquire lock in 5s"
    end
  end

  defp release_lock_holder(holder) do
    send(holder, {:release, self()})

    receive do
      {:released, ^holder} -> :ok
    after
      5_000 -> raise "lock holder did not release"
    end
  end

  # Waits until Postgres reports backend `blocked` as blocked by backend `blocker`
  # (`pg_blocking_pids/1`), polling a fresh connection; `:timeout` after 10s.
  defp await_blocked_by(blocked, blocker) do
    {:ok, c} = Postgrex.start_link(raw_conn_opts())

    try do
      deadline = System.monotonic_time(:millisecond) + 10_000
      do_await_blocked_by(c, blocked, blocker, deadline)
    after
      GenServer.stop(c)
    end
  end

  defp do_await_blocked_by(c, blocked, blocker, deadline) do
    %{rows: [[blockers]]} = Postgrex.query!(c, "SELECT pg_blocking_pids($1)", [blocked])

    cond do
      blocker in blockers -> :ok
      System.monotonic_time(:millisecond) >= deadline -> :timeout
      true -> do_await_blocked_by(c, blocked, blocker, deadline)
    end
  end

  defp safe_query(conn, sql) do
    try do
      Postgrex.query!(conn, sql, [])
    rescue
      _ -> :ok
    end
  end

  # --- scratch Ecto repo for the DownCheck tests ---

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  defp start_scratch_repo(suffix) do
    base = Repo.config()
    db = "#{Keyword.fetch!(base, :database)}_scratch_#{suffix}_#{:rand.uniform(1_000_000)}"

    config =
      base
      |> Keyword.delete(:pool)
      # A larger pool: the migrator holds an advisory-lock connection AND a
      # CONCURRENTLY build needs its own connection outside that transaction.
      |> Keyword.put(:pool_size, 5)
      |> Keyword.put(:database, db)

    :ok = Samen.TestDb.reset!(config)

    {:ok, _} = ScratchRepo.start_link(config)
    {ScratchRepo, config}
  end

  defp stop_scratch_repo(repo, config) do
    Supervisor.stop(repo)
    Samen.TestDb.drop!(config)
  end
end
