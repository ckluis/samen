defmodule Samen.Schema.SuitesV02Test do
  @moduledoc """
  Step V02 of the `samen` schema (ADR-058): the tables of Approvals and Primitives, against a scratch database.

    * an app that lists neither suite needs version 1, and nothing of the step reaches its database or its reports;
    * a new app that lists them gets the tables the committed snapshot describes, with the framework's own names;
    * a suite listed later is moved by another delegate of the same version;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.SuiteMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V01, V02, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Primitives}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @v1 20_300_801_000_000
  @v2 20_300_802_000_000
  @v2_again 20_300_803_000_000

  defmodule One do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule TwoAgain do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Unpinned do
    use Ecto.Migration
    def up, do: SamenCore.Support.SuiteSteps.up(__MODULE__, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  setup_all do
    Scratch.start_all!("v02")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp suite_tables, do: SuiteMove.tables(Approvals) ++ SuiteMove.tables(Primitives)

  # the shape by role. The framework's own abbrevs occur in no ordinary word, so replacing the text is exact here.
  defp by_role(text, roles) when is_binary(text),
    do: Regex.replace(~r/(?<![a-z])[a-z]{3}(?=_)/, text, fn prefix -> Map.get(roles, prefix, prefix) end)

  defp by_role(map, roles) when is_map(map), do: Map.new(map, fn {key, value} -> {by_role(key, roles), by_role(value, roles)} end)
  defp by_role(list, roles) when is_list(list), do: Enum.map(list, &by_role(&1, roles))
  defp by_role(other, _roles), do: other

  describe "an app that lists neither suite" do
    test "needs version 1: the check, the boot, the tables and the dry run are those of version 1" do
      assert SuiteSteps.current_version() == 1
      assert SuiteSteps.tables() == V01.tables()

      migrate([{@v1, One}])
      assert Status.check(repo(), component: SuiteSteps) == {:ok, %{component: "samen", have: 1, need: 1}}
      assert Status.boot_check!(repo(), component: SuiteSteps) == :ok

      report = Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)
      assert %{groups: [], notes: [], suites: [], refuses?: false, installed: 1, current: 1} = report

      assert Status.format(report) == [
               "samen schema: installed at version 1; this release needs 1: nothing to apply",
               "  operator fields: 1 resource(s), every column present",
               "RESULT: the migration would succeed"
             ]
    end

    test "a delegate without a version stops at 1, and one that names 2 only stamps it" do
      migrate([{@v1, Unpinned}])
      assert [[1]] = q("SELECT sch_version FROM samen_schema_version")
      before = Scratch.everything()
      [[row]] = version_row()

      migrate([{@v2, Two}])
      assert Scratch.everything() == before
      assert version_row() == [[%{row | "sch_version" => 2}]]
      assert {:ok, %{have: 2, need: 1}} = Status.check(repo(), component: SuiteSteps)
    end

    test "POSITIVE CONTROL: once it lists one, it needs its version and does not start without it" do
      migrate([{@v1, One}])
      MovedSuites.run!([Approvals])
      assert SuiteSteps.current_version() == 2
      assert {:error, {:behind, %{have: 1, need: 2}}} = Status.check(repo(), component: SuiteSteps)

      # Primitives needs version 3 too, for the default of a file's status (`Samen.Schema.V03`)
      MovedSuites.run!([Primitives])
      assert SuiteSteps.current_version() == 3
      assert SuiteSteps.tables() == V01.tables() ++ SuiteMove.tables(Primitives)
      assert {:error, {:behind, %{have: 1, need: 3}} = reason} = Status.check(repo(), component: SuiteSteps)
      assert Status.describe(reason) =~ "step D33"
      assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo(), component: SuiteSteps) end

      report = Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)
      assert [%{group: :primitives, action: :create}] = report.groups
      assert hd(Status.format(report)) =~ "would apply version(s) 2..3"
    end
  end

  describe "a new app that lists the suites" do
    setup do
      MovedSuites.run!([Approvals, Primitives])
    end

    test "a fresh database equals the committed snapshot (priv/samen/schema/v02.json)" do
      migrate([{@v1, One}, {@v2, Two}])

      built =
        for {group, suite} <- V02.suites(), into: %{} do
          roles = Map.new(suite.__samen_suite__().prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
          {Atom.to_string(group), repo() |> Introspect.snapshot(SuiteMove.tables(suite), app_role: Scratch.role()) |> by_role(roles)}
        end

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v02.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(2)

      # the shape carries the guarantees, not only the columns
      approval = built["approvals"]["{approval}_approval"]
      assert approval["constraints"]["{approval}_distinct_party"]["definition"] =~ "{approval}_decided_by <> {approval}_requested_by"
      assert approval["indexes"]["{approval}_approval_pending_global_idx"] =~ "CREATE UNIQUE INDEX"
      assert built["primitives"]["{feature_flag}_feature_flag"]["indexes"]["{feature_flag}_feature_flag_name_org_idx"] =~ "CREATE UNIQUE INDEX"
    end

    test "every table and index name is as long as Postgres keeps it, and each resource's columns are there" do
      migrate([{@v1, One}, {@v2, Two}])

      for {_group, suite} <- V02.suites(), module <- Ash.Domain.Info.resources(suite) do
        columns = Introspect.table(repo(), Samen.Catalog.table_name(module))["columns"] |> Map.keys() |> Enum.sort()
        assert columns == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()
        assert {:ok, spec} = Samen.Indexing.spec(module)
        assert Map.has_key?(Introspect.table(repo(), spec.table)["indexes"], spec.name)
      end

      for group <- Keyword.keys(V02.suites()), index <- V02.indexes(group) do
        assert index.name |> SuiteMove.render(%{index.role => "abc"}) |> byte_size() <= 63
      end
    end

    test "the tables are catalogued under the framework's modules, and the names and the origin are recorded" do
      migrate([{@v1, One}, {@v2, Two}])

      assert Enum.sort(q("SELECT tam_table_name, tam_resource FROM tam_table WHERE tam_table_name = ANY($1)", [suite_tables()])) ==
               Enum.sort(for {_, suite} <- V02.suites(), module <- Ash.Domain.Info.resources(suite), do: [Samen.Catalog.table_name(module), inspect(module)])

      assert %{"approvals" => "created", "primitives" => "created"} = Version.groups(repo(), "samen")
      assert %{"adopted_from" => nil, "prefixes" => %{"file" => "pfl"}} = Version.names(repo(), "samen")["Samen.Scopes.Primitives"]
      assert {:error, {:behind, %{have: 2, need: 3}}} = Status.check(repo(), component: SuiteSteps)
    end

    test "rolling back takes the tables, their catalog rows and the record away, and the row is as version 1 left it" do
      migrate([{@v1, One}])
      row = version_row()
      schema = Scratch.everything()
      catalog = q("SELECT tam_table_name FROM tam_table ORDER BY 1")

      migrate([{@v2, Two}])
      rollback()

      assert Scratch.everything() == schema
      assert version_row() == row
      assert q("SELECT tam_table_name FROM tam_table ORDER BY 1") == catalog
    end

    test "a table it created that holds a row is not dropped without consent" do
      migrate([{@v1, One}, {@v2, Two}])
      q("INSERT INTO pff_feature_flag (pff_name, pff_org_id, pff_inserted_at, pff_updated_at) VALUES ('beta', gen_random_uuid(), now(), now())")

      error = assert_raise Samen.Schema.RollbackRefused, fn -> rollback() end
      assert error.message =~ "pff_feature_flag"
      assert [[1]] = q("SELECT count(*) FROM pff_feature_flag")

      q("DELETE FROM pff_feature_flag")
      rollback()
      refute MapSet.member?(Introspect.table_names(repo()), "pff_feature_flag")
    end
  end

  test "a suite listed after version 2 is moved by another delegate of version 2; the one already moved is left alone" do
    MovedSuites.run!([Approvals])
    migrate([{@v1, One}, {@v2, Two}])
    assert Map.keys(Version.names(repo(), "samen")) == ["Samen.Scopes.Approvals"]
    refute MapSet.member?(Introspect.table_names(repo()), "pfl_file")
    q("INSERT INTO daa_approval (daa_kind, daa_subject_ref, daa_requested_by, daa_inserted_at, daa_updated_at) VALUES ('k', 's', 'r', now(), now())")

    MovedSuites.run!([Approvals, Primitives])
    assert {:error, {:behind, %{have: 2, need: 3}}} = Status.check(repo(), component: SuiteSteps)
    assert [%{group: :primitives, action: :create}] = Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps).groups

    migrate([{@v2_again, TwoAgain}])
    assert MapSet.member?(Introspect.table_names(repo()), "pfl_file")
    assert [["k"]] = q("SELECT daa_kind FROM daa_approval")
    assert %{"approvals" => "created", "primitives" => "created"} = Version.groups(repo(), "samen")
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    # `org` is a registered abbrev too, and here it is the word in `{role}_org_id`
    registered = Samen.AbbrevRegistry.load() |> Map.delete("org") |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}])([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end

    texts =
      [File.read!(Snapshot.path(2))] ++
        for({group, _} <- V02.suites(), sql <- V02.create_sql(group), do: sql) ++
        for({group, _} <- V02.suites(), index <- V02.indexes(group), do: inspect(Map.values(index)))

    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    prefixes = Primitives.__samen_suite__().prefixes
    assert "pfl" in named.(V02.create_sql(:primitives) |> Enum.join() |> SuiteMove.render(prefixes))
    assert "pfl" in named.(~s("pii_pfl_name"))
  end

  defp rollback, do: Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)
end
