defmodule Samen.Suite.IdentityTest do
  @moduledoc """
  Identity as a suite of the framework (`Samen.Scopes.Identity`, ADR-058), without a database: which module a name means, what the
  suite publishes, and that one function alone builds the name of an Identity module. What it does with the rows of a deployed app is
  in `Samen.Schema.IdentityMoveTest`.
  """
  use ExUnit.Case, async: false

  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.Identity, as: Suite

  @names [Org, User, Membership, Role, ApiKey, Invitation, Credential, AuthToken, Session, UserIdentity, LoginFailure]
  @root Path.expand("../../..", __DIR__)

  describe "which module a namespace means" do
    test "the suite's, once the app lists it: in a command, in the operator plane and for every resource of the scope" do
      MovedSuites.run!([Suite])
      for name <- @names, do: assert(Names.resource(Driftwood.Operator, name) == Module.concat(Suite, name))

      mods = Samen.Identity.AccountCommand.mods(Driftwood.Operator, SamenCore.TestRepo)
      assert mods.credential == Suite.Credential
      assert Map.values(Map.delete(mods, :repo)) |> Enum.all?(&(&1 |> Module.split() |> Enum.drop(-1) |> Module.concat() == Suite))

      before = Application.get_env(:samen_core, :operator_plane)
      Application.put_env(:samen_core, :operator_plane, org: Driftwood.Operator.Org, plan: Driftwood.Operator.Plan)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, :operator_plane, before), else: Application.delete_env(:samen_core, :operator_plane) end)
      assert Samen.OperatorPlane.resources() == %{org: Suite.Org, plan: Driftwood.Operator.Plan}

      # another namespace of the same app is its own
      assert Names.resource(Driftwood.Freight, Org) == Driftwood.Freight.Org
    end

    test "a framework module is never answered to an app that does not list the suite" do
      for name <- @names do
        assert Names.resource(Driftwood.Operator, name) == Module.concat(Driftwood.Operator, name)
        assert Names.resource(MyShop.Identity, name) == Module.concat(MyShop.Identity, name)
      end

      assert Samen.Identity.AccountCommand.mods(Driftwood.Operator, SamenCore.TestRepo).credential == Driftwood.Operator.Credential
    end
  end

  # `Module.concat(<a variable>, <Identity resource>)`, also as a pipe
  defp built_by_hand(source) do
    names = Enum.map_join(@names, "|", &inspect/1)

    Regex.scan(~r/Module\.concat\((?:[a-z_.]+,\s*)?(?:#{names})\)/, source) |> List.flatten()
  end

  test "no file builds an Identity module name except the names module" do
    # the mount form names the modules it defines, and the fleet has a Credential of its own
    own = ~w(samen_core/lib/samen/scopes/identity.ex samen_core/lib/samen/fleet/scope.ex samen_core/lib/samen/fleet/registry.ex)
    files = for app <- ~w(samen_core samen_web demo driftwood pawchart), do: Path.wildcard("#{@root}/#{app}/lib/**/*.ex")
    files = List.flatten([files, Path.wildcard("#{@root}/samen_core/priv/templates/*.eex")])
    assert length(files) > 1_000

    found = for file <- files, path = Path.relative_to(file, @root), path not in own, call <- built_by_hand(File.read!(file)), do: {path, call}
    assert found == []

    # POSITIVE CONTROL: the form is found where it belongs, and as a pipe
    assert length(built_by_hand(File.read!("#{@root}/samen_core/lib/samen/scopes/identity.ex"))) == length(@names)
    assert built_by_hand("namespace |> Module.concat(Session)") == ["Module.concat(Session)"]
    assert built_by_hand("Module.concat(mount.namespace, User)") == ["Module.concat(mount.namespace, User)"]
  end

  describe "the API" do
    defp published(domain) do
      for module <- Ash.Domain.Info.resources(domain), AshJsonApi.Resource in Spark.extensions(module), do: module |> Module.split() |> List.last()
    end

    test "an app that asks for it gets organisations, users and memberships, and nothing that signs in" do
      assert Enum.sort(published(Suite)) == ["Membership", "Org", "User"]
      # the router asks the domain first, then each resource
      assert Suite.json_api_match_route("GET", ["users"]) == :error
    end

    test "an app that does not ask for it gets none" do
      assert published(Samen.Scopes.Identity) == []
      refute function_exported?(Samen.Scopes.Identity, :json_api_match_route, 2)
    end

    # the message of the suite `name` compiled with `config`, or :compiled
    defp compile(name, blueprint, config) do
      Application.put_env(:samen_core, name, config)

      Code.compile_string("""
      defmodule #{inspect(name)} do
        use Ash.Domain, validate_config_inclusion?: false
        use Samen.Suite, blueprint: #{inspect(blueprint)}, resources: []
      end
      """)

      :compiled
    rescue
      error in ArgumentError -> error.message
    after
      Application.delete_env(:samen_core, name)
      :code.purge(name)
      :code.delete(name)
    end

    test "a suite without an API, and a value that is no answer, are refused" do
      name = Samen.Suite.IdentityTest.Published
      assert compile(name, Samen.Approvals.Blueprint, json_api: true) =~ "has no API: remove `json_api:`"
      assert compile(name, nil, json_api: true) =~ "has no API: remove `json_api:`"
      assert compile(name, Samen.Scopes.Identity.Blueprint, json_api: "yes") =~ "`json_api:` is true or false, got: \"yes\""

      # POSITIVE CONTROL
      assert compile(name, Samen.Scopes.Identity.Blueprint, json_api: true) == :compiled
      assert compile(name, Samen.Approvals.Blueprint, json_api: false) == :compiled
    end
  end
end
