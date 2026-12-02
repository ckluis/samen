defmodule Demo.McpHardeningTest do
  @moduledoc """
  The edges of the generated MCP tools: the cached vocabulary follows a resource route change and leaves one term per
  router; a resource that is multitenant is read for the caller's organization or has no tool; schemas carry default
  bounds that validation enforces.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.{Call, Schema, Tools}

  @route Demo.McpRoute.Router
  @mcp_fixture Demo.McpFixture.Router

  defp actor_for(org) do
    {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
    api_get("/orgs", raw).private.samen_api_actor
  end

  defp terms_of(router) do
    for {key, _} <- :persistent_term.get(), is_tuple(key), tuple_size(key) >= 2, elem(key, 0) == Tools, elem(key, 1) == router, do: key
  end

  defp compile_routes(suffix, routes) do
    source = """
    defmodule Demo.McpCache#{suffix}.Domain do
      use Ash.Domain, validate_config_inclusion?: false, extensions: [AshJsonApi.Domain]
      resources do
        resource(Demo.McpCache#{suffix}.Item)
      end
    end

    defmodule Demo.McpCache#{suffix}.Item do
      use Ash.Resource, domain: Demo.McpCache#{suffix}.Domain, data_layer: Ash.DataLayer.Ets, extensions: [AshJsonApi.Resource]

      json_api do
        show_fields([:id, :name])
        derive_filter?(false)
        type("item")
        routes do
          base("/items")
          #{routes}
        end
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:name, :string, public?: true)
      end

      actions do
        defaults([:read])
      end
    end

    defmodule Demo.McpCache#{suffix}.Router do
      def domains, do: [Demo.McpCache#{suffix}.Domain]
    end
    """

    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Code.compile_string(source)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end

    Module.concat(["Demo.McpCache#{suffix}", "Router"])
  end

  describe "the cached vocabulary" do
    test "RED: a resource route change recompiled in place invalidates the cache and leaves one term; CONTROL: an unchanged router answers from the cache" do
      suffix = "V#{System.unique_integer([:positive])}"
      router = compile_routes(suffix, "index(:read)")

      assert {:ok, v1} = Tools.vocabulary(router)
      assert Enum.map(v1, & &1.name) == ["item_index"]
      assert {:ok, ^v1} = Tools.vocabulary(router)
      assert length(terms_of(router)) == 1

      router = compile_routes(suffix, "index(:read)\nget(:read)")
      assert {:ok, v2} = Tools.vocabulary(router)
      assert Enum.map(v2, & &1.name) == ["item_get", "item_index"]
      assert length(terms_of(router)) == 1, "a recompiled router left a term per version: #{inspect(terms_of(router))}"
    end
  end

  describe "multitenancy" do
    setup do
      Ash.DataLayer.Ets.stop(Demo.McpRoute.Tenanted)
      %{a: mk_org("TenantA"), b: mk_org("TenantB")}
    end

    test "RED: a multitenant resource is read for the caller's organization only; CONTROL: each org sees its own rows", %{a: a, b: b} do
      Ash.Seed.seed!(Demo.McpRoute.Tenanted, %{name: "a row", org_id: a.id})
      Ash.Seed.seed!(Demo.McpRoute.Tenanted, %{name: "b row", org_id: b.id})

      # the resource is global: a read without a tenant sees both rows (so the tenant is what narrows it)
      assert length(Ash.read!(Demo.McpRoute.Tenanted, authorize?: false)) == 2

      assert {:ok, %{"data" => [%{"name" => "a row"}]}} = Call.run(actor_for(a), @route, "tenanted_index", %{})
      assert {:ok, %{"data" => [%{"name" => "b row"}]}} = Call.run(actor_for(b), @route, "tenanted_index", %{})
    end

    test "RED: a resource tenanted on another attribute, or by context, has no tool; CONTROL: the org-tenanted one has", %{a: a} do
      {:ok, vocabulary} = Tools.vocabulary(@route)
      names = Enum.map(vocabulary, & &1.name)
      assert "tenanted_index" in names
      refute "other_tenant_index" in names
      refute "context_tenant_index" in names

      {:ok, omitted} = Tools.omitted(@route)
      assert %{reason: :tenancy} = Enum.find(omitted, &(&1.name == "other_tenant_index"))
      assert %{reason: :tenancy} = Enum.find(omitted, &(&1.name == "context_tenant_index"))

      assert {:error, %{"code" => "forbidden"}} = Call.run(actor_for(a), @route, "other_tenant_index", %{})
    end
  end

  describe "default bounds" do
    test "a string, a list and the cursor carry default bounds in the schema" do
      {:ok, %{input: fine}} = Tools.lookup(@mcp_fixture, "fine_index")
      assert fine["properties"]["q"]["maxLength"] == 1024
      assert fine["properties"]["after"]["maxLength"] == 255

      {:ok, %{input: dated}} = Tools.lookup(@route, "dated_index")
      assert dated["properties"]["tags"] == %{"type" => "array", "items" => %{"type" => "string", "maxLength" => 1024}, "maxItems" => 100}
    end

    test "RED: a value over a default bound is refused before anything is read; CONTROL: a value at the bound is read" do
      org = mk_org("Bounds#{System.unique_integer([:positive])}")
      a = actor_for(org)
      Ash.DataLayer.Ets.stop(Demo.McpRoute.Dated)
      Ash.Seed.seed!(Demo.McpRoute.Dated, %{name: "dated row"})

      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @mcp_fixture, "fine_index", %{"q" => String.duplicate("x", 1025)})
      assert {:ok, _} = Call.run(a, @mcp_fixture, "fine_index", %{"q" => String.duplicate("x", 1024)})

      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @route, "dated_index", %{"tags" => List.duplicate("t", 101)})
      assert {:ok, %{"data" => [_]}} = Call.run(a, @route, "dated_index", %{"tags" => List.duplicate("t", 100)})

      assert {:error, %{"code" => "invalid_argument"}} = Call.run(a, @route, "dated_index", %{"after" => String.duplicate("a", 256)})
    end

    test "Schema.validate enforces maxItems and maxLength itself" do
      schema = %{"type" => "object", "properties" => %{"l" => %{"type" => "array", "items" => %{"type" => "string"}, "maxItems" => 2}}, "additionalProperties" => false}
      assert Schema.validate(schema, %{"l" => ["a", "b"]}) == :ok
      assert Schema.validate(schema, %{"l" => ["a", "b", "c"]}) == {:error, :invalid_argument}
    end
  end
end
