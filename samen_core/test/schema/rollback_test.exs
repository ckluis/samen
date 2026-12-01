defmodule Samen.Schema.RollbackTest do
  @moduledoc """
  Rolling the kernel delegate back (ADR-055 §5): the version table records, per table group, whether the component
  CREATED it or ADOPTED it.

    * adopted groups are never dropped: the host's tables and rows survive, and the host's own older `down` still works;
    * created groups on empty tables are dropped;
    * a created group that holds rows is refused unless `SAMEN_SCHEMA_ALLOW_DATA_LOSS=1` is set when the migration RUNS
      (consent is never in the migration file; the delegates here pass no option);
    * a non-empty `aud_chain` is never dropped, with or without that variable.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, V01}
  alias Samen.SchemaScratch, as: Scratch

  @v1 20_300_401_000_000
  @v2 20_300_402_000_000
  @consent "SAMEN_SCHEMA_ALLOW_DATA_LOSS"

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule FileConsent do
    use Ecto.Migration
    def up, do: :ok
    def down, do: Samen.Schema.down(__MODULE__, version: 0, allow_data_loss: true, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  setup_all do
    Scratch.start_all!("rollback")
    :ok
  end

  setup do
    previous = System.get_env(@consent)
    System.delete_env(@consent)

    on_exit(fn ->
      if previous, do: System.put_env(@consent, previous), else: System.delete_env(@consent)
    end)

    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp tables, do: Introspect.table_names(repo())
  defp up, do: Scratch.migrate(repo(), [{@v1, Delegate}])
  defp down, do: Scratch.migrate(repo(), [{@v1, Delegate}], :down)

  defp suspension_row,
    do:
      q(
        "INSERT INTO osp_operator_suspension (osp_operator_id, osp_reason, osp_suspended_at, osp_inserted_at, osp_updated_at) VALUES ('op-1', 'r', now(), now(), now())"
      )

  defp chain_row,
    do:
      q("""
      INSERT INTO aud_chain (ach_org_id, ach_seq, ach_prior_hash, ach_hash, ach_event_type, ach_occurred_at, ach_ciphertext_sha256)
      VALUES ('org-1', 1, 'p', 'h', 'x', now(), 's')
      """)

  describe "a database the host's own migrations built (every group adopted)" do
    setup do
      Scratch.reset!(catalog?: false)
      Scratch.migrate_host!()
      q("DROP TABLE aqb_query_ledger")
      :ok
    end

    test "rollback leaves every host table and row in place, drops only the version table, and the host's own down still works" do
      suspension_row()
      host_tables = Enum.filter(V01.tables(), &MapSet.member?(tables(), &1))
      up()
      assert [["adopted"]] = q("SELECT DISTINCT value FROM samen_schema_version, jsonb_each_text(sch_groups) WHERE value = 'adopted'")
      assert [["created"]] = q("SELECT value FROM samen_schema_version, jsonb_each_text(sch_groups) WHERE key = 'query_ledger'")

      host_tables = host_tables -- ["samen_schema_version", "aqb_query_ledger"]
      before = Scratch.everything() |> Map.take(host_tables)
      down()

      assert Enum.all?(host_tables, &MapSet.member?(tables(), &1))
      assert Map.take(Scratch.everything(), host_tables) == before
      assert [["op-1"]] = q("SELECT osp_operator_id FROM osp_operator_suspension")
      refute MapSet.member?(tables(), "samen_schema_version")
      # the group the component CREATED (the ledger was absent) is gone
      refute MapSet.member?(tables(), "aqb_query_ledger")

      # the host's own older migrations roll back by themselves: their `down` still finds its tables
      Scratch.migrate(repo(), [{20_260_722_100_000, SamenCore.TestRepo.Migrations.WebhookEvent}], :down)
      Scratch.migrate(repo(), [{20_260_707_020_000, SamenCore.TestRepo.Migrations.AudChain}], :down)
      refute MapSet.member?(tables(), "whk_event")
      refute MapSet.member?(tables(), "aud_chain")
    end

    test "an adopted aud_chain with history is never dropped, even with consent" do
      chain_row()
      up()
      System.put_env(@consent, "1")
      down()
      assert [[1]] = q("SELECT count(*) FROM aud_chain")
    end
  end

  describe "a database with none of the kernel tables (every group created)" do
    setup do
      Scratch.reset!()
      :ok
    end

    test "rolling the delegate back removes this component's row and leaves the version table while another component has one" do
      up()
      q("INSERT INTO samen_schema_version (sch_component, sch_version, sch_release) VALUES ('other', 3, '9.9.9')")

      down()

      assert MapSet.member?(tables(), "samen_schema_version")
      assert [["other", 3]] = q("SELECT sch_component, sch_version FROM samen_schema_version")
      refute Enum.any?(V01.tables() -- ["samen_schema_version"], &MapSet.member?(tables(), &1))
    end

    test "rollback on empty tables drops them all, and the version table" do
      up()
      assert Enum.all?(V01.tables(), &MapSet.member?(tables(), &1))
      assert [["created"]] = q("SELECT DISTINCT value FROM samen_schema_version, jsonb_each_text(sch_groups)")

      down()
      refute Enum.any?(V01.tables(), &MapSet.member?(tables(), &1))
      assert [[0]] = q("SELECT count(*) FROM tam_table WHERE tam_table_name = 'aud_chain'")
    end

    test "a created table holding rows is refused without the environment variable, and nothing changes" do
      up()
      suspension_row()
      before = Scratch.everything()

      error = assert_raise Samen.Schema.RollbackRefused, fn -> down() end
      assert error.message =~ "osp_operator_suspension"
      assert error.message =~ @consent
      assert Scratch.everything() == before
      assert [[1]] = q("SELECT sch_version FROM samen_schema_version")

      # POSITIVE CONTROL: the same rollback with the variable set at run time proceeds
      System.put_env(@consent, "1")
      down()
      refute MapSet.member?(tables(), "osp_operator_suspension")
    end

    test "consent written in the migration file is not consent" do
      up()
      suspension_row()
      Scratch.migrate(repo(), [{@v2, FileConsent}])

      assert_raise ArgumentError, ~r/#{@consent}/, fn -> Scratch.migrate(repo(), [{@v2, FileConsent}], :down) end
      assert MapSet.member?(tables(), "osp_operator_suspension")
    end

    test "a created aud_chain holding rows is refused even with the environment variable, naming the restore" do
      up()
      chain_row()
      System.put_env(@consent, "1")

      error = assert_raise Samen.Schema.RollbackRefused, fn -> down() end
      assert error.message =~ "aud_chain"
      assert error.message =~ "restore"
      assert [[1]] = q("SELECT count(*) FROM aud_chain")
      assert [[1]] = q("SELECT sch_version FROM samen_schema_version")
    end

    test "a consented drop of tables that held rows says which tables it removed" do
      up()
      suspension_row()
      System.put_env(@consent, "1")

      log = ExUnit.CaptureLog.capture_log([level: :warning], fn -> down() end)

      assert log =~ "[warning]"
      assert log =~ "osp_operator_suspension"
      refute MapSet.member?(tables(), "osp_operator_suspension")
    end

    test "the emptiness check holds an exclusive lock on each table it inspects, so a row cannot arrive between the check and the drop" do
      up()
      groups = [suspension: ["osp_operator_suspension"]]

      assert {:ok, modes} =
               repo().transaction(fn ->
                 Samen.Schema.Rollback.created!(created_ctx(), groups)

                 q("SELECT mode FROM pg_locks WHERE relation = 'osp_operator_suspension'::regclass AND pid = pg_backend_pid() AND granted")
                 |> Enum.map(&hd/1)
               end)

      assert "AccessExclusiveLock" in modes
    end

    test "rows that row-level security hides from the rolling-back role are not read as an empty table" do
      up()
      suspension_row()
      role = "rollback_rls_#{:rand.uniform(1_000_000)}"
      q("CREATE ROLE #{role} NOLOGIN")
      q("GRANT USAGE ON SCHEMA public TO #{role}")
      on_exit(fn -> repo().query!("DROP OWNED BY #{role}") && repo().query!("DROP ROLE IF EXISTS #{role}") end)
      q("ALTER TABLE osp_operator_suspension OWNER TO #{role}")
      q("ALTER TABLE osp_operator_suspension ENABLE ROW LEVEL SECURITY")
      q("ALTER TABLE osp_operator_suspension FORCE ROW LEVEL SECURITY")
      q("CREATE POLICY hide_everything ON osp_operator_suspension USING (false)")

      # POSITIVE CONTROL: as this role the policy hides the row, which is the blind spot
      assert {:ok, [[false]]} =
               repo().transaction(fn ->
                 q("SET LOCAL ROLE #{role}")
                 q("SELECT EXISTS (SELECT 1 FROM osp_operator_suspension)")
               end)

      # the check refuses to answer rather than reporting the table empty
      assert_raise Postgrex.Error, ~r/row-level security/, fn ->
        repo().transaction(fn ->
          q("SET LOCAL ROLE #{role}")
          Samen.Schema.Rollback.created!(created_ctx(), suspension: ["osp_operator_suspension"])
        end)
      end
    end
  end

  defp created_ctx do
    %Samen.Schema.Ctx{
      repo: repo(),
      caller: __MODULE__,
      component: "samen",
      version: 1,
      existing: tables(),
      groups: %{"suspension" => "created"}
    }
  end
end
