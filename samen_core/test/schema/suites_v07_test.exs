defmodule Samen.Schema.SuitesV07Test do
  @moduledoc """
  Step V07 of the `samen` schema (ADR-058), against a scratch database: the tables of Crm, SalesOps, Marketing, Outreach
  and Mailbox.

    * an app that lists none of them does not need the step, and nothing of it reaches its database or its reports;
    * a new app gets the tables of the suites it lists, and no others, as the committed snapshot describes them;
    * a suite listed later is moved by another delegate of the same version;
    * a suite whose rows refer to contacts is refused in an app that does not list Crm;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.SalesSuitesMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V01, V07, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias Samen.Scopes.{Approvals, Crm, Mailbox, Marketing, Outreach, SalesOps}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @version Enum.find_index(Samen.Schema.steps(), &(&1 == V07)) + 1
  @before 20_300_811_000_000
  @step 20_300_812_000_000
  @step_again 20_300_813_000_000

  defmodule Before do
    use Ecto.Migration
    @version Enum.find_index(Samen.Schema.steps(), &(&1 == V07))
    def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  alias __MODULE__.{Step, StepAgain}

  for name <- [Step, StepAgain] do
    defmodule name do
      use Ecto.Migration
      @version Enum.find_index(Samen.Schema.steps(), &(&1 == V07)) + 1
      def up, do: Samen.Schema.up(__MODULE__, version: @version, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
      def down, do: Samen.Schema.down(__MODULE__, version: @version - 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    end
  end

  setup_all do
    Scratch.start_all!("v07")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_before, do: migrate([{@before, Before}])
  defp to_step, do: migrate([{@before, Before}, {@step, Step}])
  defp back, do: Ecto.Migrator.run(repo(), [{@before, Before}, {@step, Step}], :down, step: 1, log: false, migration_lock: false)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)
  defp all, do: Keyword.values(V07.suites())

  defp by_role(shape, suite) do
    prefixes = Names.prefixes(suite)
    any = prefixes |> Map.values() |> Enum.join("|")
    roles = Map.new(prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
    json = shape |> Jason.encode!() |> then(&Regex.replace(~r/(?<![a-z])(pii_)?(#{any})(?=_)/, &1, fn _, pii, prefix -> pii <> roles[prefix] end))
    Jason.decode!(json)
  end

  describe "an app that lists none of the suites" do
    test "does not need the step: what a delegate of its version does is the stamp" do
      MovedSuites.run!([Approvals])
      needed = SuiteSteps.current_version()
      assert needed < @version
      to_before()

      schema = Scratch.everything()
      [[row]] = version_row()
      migrate([{@step, Step}])
      assert Scratch.everything() == schema
      assert version_row() == [[%{row | "sch_version" => @version}]]
      assert {:ok, %{have: @version, need: ^needed}} = Status.check(repo(), component: SuiteSteps)
    end

    test "POSITIVE CONTROL: once it lists one of them, whichever it is, it needs the version and does not start without it" do
      to_before()

      for {group, suite} <- V07.suites() do
        linked = suite.__samen_suite__().linked
        MovedSuites.run!(linked ++ [suite])
        assert SuiteSteps.current_version() == @version
        assert SuiteSteps.tables() == V01.tables() ++ Enum.flat_map(linked ++ [suite], &SuiteMove.tables/1)
        assert {:error, {:behind, %{need: @version}} = reason} = Status.check(repo(), component: SuiteSteps)
        assert Status.describe(reason) =~ "step D91"
        assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo(), component: SuiteSteps) end
        assert %{action: :create} = Enum.find(report().groups, &(&1.group == group))
      end
    end
  end

  describe "a new app" do
    test "a fresh database equals the committed snapshot (priv/samen/schema/v07.json)" do
      MovedSuites.run!(all())
      to_step()
      shape = &Introspect.snapshot(repo(), SuiteMove.tables(&1), app_role: Scratch.role())
      built = Map.new(V07.suites(), fn {group, suite} -> {Atom.to_string(group), suite |> shape.() |> by_role(suite)} end)

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v07.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(7)

      # the shape carries the guarantees, not only the columns
      assert built["marketing"]["{send}_send"]["indexes"]["{send}_send_campaign_recipient_index"] =~ "CREATE UNIQUE INDEX"
      assert built["outreach"]["{step_send}_step_send"]["indexes"]["{step_send}_step_send_run_index"] =~ "CREATE UNIQUE INDEX"
      assert built["mailbox"]["{mail_message}_mail_message"]["indexes"]["{mail_message}_mail_message_org_external_id_index"] =~ "CREATE UNIQUE INDEX"
      assert built["sales_ops"]["{lead}_lead"]["constraints"]["{lead}_lead_{lead}_converted_person_id_fkey"]["definition"] =~ "REFERENCES {person}_person"
      # rendered with the framework's names it is the database again
      for {group, suite} <- V07.suites(), do: assert(SuiteMove.render(V07.shape(group), Names.prefixes(suite)) == shape.(suite))
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      MovedSuites.run!(all())
      to_step()

      for suite <- all(), module <- Ash.Domain.Info.resources(suite) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        assert table["columns"] |> Map.keys() |> Enum.sort() == module |> Samen.Catalog.fields() |> Enum.map(& &1.column_name) |> Enum.sort()

        if Samen.Indexing.classify(module) == :org_scoped do
          assert {:ok, spec} = Samen.Indexing.spec(module)
          assert Map.has_key?(table["indexes"], spec.name), spec.name
        end
      end

      for {group, suite} <- V07.suites(), index <- V07.indexes(group) do
        assert index.name |> SuiteMove.render(suite.__samen_suite__().prefixes) |> byte_size() <= 63
      end
    end

    test "an app whose tables lack the lookup index of a page gets it from the step, for every table that is read by page" do
      MovedSuites.run!(all())
      to_step()

      names = for suite <- all(), module <- Ash.Domain.Info.resources(suite), {:ok, %{name: name}} <- [Samen.Indexing.spec(module)], do: name
      assert length(names) >= length(all())
      for name <- names, do: q("DROP INDEX #{name}")
      # what such an app has: the tables, and no record of the suites
      q("UPDATE samen_schema_version SET sch_groups = '{}', sch_names = '{}'")

      migrate([{@step_again, StepAgain}])
      built = Enum.flat_map(all(), &Map.values(Introspect.snapshot(repo(), SuiteMove.tables(&1), app_role: Scratch.role()))) |> Enum.flat_map(&Map.keys(&1["indexes"]))
      assert names -- built == []
      assert Version.groups(repo(), "samen") |> Map.values() |> Enum.uniq() == ["adopted"]
    end

    test "gets the tables of the suites it lists and of no other, catalogued under the framework's modules" do
      MovedSuites.run!([Crm, SalesOps])
      to_step()

      made = MapSet.new(Introspect.table_names(repo()))
      for suite <- all(), table <- SuiteMove.tables(suite), do: assert(MapSet.member?(made, table) == suite in [Crm, SalesOps], table)

      for suite <- [Crm, SalesOps], module <- Ash.Domain.Info.resources(suite) do
        assert q("SELECT tam_resource FROM tam_table WHERE tam_table_name = $1", [Samen.Catalog.table_name(module)]) == [[inspect(module)]]
      end

      assert %{"crm" => "created", "sales_ops" => "created"} = groups = Version.groups(repo(), "samen")
      refute Map.has_key?(groups, "marketing")
      assert %{"adopted_from" => nil, "prefixes" => %{"vendor" => "qah", "lead" => "qai"} = own} = Version.names(repo(), "samen")["Samen.Scopes.SalesOps"]
      # the record of a suite holds its own names, not those of the suite it refers to
      assert map_size(own) == 2
      assert {:ok, %{have: @version, need: @version}} = Status.check(repo(), component: SuiteSteps)
    end

    test "leads and sequences refer to contacts: without Crm the app does not start, and the step changes nothing" do
      to_before()

      for {suite, group} <- [{SalesOps, :sales_ops}, {Outreach, :outreach}] do
        MovedSuites.run!([suite])
        schema = Scratch.everything()
        assert [%{group: ^group, action: :refuse}] = report().groups
        error = assert_raise Samen.Schema.AdoptionError, fn -> migrate([{@step, Step}]) end
        assert Exception.message(error) =~ "Samen.Scopes.Crm"
        assert Exception.message(error) =~ ":host_domains"
        assert Scratch.everything() == schema
        assert {:error, {:names, %{problems: problems}}} = Names.check(repo(), "samen")
        assert Enum.any?(problems, &(&1 =~ "refer to rows of Samen.Scopes.Crm"))
      end

      # CONTROL: with Crm listed, whatever the order, both are moved
      MovedSuites.run!([Outreach, SalesOps, Crm])
      migrate([{@step, Step}])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
    end

    test "a suite listed later is moved by another delegate of the version, and the one already there is left alone" do
      MovedSuites.run!([Crm])
      to_step()
      q("INSERT INTO cmp_company (cmp_name, cmp_org_id, cmp_inserted_at, cmp_updated_at) VALUES ('Acme', gen_random_uuid(), now(), now())")

      MovedSuites.run!([Crm, SalesOps, Mailbox])
      assert {:error, {:names, %{problems: problems}}} = Status.check(repo(), component: SuiteSteps)
      assert Enum.any?(problems, &(&1 =~ "Samen.Scopes.SalesOps: the database has no record of its names"))
      assert Enum.any?(problems, &(&1 =~ "Samen.Scopes.Mailbox: the database has no record of its names"))

      migrate([{@step_again, StepAgain}])
      assert {:ok, _} = Status.check(repo(), component: SuiteSteps)
      assert [["Acme"]] = q("SELECT cmp_name FROM cmp_company")
    end

    test "the database keeps one email of a campaign for each subscriber" do
      MovedSuites.run!([Marketing])
      to_step()
      [[org, one, two]] = q("SELECT gen_random_uuid(), gen_random_uuid(), gen_random_uuid()")
      for id <- [one, two], do: q("INSERT INTO msu_subscriber (msu_id, msu_org_id, msu_inserted_at, msu_updated_at) VALUES ($1, $2, now(), now())", [id, org])
      [[campaign]] = q("INSERT INTO mca_campaign (mca_name, mca_org_id, mca_inserted_at, mca_updated_at) VALUES ('Spring', $1, now(), now()) RETURNING mca_id", [org])

      queue = fn subscriber ->
        repo().query("INSERT INTO msn_send (msn_campaign_id, msn_subscriber_id, msn_org_id, msn_inserted_at, msn_updated_at) VALUES ($1, $2, $3, now(), now())", [campaign, subscriber, org])
      end

      assert {:ok, _} = queue.(one)
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} = queue.(one)
      assert {:ok, _} = queue.(two)
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      to_before()
      row = version_row()
      schema = Scratch.everything()
      MovedSuites.run!(all())
      migrate([{@step, Step}])

      q("INSERT INTO cmp_company (cmp_name, cmp_org_id, cmp_inserted_at, cmp_updated_at) VALUES ('Acme', gen_random_uuid(), now(), now())")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back() end
      assert error.message =~ "cmp_company"
      assert [["Acme"]] = q("SELECT cmp_name FROM cmp_company")

      # the leads refer to the contacts: every table goes all the same
      q("DELETE FROM cmp_company")
      back()
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end
    sql = Enum.flat_map(V07.suites(), fn {group, _} -> V07.create_sql(group) end)

    texts = [File.read!(Snapshot.path(7)) | sql] ++ for({group, _} <- V07.suites(), index <- V07.indexes(group), do: inspect(Map.values(index)))
    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    assert "msn" in named.(V07.create_sql(:marketing) |> Enum.join() |> SuiteMove.render(Marketing.__samen_suite__().prefixes))
  end
end
