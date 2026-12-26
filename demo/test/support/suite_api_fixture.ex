defmodule Demo.SuiteApiFixture.Support do
  @moduledoc "Test-support domain that stands in for the framework's Support suite, with routes of its own (`Samen.Suites`)."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.SuiteApiFixture.Case)
  end

  def __samen_suite_id__, do: :support
  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "suitefx"
end

defmodule Demo.SuiteApiFixture.Own do
  @moduledoc "Test-support domain of the app's own, with a relationship into `Demo.SuiteApiFixture.Support`."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Demo.SuiteApiFixture.Book)
  end

  @doc "The scope family of this domain's resources."
  def samen_api_family, do: "suitefx"
end

defmodule Demo.SuiteApiFixture.Case do
  @moduledoc "A record of the suite. Its table is made by the test."
  use Ash.Resource, domain: Demo.SuiteApiFixture.Support, data_layer: AshPostgres.DataLayer, authorizers: [Ash.Policy.Authorizer], extensions: [Demo.ScopeFixture.Ext, AshJsonApi.Resource]

  postgres do
    table("suitefx_case")
    repo(Demo.Repo)
  end

  json_api do
    derive_filter?(false)
    type("fx_case")
    show_fields([:id])

    routes do
      base("/cases")
      index(:read)
      get(:read)
    end
  end

  attributes do
    uuid_primary_key(:id, public?: true)
    attribute(:book_id, :uuid, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    # what the framework puts on every resource of a suite
    policy Samen.Policy.SuiteOff do
      forbid_if(always())
    end

    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.SuiteApiFixture.Book do
  @moduledoc "A record of the app. Its table is made by the test."
  use Ash.Resource, domain: Demo.SuiteApiFixture.Own, data_layer: AshPostgres.DataLayer, authorizers: [Ash.Policy.Authorizer], extensions: [Demo.ScopeFixture.Ext, AshJsonApi.Resource]

  postgres do
    table("suitefx_book")
    repo(Demo.Repo)
  end

  json_api do
    derive_filter?(false)
    type("fx_book")
    show_fields([:id, :cases])

    routes do
      base("/books")
      index(:read)
      related(:cases, :read)
    end
  end

  attributes do
    uuid_primary_key(:id, public?: true)
  end

  relationships do
    has_many(:cases, Demo.SuiteApiFixture.Case, destination_attribute: :book_id, public?: true)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy action_type(:read) do
      authorize_if(always())
    end
  end
end

defmodule Demo.SuiteApiFixture.Router do
  @moduledoc "The JSON:API router over both domains."
  use AshJsonApi.Router, domains: [Demo.SuiteApiFixture.Support, Demo.SuiteApiFixture.Own], prefix: "/suitefx"
end

defmodule Demo.SuiteApiFixture.Endpoint do
  @moduledoc "An app's API endpoint, without the plug that reads the key: the test sets the actor."
  use Plug.Builder
  plug(Samen.Api.Help.ErrorHints, router: Demo.SuiteApiFixture.Router)
  plug(Samen.Api.SuiteGate, router: Demo.SuiteApiFixture.Router)
  plug(Samen.Api.UnsupportedFilter, router: Demo.SuiteApiFixture.Router)
  plug(Demo.SuiteApiFixture.Router)
end
