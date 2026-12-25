defmodule Samen.Schema.TableCoverageTest do
  @moduledoc """
  `Samen.Schema.TableCoverage` (ADR-055): every table `samen_core/lib` defines is created by the `samen` schema component, or is a
  substrate table, a suite table (joins the component in a later step) or listed OPTIONAL with its absent behaviour. Refutable
  with a fixture tree: a table nobody lists is reported (positive control: the same fixture with the table listed is clean),
  an Ecto schema is read as well as an Ash table, a doc example is not a table, and a list entry that nothing defines is stale.
  """
  use ExUnit.Case, async: true

  alias Samen.Schema.TableCoverage

  @lib Path.expand("../../lib", __DIR__)

  defp fixture!(files) do
    dir = Path.join(System.tmp_dir!(), "table_coverage_#{System.unique_integer([:positive])}")

    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), content)
    end

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp lists(extra \\ %{}), do: Map.merge(%{component: ["comp_a"], substrate: ["sub_a"], suites: ["crm"], web_suites: [], optional: %{"opt_a" => "x"}}, extra)

  test "every table samen_core defines is covered, and no list entry has rotted" do
    found = TableCoverage.scan([@lib])
    assert map_size(found.literal) > 20 and map_size(found.patterns) > 50, "the scan found suspiciously little: #{inspect(Map.keys(found.literal))}"

    assert TableCoverage.uncovered(found, TableCoverage.lists()) == []
    assert TableCoverage.stale(found, TableCoverage.lists(), [:substrate, :suites, :optional, :runtime]) == []
  end

  test "the kernel tables a generated app needs are the component's, none is merely 'optional'" do
    lists = TableCoverage.lists()
    for table <- ~w(osp_operator_suspension aud_chain aqb_query_ledger brl_reveal_ledger brc_break_glass_anchor imp_impersonation_session whk_event dlv_email_event dlv_suppression samen_schema_version) do
      assert table in lists.component
      refute Map.has_key?(lists.optional, table)
    end

    assert Enum.all?(Map.values(lists.optional), &(String.length(&1) > 20)), "an optional table must say what happens when it is absent"
  end

  test "a table no list covers is reported, an Ecto schema as well as an Ash table (refutable)" do
    dir =
      fixture!(%{
        "a.ex" => ~s|defmodule A do\n  schema "zzz_orphan" do\n  end\nend\n|,
        "b.ex" => ~s|defmodule B do\n  postgres do\n    table("yyy_ash_orphan")\n  end\nend\n|,
        "scopes/newscope/blueprint.ex" => ~s|table("\#{unquote(abbrev)}_widget")\n|
      })

    found = TableCoverage.scan([dir])
    assert TableCoverage.uncovered(found, lists()) == ["newscope/widget", "yyy_ash_orphan", "zzz_orphan"]

    # POSITIVE CONTROL: list them and the same tree is clean
    covered = lists(%{component: ["zzz_orphan"], substrate: ["yyy_ash_orphan"], suites: ["newscope"]})
    assert TableCoverage.uncovered(found, covered) == []
  end

  test "a table named by a module attribute that raw SQL interpolates is a table, and is filed (refutable)" do
    dir =
      fixture!(%{
        "a.ex" => ~s|defmodule A do\n  @table "attr_orphan"\n  @rollup_table "attr_rollup_orphan"\n  @unused_table "never_interpolated_table"\n  @label "not_a_table_at_all"\n  def q, do: "SELECT 1 FROM \#{@table} JOIN \#{@rollup_table} ON true WHERE x = '\#{@label}'"\nend\n|
      })

    found = TableCoverage.scan([dir])
    # only the attributes the code actually interpolates into SQL, and only table-like ones
    assert Enum.sort(Map.keys(found.literal)) == ["attr_orphan", "attr_rollup_orphan"]
    assert TableCoverage.uncovered(found, lists()) == ["attr_orphan", "attr_rollup_orphan"]

    # POSITIVE CONTROL: list them and the same tree is clean
    assert TableCoverage.uncovered(found, lists(%{component: ["attr_orphan", "attr_rollup_orphan"]})) == []
  end

  test "a table named as a literal in SQL text or as an Ecto string source is a table, and is filed (refutable)" do
    dir =
      fixture!(%{
        "a.ex" =>
          ~s|defmodule A do\n  def q, do: "SELECT 1 FROM sql_orphan JOIN sql_joined ON true"\n  def w, do: "INSERT INTO sql_into (a) VALUES (1)"\n  def u, do: "UPDATE sql_upd SET a = 1"\n  def e, do: from(r in "src_orphan", select: r.id)\n  def c, do: "SELECT 1 FROM pg_class"\n  def p, do: "from the beginning update_me_later"\nend\n|
      })

    found = TableCoverage.scan([dir])
    assert Enum.sort(Map.keys(found.literal)) == ["sql_into", "sql_joined", "sql_orphan", "sql_upd", "src_orphan"]
    assert TableCoverage.uncovered(found, lists()) == ["sql_into", "sql_joined", "sql_orphan", "sql_upd", "src_orphan"]

    # POSITIVE CONTROL: list them and the same tree is clean
    assert TableCoverage.uncovered(found, lists(%{component: Map.keys(found.literal)})) == []
  end

  test "what the scan does not see: a name in a list or built by a function (stated, so the claim stays exactly as wide as the scan)" do
    dir = fixture!(%{"a.ex" => ~s|defmodule A do\n  def names, do: ~w(lst_one lst_two)\n  def name(x), do: "fn_" <> x\nend\n|})
    assert TableCoverage.scan([dir]).literal == %{}
  end

  test "the tables the operator revenue and analytics panes read are created by the component (they ship in a generated app's default routes)" do
    lists = TableCoverage.lists()
    assert "mrr_revenue_rollup" in lists.component
    assert "paf_product_event_rollup" in lists.component
    refute Map.has_key?(lists.optional, "mrr_revenue_rollup")
  end

  test "the AI-plane tables read through attributes are optional, each with the behaviour when absent" do
    optional = TableCoverage.lists().optional
    assert optional["aie_embedding"] =~ "AI plane"
    assert optional["ai_agent_fold_source"] =~ "to_regclass"
  end

  test "a table in a doc example or a comment is not a table; a table in code is" do
    dir =
      fixture!(%{
        "a.ex" => ~s|defmodule A do\n  @moduledoc """\n  Example:\n      table("doc_example")\n  """\n  # `FROM abc_comment` in a comment\n  postgres do\n    table("real_one")\n  end\nend\n|
      })

    assert Map.keys(TableCoverage.scan([dir]).literal) == ["real_one"]
  end

  test "a list entry nothing defines is stale" do
    dir = fixture!(%{"a.ex" => ~s|schema "sub_a" do\nend\n|})
    found = TableCoverage.scan([dir])

    assert TableCoverage.stale(found, lists()) == ["optional: opt_a", "suites: crm"]
    assert TableCoverage.stale(found, lists(%{suites: [], optional: %{}})) == []
  end
end
