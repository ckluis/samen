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

  @migrations Path.expand("../../priv/test_repo/migrations", __DIR__)
  @version 20_300_201_000_000

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("adopt")
    :ok
  end

  setup do
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @migrations)
    :ok
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp adopt, do: Scratch.migrate(repo(), [{@version, Delegate}])
  defp stamps, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")

  defp rows do
    for table <- V01.tables() -- ["samen_schema_version"] ++ ["tam_table", "fld_field"], into: %{} do
      {table, q("SELECT count(*) FROM #{table}")}
    end
  end

  test "the delegate on a database built by the old copies stamps the version and changes nothing" do
    # the host built these tables itself: the framework has not been here yet
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")
    # data the old copies left behind must survive
    q("INSERT INTO osp_operator_suspension (osp_operator_id, osp_reason, osp_suspended_at, osp_inserted_at, osp_updated_at) VALUES ('op-1', 'r', now(), now(), now())")
    schema_before = Scratch.everything()
    rows_before = rows()

    adopt()

    assert [[1]] = stamps()
    assert Map.delete(Scratch.everything(), "samen_schema_version") == schema_before
    assert Map.has_key?(Scratch.everything(), "samen_schema_version")
    assert rows() == rows_before
    assert [["op-1"]] = q("SELECT osp_operator_id FROM osp_operator_suspension")
  end

  # {label, statement that alters a kernel table, the statement that puts it back, what the message must say}
  @alterations [
    {"an extra column", "ALTER TABLE whk_event ADD COLUMN whk_extra text", "ALTER TABLE whk_event DROP COLUMN whk_extra",
     ["whk_event column whk_extra", "found"]},
    {"a changed type", "ALTER TABLE aqb_query_ledger ALTER COLUMN aqb_cell_count TYPE bigint",
     "ALTER TABLE aqb_query_ledger ALTER COLUMN aqb_cell_count TYPE integer", ["aqb_query_ledger column aqb_cell_count", "bigint"]},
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

  test "a group with only some of its tables is refused, naming the absent one" do
    q("ALTER TABLE brc_break_glass_anchor RENAME TO brc_held")

    error = assert_raise Samen.Schema.AdoptionError, fn -> adopt() end
    assert error.message =~ "brc_break_glass_anchor"
    assert error.message =~ "only some of these tables exist"
    refute MapSet.member?(Samen.Schema.Introspect.table_names(repo()), "samen_schema_version")
  end

  test "a group whose tables are all absent is created while the rest is adopted" do
    q("DROP TABLE aud_chain")
    q("DROP TABLE aqb_query_ledger")
    kept = Scratch.everything() |> Map.take(["whk_event", "imp_impersonation_session"])

    adopt()

    assert [[1]] = stamps()
    tables = Samen.Schema.Introspect.table_names(repo())
    assert Enum.all?(V01.tables(), &MapSet.member?(tables, &1))
    # the new chain is the framework's (append-only trigger); the adopted tables were left as they were
    assert [[1]] = q("SELECT count(*) FROM pg_trigger WHERE tgrelid = 'aud_chain'::regclass AND NOT tgisinternal")
    assert Map.take(Scratch.everything(), ["whk_event", "imp_impersonation_session"]) == kept
  end
end
