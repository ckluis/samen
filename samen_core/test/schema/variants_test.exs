defmodule Samen.Schema.VariantsTest do
  @moduledoc """
  Known historical shapes converge instead of being refused (ADR-055 §3), and only known ones:

    * the samen_core test host's `aqb_query_ledger` (an Ecto-DSL migration: `timestamp` columns, Ecto's index name) is
      converged in the delegate's own transaction, its rows kept, and the result equals the snapshot exactly;
    * an audit chain built before TRUNCATE was guarded gets the guard, its history kept;
    * a shape that is NOT a known variant (the same ledger with one more difference) is still refused, nothing changed;
    * a converge that does not arrive at the snapshot is refused and nothing is stamped (the group is introspected again);
    * `Samen.Schema.Status.dry_run/2` reports per group what the delegate would do, without changing anything.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Adopt, AdoptionError, Ctx, Introspect, Status, V01}
  alias Samen.SchemaScratch, as: Scratch

  @version 20_300_601_000_000

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  # a variant that matches the Ecto-DSL ledger but whose converge forgets the index rename
  defmodule HalfConverge do
    use Ecto.Migration

    def up do
      repo = Ecto.Migration.repo()
      ctx = %Ctx{repo: repo, caller: __MODULE__, component: "samen", version: 1, app_role: Samen.SchemaScratch.role(), existing: Introspect.table_names(repo)}
      [real] = V01.variants(:query_ledger)

      half = %{
        real
        | name: "half_converge",
          converge: fn ctx -> Enum.take(real.converge.(ctx), 1) end
      }

      Adopt.ensure(ctx, ["aqb_query_ledger"], fn -> :ok end, [half])
    end

    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("variants")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    # the test host's own migrations, ledger and all (the Ecto-DSL variant)
    Scratch.migrate_host!()
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp adopt, do: Scratch.migrate(repo(), [{@version, Delegate}])
  defp stamps, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")
  defp tables, do: Introspect.table_names(repo())

  test "the test host's Ecto-DSL ledger converges: rows preserved, shape equals the snapshot, stamped" do
    q("INSERT INTO aqb_query_ledger (aqb_id, aqb_resource, aqb_cohort_key, aqb_read_at, aqb_inserted_at) VALUES (gen_random_uuid(), 'r', 'k', '2026-01-02 03:04:05', '2026-01-02 03:04:06')")
    [[id]] = q("SELECT aqb_id FROM aqb_query_ledger")

    adopt()

    assert [[1]] = stamps()
    assert [[^id, read_at, inserted_at]] = q("SELECT aqb_id, aqb_read_at, aqb_inserted_at FROM aqb_query_ledger")
    # the Ecto DSL stores UTC: the same instant, now with its zone
    assert read_at == ~U[2026-01-02 03:04:05.000000Z]
    assert inserted_at == ~U[2026-01-02 03:04:06.000000Z]
    assert Map.take(Scratch.everything(), ["aqb_query_ledger"]) == Map.take(Samen.Schema.Snapshot.load!(1), ["aqb_query_ledger"])
    assert [["adopted"]] = q("SELECT value FROM samen_schema_version, jsonb_each_text(sch_groups) WHERE key = 'query_ledger'")
  end

  test "an audit chain without the truncate guard converges: guard added, history kept, TRUNCATE revoked" do
    q("INSERT INTO aud_chain (ach_org_id, ach_seq, ach_prior_hash, ach_hash, ach_event_type, ach_occurred_at, ach_ciphertext_sha256) VALUES ('o', 1, 'p', 'h', 'x', now(), 's')")
    q("DROP TRIGGER aud_chain_truncate_tg ON aud_chain")
    q("DROP FUNCTION aud_chain_refuse_truncate()")
    q("GRANT TRUNCATE ON aud_chain TO CURRENT_USER")

    adopt()

    assert [[1]] = stamps()
    assert [[1]] = q("SELECT count(*) FROM aud_chain")
    error = assert_raise Postgrex.Error, fn -> q("TRUNCATE aud_chain") end
    assert error.postgres.message =~ "append-only"
    refute "TRUNCATE" in Introspect.table(repo(), "aud_chain", app_role: Scratch.role())["grants"]
  end

  test "a chain without the truncate guard whose append-only trigger is also disabled is refused, not converged" do
    q("DROP TRIGGER aud_chain_truncate_tg ON aud_chain")
    q("DROP FUNCTION aud_chain_refuse_truncate()")
    q("GRANT TRUNCATE ON aud_chain TO CURRENT_USER")
    q("ALTER TABLE aud_chain DISABLE TRIGGER aud_chain_append_only_tg")
    before = Scratch.everything()

    error = assert_raise AdoptionError, fn -> adopt() end
    assert error.message =~ "aud_chain trigger aud_chain_append_only_tg"
    assert Scratch.everything() == before
    refute MapSet.member?(tables(), "samen_schema_version")

    # POSITIVE CONTROL: with the append-only trigger enabled again it is the known variant and converges
    q("ALTER TABLE aud_chain ENABLE TRIGGER aud_chain_append_only_tg")
    adopt()
    assert [[1]] = stamps()
  end

  test "an unknown shape still refuses, naming the differences, and changes nothing" do
    q("ALTER TABLE aqb_query_ledger ADD COLUMN aqb_extra text")
    before = Scratch.everything()

    error = assert_raise AdoptionError, fn -> adopt() end
    assert error.message =~ "aqb_query_ledger column aqb_extra"
    assert Scratch.everything() == before
    refute MapSet.member?(tables(), "samen_schema_version")

    # POSITIVE CONTROL: without the extra column it is the known variant and converges
    q("ALTER TABLE aqb_query_ledger DROP COLUMN aqb_extra")
    adopt()
    assert [[1]] = stamps()
  end

  test "a converge that does not arrive at the snapshot is refused and nothing is stamped" do
    before = Scratch.everything()

    error = assert_raise AdoptionError, fn -> Scratch.migrate(repo(), [{@version, HalfConverge}]) end
    assert error.message =~ "half_converge"
    assert error.message =~ "still differs"
    assert error.message =~ "aqb_query_ledger index"
    # the transaction rolled back: the ledger is as the host left it
    assert Scratch.everything() == before
  end

  describe "Samen.Schema.Status.dry_run/2" do
    test "reports per group what the delegate would do, changing nothing" do
      q("DROP TABLE dlv_email_event")
      q("DROP TABLE dlv_suppression")
      q("ALTER TABLE whk_event ADD COLUMN whk_extra text")
      before = Scratch.everything()

      report = Status.dry_run(repo(), app_role: Scratch.role())

      by = Map.new(report.groups, &{&1.group, &1})
      assert by.deliverability.action == :create
      assert by.deliverability.line =~ "absent"
      assert by.deliverability.line =~ "will create"
      assert by.query_ledger.action == :converge
      assert by.query_ledger.line =~ "known variant ecto_dsl_timestamps"
      assert by.query_ledger.line =~ "will converge"
      assert Enum.join(by.query_ledger.details, "\n") =~ "aqb_read_at"
      assert by.webhooks.action == :refuse
      assert by.webhooks.line =~ "will refuse"
      assert Enum.join(by.webhooks.details, "\n") =~ "whk_event column whk_extra"
      assert by.suspension.action == :adopt
      assert by.suspension.line =~ "matches"
      assert report.refuses?
      assert report.installed == 0 and report.current == Samen.Schema.current_version()
      assert Scratch.everything() == before

      # POSITIVE CONTROL: put the table right and nothing would refuse
      q("ALTER TABLE whk_event DROP COLUMN whk_extra")
      refute Status.dry_run(repo(), app_role: Scratch.role()).refuses?
    end

    test "the task prints the report and exits non-zero exactly when the migration would refuse" do
      Application.put_env(:samen_core, :aud_event_app_role, Scratch.role())

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = Mix.Tasks.Samen.Schema.Status.run(["--repo", "Samen.SchemaScratch.Repo"])
        end)

      assert out =~ "query_ledger (aqb_query_ledger): known variant ecto_dsl_timestamps -> will converge"
      assert out =~ "RESULT: the migration would succeed"

      q("ALTER TABLE whk_event ADD COLUMN whk_extra text")

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          assert {:shutdown, 1} = catch_exit(Mix.Tasks.Samen.Schema.Status.run(["--repo", "Samen.SchemaScratch.Repo"]))
        end)

      assert out =~ "webhooks (whk_event): differs"
      assert out =~ "whk_event column whk_extra"
      assert out =~ "would REFUSE"
    end

    test "the grant report is part of it" do
      report = Status.dry_run(repo(), app_role: Scratch.role())
      assert Enum.any?(report.notes, &(&1 =~ "aud_chain: owner #{Scratch.role()}"))
      assert Enum.any?(report.notes, &(&1 =~ "cannot bind"))
    end
  end
end
