defmodule SamenCore.Support.SuiteFixture do
  @moduledoc """
  Kernel test fixture: a framework suite (`Samen.Suite`, ADR-058) that took over the tables of a domain of the app.

  `SamenCore.Support.EmbeddingsDomain` plays the app's former domain. The suite's `Article` reads the same table,
  `emb_article`, through the names map in `config/config.exs`; a new app would get the abbrev `sfa`. Registered in no config:
  a test that wants the suite running lists it with `run!/0`.
  """
  use Ash.Domain, validate_config_inclusion?: false
  use Samen.Suite, resources: [article: "sfa"]

  resources do
    resource(SamenCore.Support.SuiteFixture.Article)
  end

  # a key of its own: under the module's name is the names map of `config/config.exs`, which the tests after this one read
  @stands_for :suite_fixture_stands_for

  @doc "The suite it stands in for, when a test says so (`stand_for!/1`)."
  def __samen_suite_id__, do: Application.get_env(:samen_core, @stands_for)

  @doc "Lists the suite, as the one with this id of `Samen.Suites`."
  def stand_for!(id) do
    run!()
    Application.put_env(:samen_core, @stands_for, id)
    ExUnit.Callbacks.on_exit({__MODULE__, :stand}, fn -> Application.delete_env(:samen_core, @stands_for) end)
  end

  @doc "List the suite in this app's domains until the test ends."
  def run! do
    before = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, before ++ [__MODULE__])
    ExUnit.Callbacks.on_exit({__MODULE__, :run}, fn -> Application.put_env(:samen_core, :host_domains, before) end)
  end
end

defmodule SamenCore.Support.SuiteFixture.Compiled do
  @moduledoc "The abbrev of a role as a literal, the way a suite's domain hands it to its blueprint."
  defmacro resource(role) do
    prefix = Samen.Suite.Names.compile!(__CALLER__, SamenCore.Support.SuiteFixture, article: "sfa").prefixes[role]

    quote do
      use Samen.Resource,
        otp_app: :samen_core,
        domain: SamenCore.Support.SuiteFixture,
        data_layer: AshPostgres.DataLayer,
        abbrev: unquote(prefix),
        embeddable: [:body]

      postgres do
        table(unquote("#{prefix}_article"))
        repo(SamenCore.TestRepo)
      end
    end
  end
end

defmodule SamenCore.Support.SuiteFixture.Article do
  @moduledoc "The suite's resource: the same shape as `SamenCore.Support.EmbeddingsDomain.Article`, on the same table."
  require SamenCore.Support.SuiteFixture.Compiled
  SamenCore.Support.SuiteFixture.Compiled.resource(:article)

  attributes do
    attribute(:title, :string, public?: true)
    attribute(:body, :string, public?: true)
  end

  actions do
    defaults([:read, :destroy, create: :*, update: :*])
  end

  changes do
    change(Samen.Automation.EventCapture)
  end
end
