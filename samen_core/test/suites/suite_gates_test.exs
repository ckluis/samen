defmodule Samen.Suites.SuiteGatesTest.Row do
  @moduledoc false
  use Ash.Resource, domain: Samen.Suites.SuiteGatesTest.Rows, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer], extensions: [AshJsonApi.Resource]

  json_api do
    type("gated_row")

    routes do
      base("/gated_rows")
      index(:read)
    end
  end

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:read])
  end

  policies do
    policy Samen.Policy.ApiKeyScopeRefused do
      forbid_if(always())
    end

    policy Samen.Policy.SuiteOff do
      forbid_if(always())
    end

    policy always() do
      authorize_if(always())
    end
  end
end

defmodule Samen.Suites.SuiteGatesTest.Late do
  @moduledoc false
  use Ash.Resource, domain: Samen.Suites.SuiteGatesTest.Rows, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer]

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    defaults([:read])
  end

  policies do
    bypass actor_attribute_equals(:role, :owner) do
      authorize_if(always())
    end

    policy Samen.Policy.SuiteOff do
      forbid_if(always())
    end
  end
end

defmodule Samen.Suites.SuiteGatesTest.Rows do
  @moduledoc "Stands in for the framework's Docs."
  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]

  resources do
    resource(Samen.Suites.SuiteGatesTest.Row)
    resource(Samen.Suites.SuiteGatesTest.Late)
  end

  def __samen_suite_id__, do: :docs
end

defmodule Samen.Suites.SuiteGatesTest.Plain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Samen.Suites.SuiteGatesTest.Plain.Row)
  end
end

defmodule Samen.Suites.SuiteGatesTest.Plain.Row do
  @moduledoc false
  use Ash.Resource, domain: Samen.Suites.SuiteGatesTest.Plain, data_layer: Ash.DataLayer.Ets

  attributes do
    uuid_primary_key(:id)
  end
end

defmodule Samen.Suites.SuiteGatesTest.Api do
  @moduledoc false
  use AshJsonApi.Router, domains: [Samen.Suites.SuiteGatesTest.Rows]
end

defmodule Samen.Suites.SuiteGatesTest.Endpoint do
  @moduledoc false
  use Plug.Builder
  alias Samen.Api.SuiteGate
  plug(:accept)
  plug(SuiteGate, router: Samen.Suites.SuiteGatesTest.Api)
  plug(Samen.Suites.SuiteGatesTest.Api)
  def accept(conn, _opts), do: conn
end

defmodule Samen.Suites.SuiteGatesTest.BareEndpoint do
  @moduledoc false
  use Plug.Builder
  plug(Samen.Api.UnsupportedFilter, router: Samen.Suites.SuiteGatesTest.Api)
  plug(Samen.Suites.SuiteGatesTest.Api)
end

defmodule Samen.Suites.SuiteGatesTest do
  @moduledoc """
  `mix samen.verify.suite_gates`: what serves a suite and does not ask whether it is on is named, with what to write. Its pages are proven in
  `samen_web/test/samen/web/suite_gate_test.exs`.
  """
  use ExUnit.Case, async: true

  alias Samen.Automation.Action
  alias Samen.Lint.{ModuleSource, SuiteGates}
  alias Samen.Suites.SuiteGatesTest.{Api, BareEndpoint, Endpoint, Late, Row, Rows}

  defmodule Job do
    @moduledoc false
    use Oban.Worker

    @impl true
    def perform(_job), do: :ok
  end

  defmodule NoSuite do
    @moduledoc false
    def suite, do: :crn
  end

  test "RED: a resource whose policy for the suite is missing or not the first is named; CONTROL: behind the API key's policy it is right" do
    assert {2, [late]} = SuiteGates.resources([Rows], &(&1 in [Row, Late]))
    assert late =~ inspect(Late) and late =~ "Samen.Policy.SuiteOff"
    assert {1, [_missing]} = SuiteGates.resources([Samen.Suites.SuiteGatesTest.Plain], fn _resource -> true end)
  end

  test "RED: an API router that serves a suite behind no plug is named; CONTROL: with the plug, and one that serves no suite" do
    assert {1, [bare]} = SuiteGates.api([Api, BareEndpoint])
    assert bare =~ "serves :docs" and bare =~ "plug Samen.Api.SuiteGate, router: #{inspect(Api)}"
    assert SuiteGates.api([Api, BareEndpoint, Endpoint]) == {1, []}
    assert SuiteGates.api([BareEndpoint, Endpoint]) == {0, []}
  end

  test "RED: a worker in no list, one that is gone and one in both are named; CONTROL: the framework's are all there" do
    modules = ModuleSource.app_modules(:samen_core)
    assert {count, []} = SuiteGates.workers(modules)
    assert count > 25
    assert {_, [new]} = SuiteGates.workers([Job | modules])
    assert new =~ "#{inspect(Job)} names no suite"

    known = Samen.Suites.Plan.workers()
    assert {_, [gone]} = SuiteGates.workers(modules, Map.put(known, :docs, [Row]))
    assert gone =~ "#{inspect(Row)} is listed as a worker of the framework, and is none"
    assert {_, [both]} = SuiteGates.workers(modules, Map.put(known, :docs, [Samen.Retention.SweepWorker]))
    assert both =~ "Samen.Retention.SweepWorker" and both =~ "as one of none"
  end

  test "RED: an action of the framework without a suite is named, and one of the app that names a wrong one; CONTROL: the app may name none" do
    assert {11, []} = SuiteGates.actions()
    assert {12, [silent]} = SuiteGates.actions(Map.put(Action.registry(), "row", Samen.Retention.SweepWorker))
    assert silent =~ "the action row (Samen.Retention.SweepWorker) names no suite"
    assert {11, [wrong]} = SuiteGates.actions(Map.merge(Action.registry(), %{"wrong" => NoSuite, "own" => Job}))
    assert wrong =~ "names :crn, which is no suite"
  end
end
