defmodule Samen.Schema.AdoptionTest do
  @moduledoc """
  The adoption rule of the framework schema (ADR-055), against a database built by a host's EXISTING copied
  migrations (`priv/test_repo/migrations`, the same copies demo, driftwood and pawchart carry), not by the framework:

    * the delegate stamps version 1 and changes nothing: the schema before equals the schema after, apart from the
      version table it adds (and the data rows are untouched);
    * a kernel table that was altered makes it raise, naming the table, the kind and the difference, and nothing is
      changed or stamped (positive control: the same database, put back, adopts);
    * a group with only some of its tables is refused; a group with none of its tables is created while the rest is adopted.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.V01
  alias Samen.SchemaScratch, as: Scratch

  @version 20_300_201_000_000

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  @deployed_ledger """
  CREATE TABLE aqb_query_ledger (
    aqb_id UUID NOT NULL DEFAULT gen_random_uuid(), aqb_resource TEXT NOT NULL, aqb_cohort_key TEXT NOT NULL,
    aqb_tenant_scope TEXT NOT NULL DEFAULT '__aggregate__', aqb_cell_count INTEGER NOT NULL DEFAULT 1, aqb_actor_id TEXT,
    aqb_read_at TIMESTAMPTZ NOT NULL DEFAULT now(), aqb_inserted_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (aqb_id))
  """

  setup_all do
    Scratch.start_all!("adopt")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate_host!()
    # The test host's own `aqb_query_ledger` is an Ecto-DSL variant (`timestamp` columns) that differs from what the demo
    # and driftwood verticals deployed and the framework defines; the delegate converges it (`Samen.Schema.VariantsTest`).
    # These tests start from the rest of this host's migrations, with the ledger absent, so the group is created.
    q("DROP TABLE aqb_query_ledger")
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp adopt, do: Scratch.migrate(repo(), [{@version, Delegate}])
  defp stamps, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")

  defp rows do
    for table <- Enum.filter(V01.tables(), &MapSet.member?(Samen.Schema.Introspect.table_names(repo()), &1)), into: %{} do
      {table, q("SELECT count(*) FROM #{table}")}
    end
  end

  test "the delegate on a database built by the old copies stamps the version and changes nothing" do
    # the host built these tables itself: the framework has not been here yet. The ledger is the shape the demo and
    # driftwood verticals deployed (the oracle written out here, independent of the framework's own DDL).
    q(@deployed_ledger)
    q("CREATE INDEX aqb_query_ledger_cohort_idx ON aqb_query_ledger (aqb_resource, aqb_cohort_key, aqb_tenant_scope, aqb_read_at)")
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")
    # data the old copies left behind must survive
    q("INSERT INTO osp_operator_suspension (osp_operator_id, osp_reason, osp_suspended_at, osp_inserted_at, osp_updated_at) VALUES ('op-1', 'r', now(), now(), now())")
    schema_before = Scratch.everything()
    rows_before = rows()
    catalogued_before = q("SELECT tam_table_name FROM tam_table ORDER BY 1")

    adopt()

    assert [[1]] = stamps()
    # everything the host built is as it was; the tables it never had (the rollups) were created
    assert Map.take(Scratch.everything(), Map.keys(schema_before)) == schema_before
    assert Map.has_key?(Scratch.everything(), "samen_schema_version")
    assert Map.has_key?(Scratch.everything(), "mrr_revenue_rollup")
    assert Map.take(rows(), Map.keys(rows_before)) == rows_before
    # adoption writes no catalog rows for what the host built; only the tables it created are catalogued
    assert q("SELECT tam_table_name FROM tam_table ORDER BY 1") -- catalogued_before == [["mrr_revenue_rollup"], ["paf_product_event_rollup"]]
    assert [["op-1"]] = q("SELECT osp_operator_id FROM osp_operator_suspension")
  end

  # {label, statement that alters a kernel table, the statement that puts it back, what the message must say}
  @alterations [
    {"an extra column", "ALTER TABLE whk_event ADD COLUMN whk_extra text", "ALTER TABLE whk_event DROP COLUMN whk_extra",
     ["whk_event column whk_extra", "found"]},
    {"a changed type", "ALTER TABLE brl_reveal_ledger ALTER COLUMN brl_operator_id TYPE text",
     "ALTER TABLE brl_reveal_ledger ALTER COLUMN brl_operator_id TYPE varchar(255)", ["brl_reveal_ledger column brl_operator_id", "text"]},
    {"a dropped NOT NULL", "ALTER TABLE imp_impersonation_session ALTER COLUMN imp_reason DROP NOT NULL",
     "ALTER TABLE imp_impersonation_session ALTER COLUMN imp_reason SET NOT NULL", ["imp_impersonation_session column imp_reason"]},
    {"a missing index", "DROP INDEX osp_one_active_per_operator",
     "CREATE UNIQUE INDEX osp_one_active_per_operator ON osp_operator_suspension (osp_operator_id) WHERE osp_cleared_at IS NULL",
     ["osp_operator_suspension index osp_one_active_per_operator", ":absent"]},
    {"a dropped append-only trigger", "DROP TRIGGER aud_chain_append_only_tg ON aud_chain",
     "CREATE TRIGGER aud_chain_append_only_tg BEFORE UPDATE OR DELETE ON aud_chain FOR EACH ROW EXECUTE FUNCTION aud_chain_enforce_append_only()",
     ["aud_chain trigger aud_chain_append_only_tg"]},
    {"a restored UPDATE grant on the audit chain", "GRANT UPDATE ON aud_chain TO CURRENT_USER", "REVOKE UPDATE ON aud_chain FROM CURRENT_USER",
     ["aud_chain grants"]},
    {"a restored TRUNCATE grant on the audit chain", "GRANT TRUNCATE ON aud_chain TO CURRENT_USER", "REVOKE TRUNCATE ON aud_chain FROM CURRENT_USER",
     ["aud_chain grants", "TRUNCATE"]},
    {"an UNLOGGED audit chain", "ALTER TABLE aud_chain SET UNLOGGED", "ALTER TABLE aud_chain SET LOGGED", ["aud_chain persistence", "unlogged"]},
    {"row level security switched on", "ALTER TABLE whk_event ENABLE ROW LEVEL SECURITY", "ALTER TABLE whk_event DISABLE ROW LEVEL SECURITY",
     ["whk_event rls"]},
    {"a dropped unique constraint", "ALTER TABLE brc_break_glass_anchor DROP CONSTRAINT brc_break_glass_anchor_pkey",
     "ALTER TABLE brc_break_glass_anchor ADD CONSTRAINT brc_break_glass_anchor_pkey PRIMARY KEY (brc_id)",
     ["brc_break_glass_anchor constraint brc_break_glass_anchor_pkey"]}
  ]

  for {label, alter, restore, expected} <- @alterations do
    test "raises naming the difference, changing and stamping nothing: #{label}" do
      q(unquote(alter))
      before = Scratch.everything()

      error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
      for part <- unquote(expected), do: assert(error.message =~ part, "message lacks #{inspect(part)}:\n#{error.message}")
      assert error.differences != []

      assert Scratch.everything() == before
      refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")

      # POSITIVE CONTROL: put the table back and the same delegate adopts it
      q(unquote(restore))
      adopt()
      assert [[1]] = stamps()
    end
  end

  test "a disabled append-only trigger is not adopted: it enforces nothing" do
    q("ALTER TABLE aud_chain DISABLE TRIGGER aud_chain_append_only_tg")

    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "aud_chain trigger aud_chain_append_only_tg"
    assert error.message =~ ~s("disabled")
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")

    # POSITIVE CONTROL: enabled again, the same delegate adopts
    q("ALTER TABLE aud_chain ENABLE TRIGGER aud_chain_append_only_tg")
    adopt()
    assert [[1]] = stamps()
  end

  test "a rewrite rule on a kernel table is not adopted: it can turn a write into nothing" do
    q("CREATE RULE aud_chain_swallow AS ON INSERT TO aud_chain DO INSTEAD NOTHING")

    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "aud_chain rule aud_chain_swallow"
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")

    # POSITIVE CONTROL: the rule dropped, the same delegate adopts
    q("DROP RULE aud_chain_swallow ON aud_chain")
    adopt()
    assert [[1]] = stamps()
  end

  # the append-only function as the framework defines it, re-created by hand in `schema` with the given body lines
  defp redefine_function(schema, body) do
    q("CREATE SCHEMA IF NOT EXISTS #{schema}")

    q("""
    CREATE OR REPLACE FUNCTION #{schema}.aud_chain_enforce_append_only()
    RETURNS TRIGGER LANGUAGE plpgsql AS $$
    #{body}
    $$
    """)

    q("DROP TRIGGER aud_chain_append_only_tg ON aud_chain")

    q("""
    CREATE TRIGGER aud_chain_append_only_tg BEFORE UPDATE OR DELETE ON aud_chain
    FOR EACH ROW EXECUTE FUNCTION #{schema}.aud_chain_enforce_append_only()
    """)
  end

  @framework_body """
  BEGIN
    RAISE EXCEPTION 'aud_chain is append-only: UPDATE and DELETE are not permitted. '
      'Chain entry id: %, org: %, seq: %',
      COALESCE(OLD.ach_id::text, '?'),
      COALESCE(OLD.ach_org_id, '?'),
      COALESCE(OLD.ach_seq::text, '?');
  END;
  """

  test "the append-only function in another schema is the same function" do
    redefine_function("audit_fns", @framework_body)
    before = Map.take(Scratch.everything(), ["aud_chain"])
    adopt()
    assert [[1]] = stamps()
    assert Map.take(Scratch.everything(), ["aud_chain"]) == before
  end

  test "whitespace in the append-only function's body does not matter" do
    spaced = @framework_body |> String.split("\n") |> Enum.map_join("\n\n", &("      " <> &1 <> "   "))
    redefine_function("public", spaced)
    adopt()
    assert [[1]] = stamps()
  end

  test "a changed append-only function is refused and the message shows the changed line, not two hashes" do
    redefine_function("public", String.replace(@framework_body, "UPDATE and DELETE are not permitted", "UPDATE is not permitted"))

    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "aud_chain trigger aud_chain_append_only_tg"
    assert error.message =~ "- RAISE EXCEPTION 'aud_chain is append-only: UPDATE and DELETE are not permitted. '"
    assert error.message =~ "+ RAISE EXCEPTION 'aud_chain is append-only: UPDATE is not permitted. '"
    refute error.message =~ ~r/[0-9a-f]{32}/
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")

    # POSITIVE CONTROL: the framework's own body adopts
    redefine_function("public", @framework_body)
    adopt()
    assert [[1]] = stamps()
  end

  test "a group with only some of its tables is refused, naming the absent one" do
    q("ALTER TABLE brc_break_glass_anchor RENAME TO brc_held")

    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "brc_break_glass_anchor"
    assert error.message =~ "only some of these tables exist"
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")
  end

  test "a group whose tables are all absent is created while the rest is adopted" do
    q("DROP TABLE aud_chain")
    kept = Scratch.everything() |> Map.take(["whk_event", "imp_impersonation_session"])

    adopt()

    assert [[1]] = stamps()
    tables = Samen.Schema.Introspect.table_names(repo())
    assert Enum.all?(V01.tables(), &MapSet.member?(tables, &1))
    # the new chain is the framework's (append-only and truncate triggers); the adopted tables were left as they were
    assert [[2]] = q("SELECT count(*) FROM pg_trigger WHERE tgrelid = 'aud_chain'::regclass AND NOT tgisinternal")
    assert Map.take(Scratch.everything(), ["whk_event", "imp_impersonation_session"]) == kept
  end

  test "the index a later step adds is no difference; another one under its name is" do
    q("CREATE TABLE stk_ticket (stk_id uuid PRIMARY KEY, stk_org_id uuid, stk_inserted_at timestamp)")
    shape = Samen.Schema.Introspect.snapshot(repo(), ["stk_ticket"], app_role: Scratch.role())
    ctx = %Samen.Schema.Ctx{repo: repo(), caller: __MODULE__, component: "samen", version: 5, snapshot: shape, app_role: Scratch.role(), existing: MapSet.new(["stk_ticket"])}
    assert {:adopt, _} = Samen.Schema.Adopt.plan(ctx, ["stk_ticket"])

    q("CREATE INDEX stk_ticket_org_inserted_at_id_idx ON stk_ticket (stk_org_id, stk_inserted_at, stk_id)")
    assert {:adopt, _} = Samen.Schema.Adopt.plan(ctx, ["stk_ticket"])

    q("DROP INDEX stk_ticket_org_inserted_at_id_idx")
    q("CREATE INDEX stk_ticket_org_inserted_at_id_idx ON stk_ticket (stk_org_id)")
    assert {:refuse, _, [%{name: "stk_ticket_org_inserted_at_id_idx"}]} = Samen.Schema.Adopt.plan(ctx, ["stk_ticket"])
  end

  test "an integer column that was made BIGINT is adopted as it is; one that lost its NOT NULL as well is refused" do
    q(@deployed_ledger)
    q("CREATE INDEX aqb_query_ledger_cohort_idx ON aqb_query_ledger (aqb_resource, aqb_cohort_key, aqb_tenant_scope, aqb_read_at)")
    q("ALTER TABLE aqb_query_ledger ALTER COLUMN aqb_cell_count TYPE BIGINT, ALTER COLUMN aqb_cell_count DROP NOT NULL")
    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "aqb_query_ledger column aqb_cell_count"

    q("ALTER TABLE aqb_query_ledger ALTER COLUMN aqb_cell_count SET NOT NULL")
    adopt()
    assert [[1]] = stamps()
    assert [["bigint"]] = q("SELECT data_type FROM information_schema.columns WHERE table_name = 'aqb_query_ledger' AND column_name = 'aqb_cell_count'")
  end
end
