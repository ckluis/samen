defmodule Samen.Abbrev.FrameworkTest do
  @moduledoc """
  The framework's names (ADR-062): the list is complete, and the allocator gives none of them to an app. Every write goes to a
  scratch registry; the committed one is only read.
  """
  use ExUnit.Case, async: false

  alias Samen.Abbrev.{Allocator, Framework}
  alias Samen.AbbrevRegistry
  alias Samen.Suite.Reserved
  alias SamenCore.TestRepo, as: Repo

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
  end

  @app "AcmeTools.Crm.Quote"
  @empty %{global: %{}, hosts: %{}}

  defp scratch!(rows \\ %{}) do
    path = Path.join(System.tmp_dir!(), "framework_names_#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(%{"abbrevs" => %{}, "hosts" => %{"acme_tools" => rows}}))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp rows(path), do: AbbrevRegistry.load_namespaced(path).hosts["acme_tools"]

  describe "the kernel's list" do
    test "it equals the declaration, and every module in it exists" do
      assert Reserved.kernel() == Reserved.expected_kernel()
      for {abbrev, module} <- Reserved.kernel(), do: assert(Code.ensure_loaded?(Module.concat([module])), "#{abbrev}: there is no #{module}")
      assert Map.keys(Reserved.kernel()) -- Map.keys(Reserved.load()) == Map.keys(Reserved.kernel()), "a name is the kernel's and a suite's"
    end

    test "it has the prefix of every table the framework lays, and none that no table has" do
      found = kernel_prefixes()
      assert found["aud"] == ["aud_chain", "aud_event", "aud_event_default"]
      assert found["ach"] == ["aud_chain"]

      assert Map.keys(found) -- Map.keys(Reserved.kernel()) == [], "not in the list: #{inspect(Map.drop(found, Map.keys(Reserved.kernel())))}"
      assert Map.keys(Reserved.kernel()) -- Map.keys(found) == [], "in the list, but no table of the framework has it"
    end

    test "it has the abbrev of every resource that is a module of the framework" do
      {:ok, modules} = :application.get_key(:samen_core, :modules)
      names = Map.merge(Reserved.kernel(), Reserved.load())

      resources =
        for module <- modules, Framework.module?(inspect(module)), Code.ensure_loaded?(module), Spark.Dsl.is?(module, Ash.Resource),
            abbrev = Samen.Info.abbrev(module),
            do: {abbrev, inspect(module)}

      assert {"sam", "Samen.AI.ModelCall"} in resources
      for {abbrev, name} <- resources, do: assert(names[abbrev] == name, "#{name} uses #{abbrev}, which the framework's list does not give it")
    end
  end

  # The prefixes of the framework's tables: that of the table's name and that of its columns (`aud_chain` has `ach_` columns). The test
  # database has them, except the version table, which only the schema tests lay: its columns come from the committed snapshot. A table
  # of a suite has the name its app gave it and is not one of these.
  defp kernel_prefixes do
    tables = for table <- Samen.Schema.TableCoverage.framework_tables(), not String.starts_with?(table, "oban_"), do: table
    tables = Enum.uniq(tables)

    %{rows: rows} =
      Repo.query!(
        "SELECT table_name, column_name FROM information_schema.columns WHERE table_schema = 'public' AND ordinal_position = 1 AND table_name = ANY($1)",
        [tables]
      )

    version = "samen_schema_version"
    snapshot = Path.expand("../priv/samen/schema/v01.json", __DIR__) |> File.read!() |> Jason.decode!()
    rows = [[version, snapshot["tables"][version]["columns"] |> Map.keys() |> Enum.min()] | Enum.reject(rows, &(hd(&1) == version))]

    absent = tables -- Enum.map(rows, &hd/1)
    # created and dropped inside one operation
    assert Enum.sort(absent) == ["aud_event_move_default", "aud_event_move_month"]

    for [table, column] <- rows, name <- [table, column], [_, abbrev] <- [Regex.run(~r/\A([a-z]{3})_/, name)], uniq: true do
      {abbrev, table}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {abbrev, tables} -> {abbrev, Enum.sort(tables)} end)
  end

  describe "what an app cannot reserve" do
    test "a prefix of the kernel's tables, whatever the app says about it" do
      path = scratch!()

      for abbrev <- ~w(aud tnt brl), opts <- [[], [carried_over: true]] do
        assert_raise ArgumentError, ~r/is a prefix of the framework's own tables/, fn -> Allocator.reserve!("acme_tools", abbrev, @app, path, opts) end
      end

      assert rows(path) == %{}
      Allocator.reserve!("acme_tools", "xqd", @app, path)
      assert rows(path) == %{"xqd" => @app}
    end

    test "the default of a suite, or an abbrev kept for a later release, unless the app has the table already" do
      path = scratch!()

      assert_raise ArgumentError, ~r/reserved for the framework's resource Samen.Scopes.Identity.Org/, fn -> Allocator.reserve!("acme_tools", "ido", @app, path) end
      assert_raise ArgumentError, ~r/starts with q/, fn -> Allocator.reserve!("acme_tools", "quo", @app, path) end
      assert rows(path) == %{}

      Allocator.reserve!("acme_tools", "quo", @app, path, carried_over: true)
      Allocator.reserve!("acme_tools", "ido", "AcmeTools.Operator.Org", path, carried_over: true)
      assert rows(path) == %{"quo" => @app, "ido" => "AcmeTools.Operator.Org"}
    end

    test "an abbrev the app has in its registry stays its own" do
      path = scratch!(%{"quo" => @app, "aud" => "AcmeTools.Hr.Audit"})
      before = File.read!(path)
      Allocator.reserve!("acme_tools", "quo", @app, path)
      Allocator.reserve!("acme_tools", "aud", "AcmeTools.Hr.Audit", path)
      assert File.read!(path) == before
      assert_raise ArgumentError, fn -> Allocator.reserve!("acme_tools", "aud", "AcmeTools.Hr.Other", path) end
    end

    test "the allocator proposes none of them to an app" do
      # the first candidate of each owner would be the name
      assert {:ok, "adu"} = Allocator.propose("acme_tools", "App.User.Device", @empty)
      assert {:ok, abbrev} = Allocator.propose("acme_tools", "Quick.User.Order", @empty)
      assert abbrev == "uqo"
      assert {:ok, "auo"} = Allocator.propose("acme_tools", "App.User.Order", @empty)
    end

    test "the command refuses them, and --carried-over is how to state that the table is there" do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      path = scratch!()
      args = ["--host", "acme_tools", "--owner", @app, "--registry", path, "--abbrev"]

      assert_raise Mix.Error, ~r/--carried-over/, fn -> Mix.Tasks.Samen.Abbrev.Reserve.run(args ++ ["quo"]) end
      assert_raise Mix.Error, ~r/framework's own tables/, fn -> Mix.Tasks.Samen.Abbrev.Reserve.run(args ++ ["aud", "--carried-over"]) end
      assert rows(path) == %{}
      Mix.Tasks.Samen.Abbrev.Reserve.run(args ++ ["quo", "--carried-over"])
      assert rows(path) == %{"quo" => @app}
    end
  end

  describe "the framework's own modules" do
    test "a new resource of the framework gets an abbrev that starts with q, and may reserve the one on its list" do
      path = scratch!()
      # the first that no suite has, and the next once another module has that one
      assert {:ok, "q" <> _ = first} = Allocator.propose("samen_core", "Samen.Reports.Saved", @empty)
      refute Map.has_key?(Reserved.load(), first)
      assert {:ok, "q" <> _ = second} = Allocator.propose("samen_core", "Samen.Reports.Saved", put_in(@empty.global[first], "Samen.Reports.Other"))
      assert second > first
      Allocator.reserve!("samen_core", "aud", "Samen.AuditEvent", path)
      assert_raise ArgumentError, fn -> Allocator.reserve!("samen_core", "ach", "Samen.AuditEvent", path) end
    end

    test "a test fixture or a module that only looks like one of the framework is an app's" do
      assert Framework.module?("Samen.Reports.Saved")
      for name <- ["Samen.WebTest.Crm.Deal", "Samen.PrivacyTest.WithSpec", "SamenCore.Support.Thing", "Samenerp.Crm.Deal", "Samen"], do: refute(Framework.module?(name), name)
      assert Framework.refusal("qzz", "Samen.WebTest.Crm.Deal") =~ "starts with q"
    end
  end

  describe "generators" do
    test "an app whose --prefix or --abbrev gives a name of the framework is refused before anything is written" do
      spec = fn prefix, abbrev -> Samen.Gen.App.build_spec(module: "AcmeTools", prefix: prefix, abbrev: abbrev, web: false, target: System.tmp_dir!()) end
      assert :ok = Samen.Gen.App.validate_against!(spec.("xj", "xjz"), %{})
      assert_raise ArgumentError, ~r/--prefix and --abbrev: abbrev "aud"/, fn -> Samen.Gen.App.validate_against!(spec.("xj", "aud"), %{}) end
      assert_raise ArgumentError, ~r/starts with q/, fn -> Samen.Gen.App.validate_against!(spec.("qj", "xjz"), %{}) end
    end

    test "the probes' names avoid them too" do
      # seed 416 is the prefix "qa"
      identity = Samen.Gen.ProbeAbbrev.app_identity("Genframe", [web: false, target: System.tmp_dir!()], %{}, 416)
      refute String.starts_with?(identity.prefix, "q")
      assert identity.abbrev not in Framework.closed()
    end
  end
end
