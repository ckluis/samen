defmodule Demo.McpInternalTest do
  @moduledoc """
  A framework-internal resource (`use Samen.Resource, internal: true`: kernel-written, admin-read) is never an MCP tool,
  directly or through a relationship, even where a host routes it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.AI.Mcp.{Call, Tools}

  @router Demo.McpInternal.Router
  @actor %{
    id: "u",
    org_id: "a0000000-0000-4000-8000-0000000000a1",
    role: :owner,
    plane: :tenant,
    api_key: %{org_id: "a0000000-0000-4000-8000-0000000000a1", plane: :tenant, scopes: %{"all" => ["read"]}, minter_role: :owner}
  }

  test "RED: an internal resource and a relationship to one are not tools and cannot be called; CONTROL: the ordinary resource of the same domain is" do
    capture_log(fn ->
      assert Samen.Info.internal?(Demo.McpInternal.Ledger)
      refute Samen.Info.internal?(Demo.McpInternal.Holder)

      assert {:ok, tools} = Tools.vocabulary(@router)
      assert Enum.map(tools, & &1.name) == ["holder_index"]

      assert {:ok, omitted} = Tools.omitted(@router)
      assert Enum.map(omitted, &{&1.name, &1.reason}) == [{"holder_get_related_ledgers", :internal}, {"ledger_get", :internal}, {"ledger_index", :internal}]

      Ash.Seed.seed!(Demo.McpInternal.Ledger, %{name: "zx-internal-row"})
      assert {:error, %{"code" => "forbidden"}} = Call.run(@actor, @router, "ledger_index", %{})
      assert {:ok, %{"data" => []}} = Call.run(@actor, @router, "holder_index", %{})

      # the row is there: a direct read of the resource serves it
      assert [%{name: "zx-internal-row"}] = Ash.read!(Demo.McpInternal.Ledger, actor: @actor)
    end)
  end

  test "no tool of the demo reads an internal resource; CONTROL: the kernel does declare one" do
    assert {:ok, [_ | _] = tools} = Tools.vocabulary(DemoWeb.Api.Router)
    refute Enum.any?(tools, &Samen.Info.internal?(&1.resource))
    assert Samen.Info.internal?(Samen.AI.ModelCall)
  end
end
