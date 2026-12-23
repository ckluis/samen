defmodule Driftwood.McpParityTest do
  @moduledoc """
  The freight API over MCP: a generated tool is listed iff `/api/help` lists its route iff a real JSON:API request is not
  refused iff the tool call is not refused (`Samen.AI.Mcp.Parity`), over role x plane x scope set x read route; and over
  the host's own `/mcp`, what a key gets.
  """
  use Driftwood.ApiCase, async: false
  use Samen.MaskingCase

  alias Samen.AI.Mcp.{Call, Parity, Tools}

  @router DriftwoodWeb.Api.Router
  @refusals ["forbidden", "key_has_no_scopes"]
  @scope_sets [%{"all" => ["read"]}, %{"freight" => ["read"]}, %{"freight.driver" => ["read"]}, %{"billing" => ["read"]}, %{}]

  setup do
    Samen.AI.Mcp.RateLimit.reset()
  end

  defp host(conn), do: DriftwoodWeb.Router.call(conn, DriftwoodWeb.Router.init([]))
  defp auth(conn, raw), do: put_req_header(conn, "authorization", "Bearer " <> raw)
  defp actor(raw), do: conn(:get, "/") |> auth(raw) |> DriftwoodWeb.Api.KeyAuthPlug.call([]) |> Ash.PlugHelpers.get_actor()

  defp get_status(path, raw),
    do: (conn(:get, "/api/v1" <> path) |> put_req_header("accept", "application/vnd.api+json") |> auth(raw) |> host()).status

  defp mcp(method, params, raw) do
    conn(:post, "/mcp", Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}))
    |> put_req_header("content-type", "application/json")
    |> auth(raw)
    |> host()
  end

  defp args(%{route: %{type: :index}}), do: %{}
  defp args(_by_id), do: %{"id" => Ecto.UUID.generate()}

  defp answer({:error, %{"code" => code}}) when code in @refusals, do: :refused
  defp answer(_), do: :allowed

  defp driver(raw, actor) do
    fn
      :request, spec ->
        if get_status(String.replace(spec.route.route, ":id", Ecto.UUID.generate()), raw) == 403, do: :refused, else: :allowed

      :call, spec ->
        answer(Call.run(actor, @router, spec.name, args(spec)))

      :ash, spec ->
        answer(Call.run_ash_alone_for_test(actor, @router, spec.name, args(spec)))
    end
  end

  test "a tool is listed iff help lists the route iff a request is not refused iff the call is not refused; every read route is a tool" do
    org = mk_org()
    assert Tools.omitted(@router) == {:ok, []}
    assert {:ok, [_ | _] = vocabulary} = Tools.vocabulary(@router)

    rows =
      for role <- [:owner, :viewer], plane <- [:tenant, :operator], scopes <- @scope_sets do
        {raw, _} = mk_api_key(org, minter_role: role, plane: plane, scopes: scopes)
        report = Parity.report(@router, actor(raw), driver(raw, actor(raw)))
        assert Parity.mismatches(report) == [], "role=#{role} plane=#{plane} scopes=#{inspect(scopes)}: #{inspect(Parity.mismatches(report))}"
        report
      end
      |> List.flatten()

    assert length(rows) == 2 * 2 * 5 * length(vocabulary)
    assert Enum.any?(rows, & &1.listed?) and Enum.any?(rows, &(not &1.listed?))
  end

  test "TWIN: a driver that always allows is caught as a mismatch" do
    {raw, _} = mk_api_key(mk_org(), scopes: %{"billing" => ["read"]})
    assert Parity.mismatches(Parity.report(@router, actor(raw), fn _kind, _spec -> :allowed end)) != []
  end

  test "RED: over /mcp a tenant key's own driver is masked and another organization's is absent; CONTROL: the row is served, and the scan catches a leak" do
    {org, other} = {mk_org(), mk_org()}
    driver = mk_driver(org, %{cdl_number: "CDL-ZXCANARY-1"})
    stranger = mk_driver(other)
    {raw, _} = mk_api_key(org, plane: :tenant)

    conn = mcp("tools/call", %{"name" => "driver_index", "arguments" => %{}}, raw)
    assert conn.status == 200
    assert [%{"id" => id, "cdl_number" => masked}] = Jason.decode!(conn.resp_body)["result"]["structuredContent"]["data"]
    assert id == driver.id
    assert masked == mask()
    refute conn.resp_body =~ "CDL-ZXCANARY-1"
    refute conn.resp_body =~ stranger.id
    Samen.VaultTokenAssert.refute_vault_token(conn.resp_body, "a vault token reached an MCP answer")
    assert_leak_detected!(conn.resp_body <> "CDL-ZXCANARY-1", "CDL-ZXCANARY-1")

    assert (conn(:post, "/mcp", "{}") |> put_req_header("content-type", "application/json") |> host()).status == 401
  end
end
