defmodule Samen.Schema.SuitesV04Test do
  @moduledoc """
  Step V04 of the `samen` schema (ADR-058): the tables of Billing, against a scratch database.

    * an app that does not list Billing does not need the step, and nothing of it reaches its database or its reports;
    * a new app that lists it gets the tables the committed snapshot describes, with the framework's own names, and the column that says
      which organisation an operator's customer stands for;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.BillingMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V04, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Billing}
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites

  @v3 20_300_803_000_000
  @v4 20_300_804_000_000

  defmodule Three do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Four do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 4, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 3, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  setup_all do
    Scratch.start_all!("v04")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_three, do: migrate([{@v3, Three}])
  defp to_four, do: migrate([{@v3, Three}, {@v4, Four}])
  defp back_to_three, do: Ecto.Migrator.run(repo(), [{@v3, Three}, {@v4, Four}], :down, step: 1, log: false, migration_lock: false)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role())

  # the shape by role, the longest names first: `bin` and `ben` are parts of ordinary words
  defp by_role(shape) do
    prefixes = Billing.__samen_suite__().prefixes
    indexes = for index <- V04.indexes(:billing), do: {SuiteMove.render(index.name, prefixes), index.name}

    columns =
      for {role, prefix} <- prefixes, module = Samen.Suite.Names.resource_module(Billing, role), column <- Samen.Catalog.fields(module), do: {column.column_name, String.replace(column.column_name, prefix <> "_", "{#{role}}_", global: false)}

    tables = for {role, prefix} <- prefixes, do: {"#{prefix}_#{role}", "{#{role}}_#{role}"}
    names = Map.new(indexes ++ columns ++ tables)
    any = names |> Map.keys() |> Enum.sort_by(&(-byte_size(&1))) |> Enum.join("|")
    replace = &Regex.replace(~r/(?<![a-z])(#{any})(?![a-z])/, &1, fn _, name -> names[name] end)
    shape |> Jason.encode!() |> replace.() |> Jason.decode!()
  end

  test "an app that does not list Billing does not need the step: what a delegate of version 4 does is the stamp" do
    MovedSuites.run!([Approvals])
    assert Samen.Schema.current_version() == 2
    to_three()
    schema = Scratch.everything()
    [[row]] = version_row()
    migrate([{@v4, Four}])
    assert Scratch.everything() == schema
    assert version_row() == [[%{row | "sch_version" => 4}]]
    assert q("SELECT to_regtype('money_with_currency') IS NULL") == [[true]]

    # POSITIVE CONTROL: once it lists Billing, it does not start without the tables
    back_to_three()
    MovedSuites.run!([Approvals, Billing])
    # a later step adds indexes to the suite, so it needs that one
    needed = MovedSuites.needed(4, [Billing])
    assert Samen.Schema.current_version() == needed
    assert {:error, {:behind, %{have: 3, need: ^needed}} = reason} = Status.check(repo())
    assert Status.describe(reason) =~ "step D82"
    assert [%{group: :billing, action: :create}] = report().groups
  end

  describe "a new app that lists Billing" do
    setup do
      MovedSuites.run!([Billing])
    end

    test "a fresh database equals the committed snapshot (priv/samen/schema/v04.json), and has the column of the link beside it" do
      to_four()
      shape = Introspect.snapshot(repo(), SuiteMove.tables(Billing), app_role: Scratch.role())
      assert {%{"type" => "uuid", "null" => true}, shape} = pop_in(shape, ["bcu_customer", "columns", "bcu_account_org_id"])
      assert {"CREATE INDEX " <> _ = index, shape} = pop_in(shape, ["bcu_customer", "indexes", "bcu_customer_account_org_id_idx"])
      assert index =~ "(bcu_org_id, bcu_account_org_id) WHERE (bcu_account_org_id IS NOT NULL)"
      built = %{"billing" => by_role(shape)}

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v04.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(4)

      # the shape carries the guarantees, not only the columns
      assert built["billing"]["{subscription}_subscription"]["indexes"]["{subscription}_subscription_provider_ref_index"] =~ "CREATE UNIQUE INDEX"
      assert built["billing"]["{usage_event}_usage_event"]["indexes"]["{usage_event}_usage_event_unique_idempotency_key_index"] =~ "CREATE UNIQUE INDEX"
      assert built["billing"]["{usage}_usage"]["constraints"]["{usage}_usage_reported_quantity_bounded"]["type"] == "c"
      assert built["billing"]["{invoice}_invoice"]["constraints"]["{invoice}_invoice_{invoice}_customer_id_fkey"]["definition"] =~ "REFERENCES {customer}_customer"
      # rendered with the framework's names it is the database again
      assert SuiteMove.render(built["billing"], Billing.__samen_suite__().prefixes) == shape
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      to_four()

      for module <- Ash.Domain.Info.resources(Billing) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        assert table["columns"] |> Map.keys() |> Enum.sort() == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()
        assert {:ok, spec} = Samen.Indexing.spec(module)
        assert Map.has_key?(table["indexes"], spec.name), spec.name
      end

      prefixes = Map.new(Billing.__samen_suite__().prefixes, fn {role, _} -> {role, "abc"} end)
      for index <- V04.indexes(:billing), do: assert(index.name |> SuiteMove.render(prefixes) |> byte_size() <= 63)
    end

    test "the tables are catalogued under the framework's modules, the names and the origin are recorded, and nothing is left to do" do
      to_four()

      assert Enum.sort(q("SELECT tam_table_name, tam_resource FROM tam_table WHERE tam_table_name = ANY($1)", [SuiteMove.tables(Billing)])) ==
               Enum.sort(for module <- Ash.Domain.Info.resources(Billing), do: [Samen.Catalog.table_name(module), inspect(module)])

      assert %{"billing" => "created"} = Version.groups(repo(), "samen")
      assert %{"adopted_from" => nil, "prefixes" => %{"customer" => "bcu"}} = Version.names(repo(), "samen")["Samen.Scopes.Billing"]
      assert Names.check(repo(), "samen") == :ok
      # what is left is the indexes of a later step
      needed = MovedSuites.needed(4, [Billing])
      assert %{groups: [%{group: :billing, action: :converge}], installed: 4, current: ^needed} = report()
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      to_three()
      row = version_row()
      schema = Scratch.everything()
      migrate([{@v4, Four}])

      q("INSERT INTO bcu_customer (bcu_org_id, bcu_inserted_at, bcu_updated_at) VALUES (gen_random_uuid(), now(), now())")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back_to_three() end
      assert error.message =~ "bcu_customer"
      assert [[1]] = q("SELECT count(*) FROM bcu_customer")

      q("DELETE FROM bcu_customer")
      back_to_three()
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key", "for"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end

    texts =
      [File.read!(Snapshot.path(4)) | V04.create_sql(:billing)] ++
        for(index <- V04.indexes(:billing), do: inspect(Map.values(index)))

    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    prefixes = Billing.__samen_suite__().prefixes
    assert "bcu" in named.(V04.create_sql(:billing) |> Enum.join() |> SuiteMove.render(prefixes))
    assert "bcu" in named.(~s("pii_bcu_billing_name"))
  end
end
