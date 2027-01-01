defmodule Samen.Schema.SuitesV05Test do
  @moduledoc """
  Step V05 of the `samen` schema (ADR-058): the tables of Support, against a scratch database.

    * an app that does not list Support does not need the step, and nothing of it reaches its database or its reports;
    * a new app that lists it gets the tables the committed snapshot describes, with the framework's own names;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.SupportMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V05, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Support}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @v4 20_300_804_000_000
  @v5 20_300_805_000_000

  defmodule Former do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 4, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Five do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 5, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 4, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  setup_all do
    Scratch.start_all!("v05")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_four, do: migrate([{@v4, Former}])
  defp to_five, do: migrate([{@v4, Former}, {@v5, Five}])
  defp back_to_four, do: Ecto.Migrator.run(repo(), [{@v4, Former}, {@v5, Five}], :down, step: 1, log: false, migration_lock: false)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)

  # the shape by role, the longest names first: one may be a part of an ordinary word
  defp by_role(shape) do
    prefixes = Support.__samen_suite__().prefixes
    indexes = for index <- V05.indexes(:support), do: {SuiteMove.render(index.name, prefixes), index.name}

    columns =
      for {role, prefix} <- prefixes, module = Samen.Suite.Names.resource_module(Support, role), column <- Samen.Catalog.fields(module), do: {column.column_name, String.replace(column.column_name, prefix <> "_", "{#{role}}_", global: false)}

    tables = for {role, prefix} <- prefixes, do: {"#{prefix}_#{role}", "{#{role}}_#{role}"}
    names = Map.new(indexes ++ columns ++ tables)
    any = names |> Map.keys() |> Enum.sort_by(&(-byte_size(&1))) |> Enum.join("|")
    replace = &Regex.replace(~r/(?<![a-z])(#{any})(?![a-z])/, &1, fn _, name -> names[name] end)
    shape |> Jason.encode!() |> replace.() |> Jason.decode!()
  end

  test "an app that does not list Support does not need the step: what a delegate of version 5 does is the stamp" do
    MovedSuites.run!([Approvals])
    assert SuiteSteps.current_version() == 2
    to_four()
    schema = Scratch.everything()
    [[row]] = version_row()
    migrate([{@v5, Five}])
    assert Scratch.everything() == schema
    assert version_row() == [[%{row | "sch_version" => 5}]]
    assert q("SELECT to_regclass('stk_ticket') IS NULL") == [[true]]

    # POSITIVE CONTROL: once it lists Support, it does not start without the tables
    back_to_four()
    MovedSuites.run!([Approvals, Support])
    assert SuiteSteps.current_version() == 5
    assert {:error, {:behind, %{have: 4, need: 5}} = reason} = Status.check(repo(), component: SuiteSteps)
    assert Status.describe(reason) =~ "step D82"
    assert [%{group: :support, action: :create}] = report().groups
  end

  describe "a new app that lists Support" do
    setup do
      MovedSuites.run!([Support])
    end

    test "a fresh database equals the committed snapshot (priv/samen/schema/v05.json)" do
      to_five()
      shape = Introspect.snapshot(repo(), SuiteMove.tables(Support), app_role: Scratch.role())
      built = %{"support" => by_role(shape)}

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v05.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(5)

      # the shape carries the guarantees, not only the columns
      assert built["support"]["{ticket}_ticket"]["indexes"]["{ticket}_ticket_chat_dedupe_idx"] =~ "CREATE UNIQUE INDEX"
      assert built["support"]["{csat_survey_token}_csat_survey_token"]["indexes"]["{csat_survey_token}_csat_survey_token_token_digest_uidx"] =~ "CREATE UNIQUE INDEX"
      assert %{"null" => false, "default" => "false"} = built["support"]["{ticket}_ticket"]["columns"]["{ticket}_breached"]
      assert built["support"]["{message}_message"]["constraints"]["{message}_message_{message}_conversation_id_fkey"]["definition"] =~ "REFERENCES {conversation}_conversation"
      # rendered with the framework's names it is the database again
      assert SuiteMove.render(built["support"], Support.__samen_suite__().prefixes) == shape
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      to_five()

      for module <- resources() do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        assert table["columns"] |> Map.keys() |> Enum.sort() == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()
        assert {:ok, spec} = Samen.Indexing.spec(module)
        # the token of a survey link is read by its digest, never as a list of an organisation; step 16 brings the index of the ticket list
        later = module == Support.Ticket and Enum.any?(Samen.Schema.V16.indexes(:support), &(SuiteMove.render(&1.name, Support.__samen_suite__().prefixes) == spec.name))
        assert Map.has_key?(table["indexes"], spec.name) or later or module == Support.CsatSurveyToken, spec.name
      end

      prefixes = Map.new(Support.__samen_suite__().prefixes, fn {role, _} -> {role, "abc"} end)
      for index <- V05.indexes(:support), do: assert(index.name |> SuiteMove.render(prefixes) |> byte_size() <= 63)
    end

    test "one row for each survey link: a second one with the same digest is refused by the database; CONTROL: another digest is not" do
      to_five()
      [[ticket]] = q("INSERT INTO stk_ticket (stk_org_id, stk_subject, stk_inserted_at, stk_updated_at) VALUES (gen_random_uuid(), 's', now(), now()) RETURNING stk_id")

      link = fn digest ->
        repo().query(
          "INSERT INTO dsc_csat_survey_token (dsc_org_id, dsc_ticket_id, dsc_token_digest, dsc_expires_at, dsc_inserted_at, dsc_updated_at) VALUES (gen_random_uuid(), $1, $2, now(), now(), now())",
          [ticket, digest]
        )
      end

      assert {:ok, _} = link.("one")
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation, constraint: "dsc_csat_survey_token_token_digest_uidx"}}} = link.("one")
      assert {:ok, _} = link.("two")
    end

    test "the tables are catalogued under the framework's modules, the names and the origin are recorded, and nothing is left to do" do
      to_five()

      assert Enum.sort(q("SELECT tam_table_name, tam_resource FROM tam_table WHERE tam_table_name = ANY($1)", [SuiteMove.tables(Support)])) ==
               Enum.sort(for module <- resources(), do: [Samen.Catalog.table_name(module), inspect(module)])

      assert %{"support" => "created"} = Version.groups(repo(), "samen")
      assert %{"adopted_from" => nil, "prefixes" => %{"ticket" => "stk"}} = Version.names(repo(), "samen")["Samen.Scopes.Support"]
      assert {:ok, %{have: 5, need: 5}} = Status.check(repo(), component: SuiteSteps)
      assert %{groups: [], installed: 5, current: 5} = report()
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      to_four()
      row = version_row()
      schema = Scratch.everything()
      migrate([{@v5, Five}])

      q("INSERT INTO ssl_sla (ssl_name, ssl_org_id, ssl_inserted_at, ssl_updated_at) VALUES ('Standard', gen_random_uuid(), now(), now())")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back_to_four() end
      assert error.message =~ "ssl_sla"
      assert [[1]] = q("SELECT count(*) FROM ssl_sla")

      q("DELETE FROM ssl_sla")
      back_to_four()
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  # a resource a later step brings has its table there
  defp resources, do: Ash.Domain.Info.resources(Support) -- for({role, _} <- Support.__samen_suite__().added, do: Samen.Suite.Names.resource_module(Support, role))

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key", "for"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end

    texts =
      [File.read!(Snapshot.path(5)) | V05.create_sql(:support)] ++
        for(index <- V05.indexes(:support), do: inspect(Map.values(index)))

    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    prefixes = Support.__samen_suite__().prefixes
    assert "stk" in named.(V05.create_sql(:support) |> Enum.join() |> SuiteMove.render(prefixes))
    assert "smg" in named.(~s("pii_smg_body"))
  end
end
