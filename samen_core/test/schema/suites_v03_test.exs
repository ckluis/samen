defmodule Samen.Schema.SuitesV03Test do
  @moduledoc """
  Step V03 of the `samen` schema (ADR-058): the tables of Identity, and the database default of a file's status, against a scratch
  database.

    * an app that lists neither Identity nor Primitives does not need the step, and nothing of it reaches its database or its reports;
    * a new app that lists Identity gets the tables the committed snapshot describes, with the framework's own names;
    * in an app that lists Primitives, a new file row is quarantined unless a scan says otherwise, in the database too;
    * the step holds no table name of any app.

  What it does with the tables of a deployed app is in `Samen.Schema.IdentityMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Introspect, Snapshot, Status, SuiteMove, V01, V03, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scopes.{Approvals, Identity, Primitives}
  alias SamenCore.Support.{MovedSuites, SuiteSteps}

  @v1 20_300_801_000_000
  @v2 20_300_802_000_000
  @v3 20_300_803_000_000
  @v3_again 20_300_804_000_000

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

  defmodule Three do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule ThreeAgain do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 3, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Schema.down(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  setup_all do
    Scratch.start_all!("v03")
    :ok
  end

  setup do
    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp migrate(steps), do: Scratch.migrate(repo(), steps)
  defp to_two, do: migrate([{@v1, One}, {@v2, Two}])
  defp to_three, do: migrate([{@v1, One}, {@v2, Two}, {@v3, Three}])
  defp back_to_two, do: Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}, {@v3, Three}], :down, step: 1, log: false, migration_lock: false)
  defp version_row, do: q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
  defp report, do: Status.dry_run(repo(), app_role: Scratch.role(), component: SuiteSteps)

  defp file!(name) do
    [[status]] =
      q("INSERT INTO pfl_file (pfl_filename, pfl_storage_key, pfl_org_id, pfl_inserted_at, pfl_updated_at) VALUES ($1, 'k', gen_random_uuid(), now(), now()) RETURNING pfl_status", [name])

    status
  end

  # the shape by role. `key` and `uid` are ordinary words too, so only whole names of indexes, tables and columns are replaced, the
  # longest first.
  defp by_role(text, roles) when is_binary(text) do
    indexes = Map.new(V03.indexes(:identity), &{SuiteMove.render(&1.name, Identity.__samen_suite__().prefixes), &1.name})

    names =
      for module <- Ash.Domain.Info.resources(Identity), column <- Samen.Catalog.fields(module), reduce: indexes do
        names ->
          prefix = Samen.Info.abbrev(module)
          named = &String.replace(&1, prefix <> "_", roles[prefix] <> "_", global: false)
          table = Samen.Catalog.table_name(module)
          Map.merge(names, %{table => named.(table), column.column_name => named.(column.column_name)})
      end

    any = names |> Map.keys() |> Enum.sort_by(&(-byte_size(&1))) |> Enum.join("|")
    Regex.replace(~r/(?<![a-z])(#{any})(?![a-z])/, text, fn _, name -> names[name] end)
  end

  defp by_role(map, roles) when is_map(map), do: Map.new(map, fn {key, value} -> {by_role(key, roles), by_role(value, roles)} end)
  defp by_role(list, roles) when is_list(list), do: Enum.map(list, &by_role(&1, roles))
  defp by_role(other, _roles), do: other

  describe "an app that lists neither Identity nor Primitives" do
    test "does not need the step, also when it lists Approvals: what a delegate of version 3 does is the stamp" do
      assert SuiteSteps.current_version() == 1
      assert SuiteSteps.tables() == V01.tables()

      MovedSuites.run!([Approvals])
      assert SuiteSteps.current_version() == 2
      to_two()
      assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: SuiteSteps)
      assert %{groups: [], refuses?: false, installed: 2, current: 2} = report()

      schema = Scratch.everything()
      [[row]] = version_row()
      migrate([{@v3, Three}])
      assert Scratch.everything() == schema
      assert version_row() == [[%{row | "sch_version" => 3}]]
      assert {:ok, %{have: 3, need: 2}} = Status.check(repo(), component: SuiteSteps)
    end

    test "POSITIVE CONTROL: once it lists Identity, it needs version 3 and does not start without it" do
      to_two()
      MovedSuites.run!([Identity])

      assert SuiteSteps.current_version() == 3
      assert SuiteSteps.tables() == V01.tables() ++ SuiteMove.tables(Identity)
      assert {:error, {:behind, %{have: 2, need: 3}} = reason} = Status.check(repo(), component: SuiteSteps)
      assert Status.describe(reason) =~ "step D34"
      assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo(), component: SuiteSteps) end
      assert [%{group: :identity, action: :create}] = report().groups
    end
  end

  describe "a new app that lists Identity" do
    setup do
      MovedSuites.run!([Identity])
    end

    test "a fresh database equals the committed snapshot (priv/samen/schema/v03.json)" do
      to_three()
      roles = Map.new(Identity.__samen_suite__().prefixes, fn {role, prefix} -> {prefix, "{#{role}}"} end)
      built = %{"identity" => repo() |> Introspect.snapshot(SuiteMove.tables(Identity), app_role: Scratch.role()) |> by_role(roles)}

      if System.get_env("SAMEN_UPDATE_GOLDEN") == "1" do
        File.write!(Path.expand("../../priv/samen/schema/v03.json", __DIR__), Snapshot.encode(built))
      end

      assert built == Snapshot.load!(3)

      # the shape carries the guarantees, not only the columns
      assert built["identity"]["{session}_session"]["indexes"]["{session}_session_{session}_token_digest_index"] =~ "CREATE UNIQUE INDEX"
      assert built["identity"]["{credential}_credential"]["indexes"]["{credential}_credential_{credential}_email_bidx_index"] =~ "CREATE UNIQUE INDEX"
      assert built["identity"]["{api_key}_api_key"]["constraints"]["{api_key}_api_key_{api_key}_membership_id_fkey"]["definition"] =~ "REFERENCES {membership}_membership"
      # rendered with the framework's names it is the database again, words that look like an abbrev included
      assert SuiteMove.render(built["identity"], Identity.__samen_suite__().prefixes) == Introspect.snapshot(repo(), SuiteMove.tables(Identity), app_role: Scratch.role())
    end

    test "each resource's columns are there, its reads are indexed, and every index name is as long as Postgres keeps it" do
      to_three()

      for module <- Ash.Domain.Info.resources(Identity) do
        table = Introspect.table(repo(), Samen.Catalog.table_name(module))
        # steps 12 and 14 add the language and the time zone of a person and of an organisation, step 15 a new address and a suspension
        fields = for %{column_name: column} <- Samen.Catalog.fields(module), column not in ["ido_language", "usr_language", "ido_time_zone", "usr_time_zone", "ido_suspended_at", "usr_new_email"], do: column
        assert table["columns"] |> Map.keys() |> Enum.sort() == Enum.sort(fields)
        
        if Samen.Indexing.classify(module) == :org_scoped do
          assert {:ok, spec} = Samen.Indexing.spec(module)
          assert Map.has_key?(table["indexes"], spec.name), spec.name
        end
      end

      prefixes = Map.new(Identity.__samen_suite__().prefixes, fn {role, _} -> {role, "abc"} end)
      for index <- V03.indexes(:identity), do: assert(index.name |> SuiteMove.render(prefixes) |> byte_size() <= 63)
    end

    test "the database refuses a second API key with the digest of another: the lookup of a key finds one row or none" do
      to_three()

      key = fn digest ->
        repo().query("INSERT INTO key_api_key (key_token_digest, key_org_id, key_inserted_at, key_updated_at) VALUES ($1, gen_random_uuid(), now(), now())", [digest])
      end

      assert {:ok, _} = key.("one")
      assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} = key.("one")
      # CONTROL: another digest is another key
      assert {:ok, _} = key.("two")
    end

    test "the tables are catalogued under the framework's modules, and the names and the origin are recorded" do
      to_three()

      assert Enum.sort(q("SELECT tam_table_name, tam_resource FROM tam_table WHERE tam_table_name = ANY($1)", [SuiteMove.tables(Identity)])) ==
               Enum.sort(for module <- Ash.Domain.Info.resources(Identity), do: [Samen.Catalog.table_name(module), inspect(module)])

      assert %{"identity" => "created"} = Version.groups(repo(), "samen")
      assert %{"adopted_from" => nil, "prefixes" => %{"session" => "ses"}} = Version.names(repo(), "samen")["Samen.Scopes.Identity"]
      assert {:ok, %{have: 3, need: 3}} = Status.check(repo(), component: SuiteSteps)
    end

    test "rolling back takes the empty tables and the record away; one that holds a row is not dropped without consent" do
      to_two()
      row = version_row()
      schema = Scratch.everything()
      migrate([{@v3, Three}])

      q("INSERT INTO ido_org (ido_name, ido_inserted_at, ido_updated_at) VALUES ('Acme', now(), now())")
      error = assert_raise Samen.Schema.RollbackRefused, fn -> back_to_two() end
      assert error.message =~ "ido_org"
      assert [["Acme"]] = q("SELECT ido_name FROM ido_org")

      q("DELETE FROM ido_org")
      back_to_two()
      assert Scratch.everything() == schema
      assert version_row() == row
    end
  end

  describe "the status of a file" do
    setup do
      MovedSuites.run!([Primitives])
    end

    test "a new file row is quarantined unless a scan says otherwise, in the database too; rows keep the status they have" do
      to_two()
      old = file!("old.pdf")
      assert [%{group: :file_status, tables: ["pfl_file"], action: :converge, details: [detail]}] = report().groups
      assert detail =~ "pfl_status" and detail =~ "quarantined"

      migrate([{@v3, Three}])
      assert file!("new.pdf") == "quarantined"
      assert [[^old]] = q("SELECT pfl_status FROM pfl_file WHERE pfl_filename = 'old.pdf'")
      assert to_string(Ash.Resource.Info.attribute(Primitives.File, :status).default) == "quarantined"

      # nothing else of the table changed, and nothing is left to do
      assert %{groups: [], installed: 3, current: 3} = report()
      assert {:ok, %{have: 3, need: 3}} = Status.check(repo(), component: SuiteSteps)
    end

    test "only the default changes, and rolling back gives it its former value" do
      to_two()
      schema = Scratch.everything()
      migrate([{@v3, Three}])

      [{"pfl_file", file}] = for {table, shape} <- Scratch.everything(), shape != schema[table], do: {table, shape}
      assert put_in(file, ["columns", "pfl_status", "default"], schema["pfl_file"]["columns"]["pfl_status"]["default"]) == schema["pfl_file"]

      back_to_two()
      assert Scratch.everything() == schema
    end

    test "Primitives listed after version 3 gets the same default from another delegate of version 3" do
      MovedSuites.run!([Identity])
      to_three()
      refute MapSet.member?(Introspect.table_names(repo()), "pfl_file")

      MovedSuites.run!([Identity, Primitives])
      assert {:error, {:names, %{problems: [problem]}}} = Status.check(repo(), component: SuiteSteps)
      assert problem =~ "Samen.Scopes.Primitives: the database has no record of its names"
      report = report()
      assert [%{group: :primitives, action: :create}] = report.groups
      assert hd(Status.format(report)) =~ "a new delegate migration of version 3 moves it"

      migrate([{@v3_again, ThreeAgain}])
      assert file!("new.pdf") == "quarantined"
      assert {:ok, %{have: 3, need: 3}} = Status.check(repo(), component: SuiteSteps)
    end
  end

  test "the step and its snapshot name every table and column by role, never by an app's abbrev" do
    registered = Samen.AbbrevRegistry.load() |> Map.drop(["org", "key"]) |> Map.keys() |> MapSet.new()
    named = fn text -> for [_, prefix] <- Regex.scan(~r/(?<![a-z}_])(?:pii_)?([a-z]{3})(?=_[a-z])/, text), MapSet.member?(registered, prefix), do: prefix end

    texts =
      [File.read!(Snapshot.path(3)) | V03.create_sql(:identity)] ++
        for(index <- V03.indexes(:identity), do: inspect(Map.values(index)))

    assert Enum.flat_map(texts, named) == []

    # POSITIVE CONTROL: the same statements with an app's abbrevs in them are found
    prefixes = Identity.__samen_suite__().prefixes
    assert "crd" in named.(V03.create_sql(:identity) |> Enum.join() |> SuiteMove.render(prefixes))
    assert "crd" in named.(~s("pii_crd_totp_secret"))
  end
end
