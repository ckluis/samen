defmodule Samen.OperatorFields.SchemaTest do
  @moduledoc """
  The columns of the operator's fields: the check at the start names a declared field the database, the build or the app does
  not have; the comparison of kernel tables leaves them alone; and `mix samen.gen.operator_fields` writes the migration.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Gen.OperatorFields, as: Task
  alias Samen.OperatorFields
  alias Samen.Schema.{Diff, Status}
  alias SamenCore.Support.CrmScopeFixture.Company
  alias SamenCore.TestRepo

  @key inspect(Company)

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    before = Application.fetch_env!(:samen_core, :operator_fields)
    on_exit(fn -> Application.put_env(:samen_core, :operator_fields, before) end)
    %{declared: before}
  end

  defp configure(map), do: Application.put_env(:samen_core, :operator_fields, map)

  describe "the check at the start" do
    test "every declared field has its column: the app starts" do
      assert {:ok, %{component: "samen"}} = Status.check(TestRepo)
      assert OperatorFields.problems(TestRepo) == []
    end

    test "a missing column stops the boot by name, and says what to run" do
      TestRepo.query!("ALTER TABLE scc_company DROP COLUMN scc_x_tier")

      assert {:error, {:operator_fields, %{component: "samen", problems: [problem]}} = reason} = Status.check(TestRepo)
      assert problem =~ "`tier` of #{@key}"
      assert problem =~ "scc_company.scc_x_tier"
      assert problem =~ "mix samen.gen.operator_fields"
      assert Status.describe(reason) =~ problem
      assert Status.describe(reason) =~ "step D32"
      assert_raise Samen.Schema.NotReady, ~r/scc_company\.scc_x_tier/, fn -> Status.boot_check!(TestRepo) end

      lines = TestRepo |> Status.dry_run() |> Status.format()
      assert Enum.any?(lines, &(&1 =~ "scc_company.scc_x_tier"))
    end

    test "the report has a line for the fields, and none when nothing is declared" do
      fields_line = fn -> TestRepo |> Status.dry_run() |> Status.format() |> Enum.filter(&(&1 =~ "operator fields")) end
      assert ["  operator fields: 1 resource(s), every column present"] = fields_line.()
      configure(%{})
      assert fields_line.() == []
    end

    test "a name that is no resource of the app is named", %{declared: declared} do
      for key <- ["SamenCore.Support.CrmScopeFixture.Compny", "Samen.OperatorFields"] do
        configure(Map.put(declared, key, limit: [type: :text, not_personal: "a"]))
        assert [problem] = OperatorFields.problems(TestRepo)
        assert problem =~ key
        assert problem =~ "is no resource of this app"
      end
    end

    test "a resource that a suite replaced is refused with its present name", %{declared: declared} do
      SamenCore.Support.SuiteFixture.run!()
      configure(Map.put(declared, "SamenCore.Support.EmbeddingsDomain.Article", []))
      assert [problem] = OperatorFields.problems(TestRepo)
      assert problem =~ "SamenCore.Support.EmbeddingsDomain.Article"
      assert problem =~ "SamenCore.Support.SuiteFixture.Article"
    end

    test "a build with other fields than the config is named, and so is a declaration that is wrong", %{declared: declared} do
      configure(%{@key => Keyword.delete(declared[@key], :tier)})
      assert [problem] = OperatorFields.problems(TestRepo)
      assert problem =~ @key
      assert problem =~ "config/config.exs"

      configure(%{@key => [tier: [type: :text]]})
      assert [problem] = OperatorFields.problems(TestRepo)
      assert problem =~ "operator field `tier`"

      configure([:nonsense])
      assert [problem] = OperatorFields.problems(TestRepo)
      assert problem =~ "takes a map"
    end

    test "a resource of another repo is not looked for in this database" do
      defmodule OtherRepo do
        def query!(_sql, _params), do: raise("read for a resource of another repo")
      end

      assert OperatorFields.problems(OtherRepo) == []
    end
  end

  describe "the comparison of kernel tables" do
    defp shape(columns), do: %{"columns" => columns, "indexes" => %{}, "constraints" => %{}, "triggers" => %{}, "persistence" => "p", "rls" => false, "grants" => []}
    defp column(null), do: %{"type" => "text", "null" => null, "default" => nil}

    test "a nullable operator column is not a difference; every other extra column is" do
      expected = %{"abc_thing" => shape(%{"abc_id" => column(false)})}
      with_extra = fn name, null -> %{"abc_thing" => shape(%{"abc_id" => column(false), name => column(null)})} end

      assert Diff.compare(expected, with_extra.("abc_x_note", true)) == []
      assert Diff.compare(expected, with_extra.("pii_abc_x_note", true)) == []

      for {name, null} <- [{"abc_x_note", false}, {"abc_note", true}, {"abc_max_x_note", true}, {"my_abc_x_note", true}] do
        assert [%{kind: :column, name: ^name, expected: :absent}] = Diff.compare(expected, with_extra.(name, null))
      end

      # only an extra column: one the framework defines is compared whatever its name
      assert [%{name: "abc_x_note"}] = Diff.compare(with_extra.("abc_x_note", true), expected)

      extra_index = put_in(expected, ["abc_thing", "indexes", "abc_x_note"], %{"null" => true})
      assert [%{kind: :index}] = Diff.compare(expected, extra_index)
    end
  end

  describe "mix samen.gen.operator_fields" do
    setup do
      dir = Path.join(System.tmp_dir!(), "samen_opf_gen_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(shell)
        File.rm_rf!(dir)
      end)

      %{dir: dir}
    end

    defp messages(acc \\ []) do
      receive do
        {:mix_shell, _, [message]} -> messages([message | acc])
      after
        0 -> acc |> Enum.reverse() |> Enum.join("\n")
      end
    end

    test "the committed migration of the fixture is what the task writes" do
      path = Path.expand("../../priv/test_repo/migrations/20261223100000_operator_fields.exs", __DIR__)
      assert File.read!(path) == Task.render(TestRepo, [Company], "20261223100000")
    end

    test "it writes the columns a migration does not have yet, says so, and prints the clearance to register", %{dir: dir} do
      path = Task.generate(TestRepo, [Company], dir, "20261224000000")
      source = File.read!(path)
      assert source =~ ~s|add_nullable_column(:scc_company, :scc_x_credit_limit, :money_with_currency)|
      assert source =~ ~s|add_nullable_column(:scc_company, :pii_scc_x_tax_id, :text)|
      printed = messages()
      assert printed =~ path
      assert printed =~ "scc_x_renewal_note"
      assert printed =~ "a date we agreed with the company"
      refute printed =~ "scc_x_tier"

      assert Task.generate(TestRepo, [Company], dir, "20261224000001") == nil
      assert messages() =~ "nothing to do"

      # with one of the columns gone from the migrations, only that one is written
      File.write!(path, String.replace(source, "scc_x_tier", "scc_x_tierless"))
      third = Task.generate(TestRepo, [Company], dir, "20261224000002")
      written = File.read!(third)
      assert written =~ "scc_x_tier"
      refute written =~ "scc_x_credit_limit"

      # each file has a name of its own: Ecto refuses to run two migrations of one name
      File.write!(third, String.replace(written, "scc_x_tier", "scc_x_tierless"))
      Task.generate(TestRepo, [Company], dir, "20261224000003")
      assert dir |> File.ls!() |> Enum.sort() == ["20261224000000_operator_fields.exs", "20261224000002_operator_fields_2.exs", "20261224000003_operator_fields_3.exs"]
    end

    test "run back it removes the columns and their catalogue rows, and run again it brings them", %{dir: dir} do
      # the fixture's columns stand in the test database already: take them out, then let the written migration add them
      path = Task.generate(TestRepo, [Company], dir, "20261224000000")
      [{module, _}] = Code.compile_file(path)

      columns = fn ->
        %{rows: rows} = TestRepo.query!("SELECT column_name FROM information_schema.columns WHERE table_name = 'scc_company' AND column_name LIKE '%\\_x\\_%'")
        rows |> List.flatten() |> Enum.sort()
      end

      catalogue = fn ->
        %{rows: rows} = TestRepo.query!("SELECT fld_column_name FROM fld_field WHERE fld_table_name = 'scc_company' AND fld_logical_name LIKE 'x\\_%'")
        rows |> List.flatten() |> Enum.sort()
      end

      all = columns.()
      assert length(all) == 5
      assert catalogue.() == all

      run = fn way, direction -> Ecto.Migration.Runner.run(TestRepo, TestRepo.config(), 20_261_224_000_000, module, way, :change, direction, log: false) end

      run.(:backward, :down)
      assert columns.() == []
      assert catalogue.() == []

      run.(:forward, :up)
      assert columns.() == all
      assert catalogue.() == all
    end

    test "the run finds the declared resources, refuses a wrong name and writes nothing when nothing is declared", %{dir: dir, declared: declared} do
      Task.run(["--out", dir, "--timestamp", "20261224000000"])
      assert [file] = File.ls!(dir)
      assert file == "20261224000000_operator_fields.exs"

      configure(Map.put(declared, "SamenCore.Support.Nothing", []))
      assert_raise Mix.Error, ~r/SamenCore\.Support\.Nothing/, fn -> Task.run(["--out", dir]) end

      configure(%{})
      messages()
      Task.run(["--out", dir])
      assert messages() =~ "nothing to do"
      assert File.ls!(dir) == [file]
    end
  end
end
