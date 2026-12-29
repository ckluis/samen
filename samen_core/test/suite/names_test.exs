defmodule Samen.Suite.NamesTest do
  @moduledoc """
  The names of a framework suite in an app (`Samen.Suite.Names`, ADR-058): the map in the config, who may use an abbrev, and what
  a stored module name means. The suite is
  `SamenCore.Support.SuiteFixture`, adopted from `SamenCore.Support.EmbeddingsDomain`; both read the table `emb_article`.
  """
  use ExUnit.Case, async: false

  alias Samen.AbbrevRegistry
  alias Samen.Suite.{Names, Reserved}
  alias SamenCore.Support.EmbeddingsDomain
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.SuiteFixture

  @defaults [org: "ido", api_key: "key"]

  defp configure(suite, config) do
    before = Application.fetch_env(:samen_core, suite)
    Application.put_env(:samen_core, suite, config)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:samen_core, suite, value)
        :error -> Application.delete_env(:samen_core, suite)
      end
    end)
  end

  describe "the map in the config" do
    test "a new app configures nothing and gets the declared abbrevs" do
      assert Names.entry!(Samen.Scopes.Identity, @defaults, []) == %{adopted_from: nil, prefixes: %{org: "ido", api_key: "key"}}
    end

    test "an app that has the tables gets the abbrevs it wrote" do
      config = [adopted_from: Demo.Identity, prefixes: [org: "doo", api_key: "dok"]]
      assert Names.entry!(Samen.Scopes.Identity, @defaults, config) == %{adopted_from: Demo.Identity, prefixes: %{org: "doo", api_key: "dok"}}
    end

    test "a new app gives a resource another name, and the others keep the declared one" do
      assert Names.entry!(Samen.Scopes.Identity, @defaults, prefixes: [org: "aio"]) == %{adopted_from: nil, prefixes: %{org: "aio", api_key: "key"}}
    end

    test "the history of a resource has an abbrev of its own: the one the map gives it, else the reserved one" do
      page = MovedSuites.Cms.Page
      assert Names.abbrev_of(Module.concat(page, Version)) == "cpv"
      assert Names.abbrev_of(page) == "cpg"
      assert Names.resource_module(MovedSuites.Cms, :page_version) == Module.concat(page, Version)
      assert Names.abbrev_of(Samen.Scopes.Cms.Page.Version) == "qao"

      configure(Samen.Scopes.Cms, prefixes: [page_version: "zzv"])
      assert Names.abbrev_of(Samen.Scopes.Cms.Page.Version) == "zzv"
      assert Names.abbrev_of(Samen.Scopes.Cms.Post.Version) == "qap"
      # CONTROL: an app's own module takes its abbrev from the registry alone
      assert Names.abbrev_of(Demo.CmsScope.Page.Version) == nil
    end

    test "a map that leaves a resource out is refused, and the error prints the block from the registry" do
      error =
        assert_raise ArgumentError, fn ->
          Names.entry!(Samen.Scopes.Identity, @defaults ++ [nobody: "zzz"], adopted_from: Demo.Identity, prefixes: [org: "ido"])
        end

      assert error.message =~ "does not name :api_key, :nobody"
      assert error.message =~ "config :samen_core, Samen.Scopes.Identity,\n  adopted_from: Demo.Identity,"
      assert error.message =~ ~s(org: "ido")
      assert error.message =~ ~s(api_key: "key")
      assert error.message =~ ~s(nobody: "???" # the registry has no abbrev for Demo.Identity.Nobody)
    end

    test "each other wrong map is refused with its reason" do
      whole = [org: "doo", api_key: "dok"]

      for {config, reason} <- [
            {[prefixes: [team: "dte"]], "has no resource :team"},
            {[prefixes: [org: "DOO"]], "3 lowercase letters"},
            {[prefixes: [org: "key"]], "is used once"},
            {[adopted_from: "Demo.Identity", prefixes: whole], "is the app's own module"},
            {[adopted_from: Demo.Identity, prefixes: whole ++ [team: "dte"]], "has no resource :team"},
            {[adopted_from: Demo.Identity, prefixes: [org: "doo", api_key: "doo"]], "is used once"},
            {[adopted_from: Demo.Identity, prefixes: [org: "doo", api_key: "DOK"]], "3 lowercase letters"},
            {[adopted_from: Demo.Identity, prefixes: %{org: "doo"}], "is a keyword list"},
            {[adopted: Demo.Identity], "takes `adopted_from:`, `prefixes:` and `json_api:` only"}
          ] do
        error = assert_raise ArgumentError, fn -> Names.entry!(Samen.Scopes.Identity, @defaults, config) end
        assert error.message =~ reason
      end
    end

    test "an app that had the suite twice names both sets" do
      first = [adopted_from: Demo.Billing, prefixes: [org: "doo", api_key: "dok"]]
      config = first ++ [merged_from: Demo.Operator, merged_prefixes: [org: "dpo", api_key: "dpk"]]

      assert Names.entry!(Samen.Scopes.Identity, @defaults, config) == %{
               adopted_from: Demo.Billing,
               prefixes: %{org: "doo", api_key: "dok"},
               merged_from: Demo.Operator,
               merged_prefixes: %{org: "dpo", api_key: "dpk"}
             }

      for {config, reason} <- [
            {[merged_from: Demo.Operator, merged_prefixes: [org: "dpo", api_key: "dpk"]], "`merged_from:` needs `adopted_from:`"},
            {first ++ [merged_from: Demo.Operator], "does not name :org, :api_key"},
            {first ++ [merged_prefixes: [org: "dpo", api_key: "dpk"]], "`merged_prefixes:` needs `merged_from:`"},
            {first ++ [merged_from: Demo.Operator, merged_prefixes: [org: "dpo", api_key: "dok"]], "both have: dok"},
            {first ++ [merged_from: Demo.Billing, merged_prefixes: [org: "dpo", api_key: "dpk"]], "both have: Demo.Billing"}
          ] do
        error = assert_raise ArgumentError, fn -> Names.entry!(Samen.Scopes.Identity, @defaults, config) end
        assert error.message =~ reason
      end
    end

    test "the fixture is compiled with the app's names, on the app's table" do
      assert SuiteFixture.__samen_suite__() == %{adopted_from: EmbeddingsDomain, prefixes: %{article: "emb"}, defaults: [article: "sfa"], linked: []}
      assert Samen.Catalog.table_name(SuiteFixture.Article) == Samen.Catalog.table_name(EmbeddingsDomain.Article)
      assert Enum.map(Samen.Catalog.fields(SuiteFixture.Article), & &1.column_name) == Enum.map(Samen.Catalog.fields(EmbeddingsDomain.Article), & &1.column_name)
    end
  end

  describe "who may use an abbrev" do
    # the compile error of a resource named `module` on `abbrev`, or :compiled
    defp compile(module, abbrev) do
      Code.compile_string("""
      defmodule #{inspect(module)} do
        use Samen.Resource, otp_app: :samen_core, domain: nil, data_layer: AshPostgres.DataLayer, abbrev: "#{abbrev}"

        postgres do
          table("#{abbrev}_scratch")
          repo(SamenCore.TestRepo)
        end
      end
      """)

      :compiled
    rescue
      e in CompileError -> e.description
    after
      :code.purge(module)
      :code.delete(module)
    end

    test "a framework resource on an abbrev owned by an unrelated module is refused; on the mapped one it compiles" do
      suite = Samen.Suite.NamesTest.Mapped
      article = Module.concat(suite, Article)

      configure(suite, adopted_from: EmbeddingsDomain, prefixes: [article: "emb"])
      assert compile(article, "emb") == :compiled

      # `cpy` belongs to SamenCore.Support.Crm.Company: naming it in the map does not hand it over
      configure(suite, adopted_from: EmbeddingsDomain, prefixes: [article: "cpy"])
      reason = compile(article, "cpy")
      assert reason =~ "registered to SamenCore.Support.Crm.Company"
      assert reason =~ "the abbrev registered to SamenCore.Support.EmbeddingsDomain.Article and no other"

      # the abbrev of the former module, used by a resource the map gives another one
      assert compile(article, "emb") =~ "is registered to SamenCore.Support.EmbeddingsDomain.Article"
    end

    test "an app's own module never takes another module's abbrev through a map" do
      configure(MyShop.Stock, adopted_from: EmbeddingsDomain, prefixes: [article: "emb"])
      assert compile(MyShop.Stock.Article, "emb") =~ "is registered to SamenCore.Support.EmbeddingsDomain.Article"
    end

    test "a reserved abbrev is its framework resource's in a new app, and nobody's in an app that adopts" do
      registry = AbbrevRegistry.load()
      assert registry["ido"] == "Demo.Identity.Org"

      assert AbbrevRegistry.authorize("ido", Samen.Scopes.Identity.Org) == :ok
      assert {:error, _} = AbbrevRegistry.authorize("ido", Samen.Scopes.Identity.User)
      assert {:error, _} = AbbrevRegistry.authorize("ido", Samen.Scopes.Identity)
      assert {:error, _} = AbbrevRegistry.authorize("ido", Samen)

      # the default name of a table the app has under another name: using it would start an empty table
      configure(Samen.Scopes.Identity, adopted_from: Driftwood.Operator, prefixes: [org: "ido"])
      assert {:error, reason} = AbbrevRegistry.authorize("ido", Samen.Scopes.Identity.Org)
      assert reason =~ "registered to Driftwood.Operator.Org"
    end

    test "the committed reserved abbrevs equal the declared defaults, and the registry holds each of them" do
      assert Reserved.load() == Reserved.expected()
      assert File.read!(Path.expand("../../priv/samen/reserved_abbrevs.json", __DIR__)) == Reserved.encode()
      # every suite the schema moves is in the file, and no two of them share an abbrev
      suites = for step <- Samen.Schema.steps(), function_exported?(step, :suites, 0), {_group, suite} <- step.suites(), do: suite
      suites = Enum.uniq(suites)
      assert Samen.Scopes.Work in suites and Samen.Scopes.Identity in suites
      assert map_size(Reserved.load()) == suites |> Enum.map(&map_size(&1.default_abbrevs())) |> Enum.sum()

      registry = AbbrevRegistry.load()
      for {abbrev, _module} <- Reserved.load(), do: assert(Map.has_key?(registry, abbrev), "#{abbrev} is free for another resource to take")
    end
  end

  describe "what an object key means" do
    test "a resource that moved keeps the key of its former module; before the move, and in an app without the suite, it has its own" do
      assert Samen.ObjectKey.key_for(SamenCore.Support.SuiteFixture.Article) == "suite_fixture.article"
      SuiteFixture.run!()
      assert Samen.ObjectKey.key_for(SamenCore.Support.SuiteFixture.Article) == "embeddings_domain.article"
      assert Samen.ObjectKey.key_for(SamenCore.Support.EmbeddingsDomain.Article) == "embeddings_domain.article"
      assert Samen.ObjectKey.key_for(Demo.SupportScope.Ticket) == "support_scope.ticket"
    end

    test "a listed suite is found by its last segment, and only its own resources" do
      assert Names.resolve_key("SuiteFixture", "Article") == :error
      SuiteFixture.run!()
      assert Names.resolve_key("SuiteFixture", "Article") == {:ok, SamenCore.Support.SuiteFixture.Article}
      assert Names.resolve_key("SuiteFixture", "NoSuchThing#{System.unique_integer([:positive])}") == :error
      assert Names.resolve_key("Fixture", "Article") == :error

      # an app with no module of its own for the scope: a tag's subject is the suite's resource
      Samen.TestSandbox.shared!(SamenCore.TestRepo)
      check = &Samen.Policy.SubjectInOrg.subject_in_org(Some.App.Tags.Tagging, &1, Ecto.UUID.generate(), Ecto.UUID.generate())
      refute check.("suite_fixture.article") == {:error, :unknown_subject_key}
      assert check.("others.article") == {:error, :unknown_subject_key}
      Application.put_env(:samen_core, :host_domains, [])
      assert check.("suite_fixture.article") == {:error, :unknown_subject_key}
    end

    test "the module of a former domain is the suite" do
      assert Names.current(SamenCore.Support.EmbeddingsDomain) == SamenCore.Support.EmbeddingsDomain
      SuiteFixture.run!()
      assert Names.current(SamenCore.Support.EmbeddingsDomain) == SamenCore.Support.SuiteFixture
      assert Names.current(SamenCore.Support.EmbeddingsDomain.Article) == SamenCore.Support.SuiteFixture.Article
      assert Names.current(SamenCore.Support.EmbeddingsDomain.Other) == SamenCore.Support.EmbeddingsDomain.Other
    end

    test "a domain serves its own resources and those of the suite adopted from it, and no other domain does" do
      assert Names.domains(EmbeddingsDomain) == [EmbeddingsDomain]
      SuiteFixture.run!()
      assert Names.domains(EmbeddingsDomain) == [EmbeddingsDomain, SuiteFixture]
      assert Names.domains(SamenCore.Support.Crm) == [SamenCore.Support.Crm]
      assert Names.domains(SuiteFixture) == [SuiteFixture]
    end

    test "in a new app a listed domain answers for the framework's: its own resource first, then the listed suite that has the name" do
      assert Samen.Scopes.Identity.__samen_suite__().adopted_from == nil
      MovedSuites.run!([EmbeddingsDomain, Samen.Scopes.Identity])
      assert Names.resource(EmbeddingsDomain, Session) == Samen.Scopes.Identity.Session
      assert Names.resource(EmbeddingsDomain, Article) == EmbeddingsDomain.Article

      # a name no suite has, one of a suite the app does not list, and a namespace that is no domain of the app
      assert Names.resource(EmbeddingsDomain, Invoice) == Module.concat(EmbeddingsDomain, Invoice)
      assert Names.resource(EmbeddingsDomain, Notification) == Module.concat(EmbeddingsDomain, Notification)
      assert Names.resource(Some.Other, Session) == Some.Other.Session

      # the pages of a domain list its own records only
      assert Names.domains(EmbeddingsDomain) == [EmbeddingsDomain]
    end

    test "a domain's own resource comes before the suite's of the same name" do
      MovedSuites.run!([EmbeddingsDomain, Samen.Scopes.Identity, MovedSuites.Identity])
      assert Names.resource(MovedSuites.Identity, User) == MovedSuites.Identity.User
      assert Names.resource(EmbeddingsDomain, User) == Samen.Scopes.Identity.User
    end

    test "a suite adopted from another namespace answers for that one only" do
      MovedSuites.run!([EmbeddingsDomain, MovedSuites.Identity])
      assert Names.resource(Driftwood.Operator, Session) == MovedSuites.Identity.Session
      assert Names.resource(EmbeddingsDomain, Session) == Module.concat(EmbeddingsDomain, Session)
    end

    test "a namespace and a name are modules: a text is refused on either side" do
      SuiteFixture.run!()
      assert Names.resource(EmbeddingsDomain, Article) == SuiteFixture.Article
      # `apply/3`, because the compiler refuses the call as well
      assert_raise FunctionClauseError, fn -> apply(Names, :resource, [EmbeddingsDomain, "Article"]) end
      assert_raise FunctionClauseError, fn -> apply(Names, :resource, ["SamenCore.Support.EmbeddingsDomain", Article]) end
    end
  end

  describe "what a stored name means" do
    @former "SamenCore.Support.EmbeddingsDomain.Article"
    @current "SamenCore.Support.SuiteFixture.Article"

    test "while the suite runs, the former module is the suite's resource" do
      SuiteFixture.run!()

      assert Names.suites() == [SuiteFixture]
      assert Names.current(EmbeddingsDomain.Article) == SuiteFixture.Article
      assert Names.current_name(@former) == @current
      assert Names.current_name("Elixir." <> @former) == @current
      assert Names.resolve(@former) == {:ok, SuiteFixture.Article}
      assert Names.names_of(SuiteFixture.Article) == [@current, @former]
      assert Names.names_of(@former) == [@current, @former]
    end

    test "both former modules of a suite the app had twice are the suite's resource, and a domain that held more is the suite its tables stayed with" do
      # two suites: one whose tables stayed with Driftwood.Operator, and one that merged its second set from there
      for suites <- [[MovedSuites.Book, MovedSuites.Identity], [MovedSuites.Identity, MovedSuites.Book]] do
        MovedSuites.run!(suites)
        assert Names.current(Driftwood.Billing.Plan) == MovedSuites.Book.Plan
        assert Names.current(Driftwood.Operator.Plan) == MovedSuites.Book.Plan
        assert Names.current(Driftwood.Operator.Session) == MovedSuites.Identity.Session
        assert Names.current(Driftwood.Billing) == MovedSuites.Book
        assert Names.current(Driftwood.Operator) == MovedSuites.Identity
        assert Enum.sort(Names.domains(Driftwood.Operator)) == [Driftwood.Operator, MovedSuites.Book, MovedSuites.Identity]
        assert Names.domains(Driftwood.Billing) == [Driftwood.Billing, MovedSuites.Book]
      end
    end

    test "every other name is itself, and a suite the app does not list renames nothing" do
      assert Names.current(EmbeddingsDomain.Article) == EmbeddingsDomain.Article
      assert Names.names_of(@former) == [@former]
      assert Names.resolve(@former) == {:ok, EmbeddingsDomain.Article}

      SuiteFixture.run!()
      assert Names.current(SamenCore.Support.Crm.Company) == SamenCore.Support.Crm.Company
      assert Names.names_of(SamenCore.Support.Crm.Company) == ["SamenCore.Support.Crm.Company"]
      assert Names.current_name("SamenCore.Support.EmbeddingsDomain.Other") == "SamenCore.Support.EmbeddingsDomain.Other"
    end

    test "a name that is no loaded module is an error, and text from a row creates no atom" do
      name = "Nobody.Wrote#{System.unique_integer([:positive])}"
      assert Names.resolve(name) == :error
      assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> name) end
      assert Names.resolve(nil) == :error
    end
  end
end
