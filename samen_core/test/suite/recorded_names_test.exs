defmodule Samen.Suite.RecordedNamesTest do
  @moduledoc """
  The names of a framework suite in the version table (`sch_names`, ADR-058), against a scratch database: what a schema step
  records and takes back, what another component of the table sees of it, and when an app refuses to start because its build,
  its config and the database do not name the same tables.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.{Status, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Suite.Names
  alias SamenCore.Support.EmbeddingsDomain
  alias SamenCore.Support.SuiteFixture

  @former "SamenCore.Support.EmbeddingsDomain.Article"
  @current "SamenCore.Support.SuiteFixture.Article"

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

  defmodule Step do
    @behaviour Samen.Schema.Step
    def tables, do: ["samen_schema_version"]
    def meta, do: %{phase: :expand, reversible: true}

    def up(ctx) do
      unless MapSet.member?(ctx.existing, Version.table()), do: Ecto.Migration.execute(Version.create_sql())
      for sql <- Names.record_sql(ctx.component, SuiteFixture), do: Ecto.Migration.execute(sql)
      :ok
    end

    def down(ctx), do: for(sql <- Names.forget_sql(ctx.component, SuiteFixture), do: Ecto.Migration.execute(sql))
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Suite.RecordedNamesTest.Step]
  end

  # stands in for the key store's own component: it knows nothing of names
  defmodule OtherStep do
    @behaviour Samen.Schema.Step
    def tables, do: ["samen_schema_version"]
    def meta, do: %{phase: :expand, reversible: true}

    def up(ctx) do
      unless MapSet.member?(ctx.existing, Version.table()), do: Ecto.Migration.execute(Version.create_sql())
      :ok
    end

    def down(ctx), do: for(sql <- Version.remove_sql(ctx.component), do: Ecto.Migration.execute(sql))
  end

  defmodule Other do
    use Samen.Schema.Component, id: "samen_other", steps: [Samen.Suite.RecordedNamesTest.OtherStep]
  end

  defmodule Kernel1 do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  defmodule Move do
    use Ecto.Migration
    def up, do: Samen.Suite.RecordedNamesTest.Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Suite.RecordedNamesTest.Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule AddOther do
    use Ecto.Migration
    def up, do: Samen.Suite.RecordedNamesTest.Other.up(__MODULE__, repo: Samen.SchemaScratch.Repo)
    def down, do: Samen.Suite.RecordedNamesTest.Other.down(__MODULE__, version: 0, repo: Samen.SchemaScratch.Repo)
  end

  @kernel 20_300_801_000_000
  @other 20_300_802_000_000
  @move 20_300_803_000_000

  setup_all do
    Scratch.start_all!("suitenames")
    :ok
  end

  setup do
    Scratch.reset!()
    SuiteFixture.run!()
    # the version an app needs is here that of its suites alone
    Application.put_env(:samen_core, :host_domains, Application.fetch_env!(:samen_core, :host_domains) -- [Samen.AI.Domain])
    Scratch.migrate(repo(), [{@kernel, Kernel1}])
    repo().query!("INSERT INTO tam_table (tam_table_name, tam_resource) VALUES ('emb_article', $1), ('cpy_company', 'SamenCore.Support.Crm.Company')", [@former])
    :ok
  end

  defp repo, do: Scratch.Repo
  defp move, do: Scratch.migrate(repo(), [{@kernel, Kernel1}, {@move, Move}])
  defp tam, do: Map.new(repo().query!("SELECT tam_table_name, tam_resource FROM tam_table").rows, &List.to_tuple/1)

  defp columns do
    repo().query!("SELECT column_name FROM information_schema.columns WHERE table_name = 'samen_schema_version'").rows |> List.flatten()
  end

  test "a step records the map in its component's row and names the suite's resource in the catalog; down returns both" do
    before = {columns(), tam()}
    assert Version.names(repo(), "samen") == %{}

    move()
    assert Version.names(repo(), "samen") == %{inspect(SuiteFixture) => %{"adopted_from" => inspect(EmbeddingsDomain), "prefixes" => %{"article" => "emb"}}}
    assert tam()["emb_article"] == @current
    assert tam()["cpy_company"] == "SamenCore.Support.Crm.Company"
    assert Samen.Schema.installed(repo()) == 2

    Scratch.migrate(repo(), [{@move, Move}], :down)
    assert {columns(), tam()} == before
    assert Samen.Schema.installed(repo()) == 1
  end

  test "another component in the version table keeps its row and never gets a name, whichever comes first" do
    # first, on a database without the table
    Scratch.reset!()
    Scratch.migrate(repo(), [{@other, AddOther}])
    move()
    assert Version.installed(repo(), "samen_other") == 1
    assert Version.names(repo(), "samen_other") == %{}
    assert map_size(Version.names(repo(), "samen")) == 1

    # it goes, and comes back on a table that has the names column
    Scratch.migrate(repo(), [{@other, AddOther}], :down)
    assert map_size(Version.names(repo(), "samen")) == 1
    Scratch.migrate(repo(), [{@other, AddOther}])
    assert Version.installed(repo(), "samen_other") == 1
    assert {:ok, %{have: 2}} = Status.check(repo())
  end

  test "the column stays while another component has a name in it, and one suite's entry leaves the others alone" do
    move()
    repo().query!(Version.record_names_sql("samen", %{"Samen.Scopes.Example" => %{"adopted_from" => nil, "prefixes" => %{}}}, "0"))
    assert Map.keys(Version.names(repo(), "samen")) == ["Samen.Scopes.Example", inspect(SuiteFixture)]

    for sql <- Version.forget_names_sql("samen", [inspect(SuiteFixture)]), do: repo().query!(sql)
    assert Map.keys(Version.names(repo(), "samen")) == ["Samen.Scopes.Example"]
    assert "sch_names" in columns()
  end

  test "a database that agrees starts; one without a record refuses and names the migration" do
    assert {:error, {:names, %{component: "samen"}} = reason} = Status.check(repo())
    assert Status.describe(reason) =~ "the database has no record of its names"
    assert Status.describe(reason) =~ "D31"
    assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end

    move()
    assert Status.boot_check!(repo()) == :ok
  end

  test "config and recorded map differ: refuses to boot, names both" do
    move()
    repo().query!("UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, $1, '\"dar\"')", [[inspect(SuiteFixture), "prefixes", "article"]])

    error = assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end
    assert error.message =~ ~s(article: the build has "emb", the database recorded "dar")

    repo().query!("UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, $1, '\"Other.Operator\"')", [[inspect(SuiteFixture), "adopted_from"]])
    error = assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end
    assert error.message =~ ~s(adopted_from: the build has "SamenCore.Support.EmbeddingsDomain", the database recorded "Other.Operator")
  end

  test "a build older than the config refuses to boot and says to compile" do
    move()
    configure(SuiteFixture, adopted_from: EmbeddingsDomain, prefixes: [article: "dar"])
    error = assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end
    assert error.message =~ ~s(article: the build has "emb", the config says "dar")
    assert error.message =~ "mix deps.compile samen_core --force"

    # a config that is no map at all is a refusal too, never a crash of the check
    configure(SuiteFixture, adopted_from: EmbeddingsDomain, prefixes: [])
    assert {:error, {:names, %{problems: [problem]}}} = Status.check(repo())
    assert problem =~ "does not name :article"
  end

  test "a resource compiled apart from its domain refuses to boot" do
    defmodule Stale do
      def __samen_suite__, do: %{adopted_from: EmbeddingsDomain, prefixes: %{article: "sfa"}, defaults: [article: "sfa"]}
    end

    defmodule Stale.Article do
      defdelegate spark_dsl_config, to: SuiteFixture.Article
      defdelegate entities(path), to: SuiteFixture.Article
      defdelegate persisted(key, default), to: SuiteFixture.Article
      defdelegate persisted, to: SuiteFixture.Article
      defdelegate fetch_opt(path, key), to: SuiteFixture.Article
    end

    Application.put_env(:samen_core, :host_domains, [Stale])
    assert {:error, {:names, %{problems: problems}}} = Status.check(repo())
    assert Enum.any?(problems, &(&1 =~ ~s(article is compiled with "emb" and its domain with "sfa")))
  end

  test "a suite the app does not list is not checked" do
    Application.put_env(:samen_core, :host_domains, [EmbeddingsDomain])
    assert {:ok, %{have: 1}} = Status.check(repo())
  end

  test "names that cannot be read are never in order" do
    defmodule HalfBroken do
      def query!(sql, params \\ [])
      def query!("SELECT to_regclass" <> _, _params), do: %{rows: [["samen_schema_version"]]}
      def query!("SELECT sch_version" <> _, _params), do: %{rows: [[1]]}
      def query!(_sql, _params), do: raise(DBConnection.ConnectionError, "secret-value-in-the-message")
    end

    assert {:error, {:unreadable, DBConnection.ConnectionError}} = Status.check(HalfBroken)
  end

  test "the status report shows each suite, with what disagrees" do
    out = repo() |> Status.dry_run(app_role: Scratch.role()) |> Status.format() |> Enum.join("\n")
    assert out =~ "names of SamenCore.Support.SuiteFixture: adopted from SamenCore.Support.EmbeddingsDomain, not in agreement"
    assert out =~ "the database has no record of its names"

    move()
    out = repo() |> Status.dry_run(app_role: Scratch.role()) |> Status.format() |> Enum.join("\n")
    assert out =~ "adopted from SamenCore.Support.EmbeddingsDomain, recorded in this database"
    refute out =~ "not in agreement"
  end
end
