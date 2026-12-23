defmodule AllowGrantForMcp do
  @moduledoc "Test grant checker: approves every reveal context (grant-holding actor)."
  @behaviour Samen.Reveal.Grant
  @impl true
  def granted?(_context), do: true
end

defmodule VaultStubForMcp do
  @moduledoc "Keyless vault double: on the grant path, reveal/3 returns the canary plaintext."
  # MUST match @rvp_canary below.
  def reveal(%Samen.Masked{}, _repo, _opts), do: {:ok, "canary-mcp-grant-9z8y@leak.example"}
end

defmodule Samen.AI.McpTest do
  @moduledoc """
  The MCP engine's host-independent half: the protocol answers that read nothing, the `:mcp` egress class (a live reveal
  grant never unlocks it) and the empty registry of a build whose domains have no JSON:API. What a key may list, read and see
  is proven over HTTP in `demo/test/mcp_endpoint_test.exs`, `demo/test/mcp_tools_test.exs` and
  `demo/test/ai_mcp_redteam_test.exs`.
  """
  use ExUnit.Case, async: false

  alias Samen.AI.{Chokepoint, Mcp}
  alias Samen.Masked
  alias SamenCore.Support.RevealDomain.RevealPerson

  @rvp_canary "canary-mcp-grant-9z8y@leak.example"
  @vt_token "vt_" <> String.duplicate("b", 32)

  defp rpc(method, params \\ %{}), do: Mcp.handle_rpc(nil, %{"id" => 1, "method" => method, "params" => params}, router: __MODULE__.NoRouter)

  describe "the protocol answers that read nothing" do
    test "initialize names the version, the server and the help resource; ping answers" do
      assert {:reply, %{"id" => 1, "result" => result}} = rpc("initialize")
      assert result["protocolVersion"] == Mcp.protocol_version()
      assert result["serverInfo"] == Mcp.server_info()
      assert Map.keys(result["capabilities"]) == ["resources", "tools"]
      assert result["instructions"] =~ "samen://help"
      assert {:reply, %{"result" => %{}}} = rpc("ping")
    end

    test "a request without an id gets no answer; an unknown method and a malformed request get fixed ones" do
      assert Mcp.handle_rpc(nil, %{"method" => "notifications/initialized"}, []) == :noreply
      assert {:reply, %{"error" => %{"code" => -32_601, "message" => "method not found"}}} = rpc("no/such")
      assert {:reply, %{"id" => nil, "error" => %{"code" => -32_600}}} = Mcp.handle_rpc(nil, [], [])
    end
  end

  describe "a build whose domains have no JSON:API" do
    test "has domains and no MCP tool" do
      assert [_ | _] = Samen.HostDomains.registry()
      assert Mcp.tool_names() == []
    end
  end

  # ==========================================================================
  # grants NEVER unlock MCP (ADR-043 §7.2, INV-7)
  # ==========================================================================

  describe "grants never unlock MCP plaintext (§7.2)" do
    test "(b) the SAME live grant reveals on :complete but MASKS on :mcp" do
      op = %{plane: :operator}
      field = RevealPerson |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)

      rec =
        RevealPerson
        |> struct(id: Ash.UUID.generate(), display_name: "Canary Corp")
        |> Map.put(field, Masked.new(@vt_token, field))

      grant_on = [
        actor: op,
        bindings: [{[rec], RevealPerson}],
        grant_egress?: true,
        grant: AllowGrantForMcp,
        vault: VaultStubForMcp,
        repo: :fake_repo
      ]

      # Positive control: the grant IS live. On a :complete seal it egresses the plaintext.
      assert {:ok, complete_payload} = Chokepoint.seal(:complete, ["ctx"], grant_on)
      assert @rvp_canary in complete_payload.segments

      # The IDENTICAL grant on the :mcp seal MASKS: grants never apply to :mcp.
      assert {:ok, mcp_payload} = Chokepoint.seal(:mcp, [], grant_on)
      refute Enum.any?(mcp_payload.segments, &(to_string(&1) =~ @rvp_canary))
      assert Enum.all?(mcp_payload.segments, &(&1 == Masked.mask()))
    end
  end
end
