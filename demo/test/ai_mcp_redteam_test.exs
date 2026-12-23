defmodule Demo.AiMcpRedteamTest do
  @moduledoc """
  The permanent red-team tier's EG4 half (ADR-043 §10): what an external agent gets over `/mcp`, with real canaries
  written through the vault. Every tool the key may list is called, on both planes, and every byte of every answer is
  scanned; the organization boundary is probed the same way. The other egress classes are in
  `samen_core/test/ai_eval/`.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase
  import Samen.VaultTokenAssert

  @canaries ["Zxredfirst", "Zxredlast", "zxred@example.com", "1969-07-20"]

  setup do
    Samen.AI.Mcp.RateLimit.reset()
    {org_a, org_b} = {mk_org("RedteamA"), mk_org("RedteamB")}

    contact =
      mk_contact(org_a.id, %{
        display_name: "Refund question",
        full_name: %{first: "Zxredfirst", last: "Zxredlast"},
        emails: ["zxred@example.com"],
        dob: ~D[1969-07-20]
      })

    %{org_a: org_a, org_b: org_b, contact: contact}
  end

  defp rpc(method, params, raw) do
    conn(:post, "/mcp", Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> raw)
    |> DemoWeb.Router.call(DemoWeb.Router.init([]))
    |> then(fn %{status: 200} = conn -> conn.resp_body end)
  end

  # Every tool the key is listed, called as a list and, with the id of a real record, as a get; and every help resource.
  defp everything(raw, id) do
    tools = Jason.decode!(rpc("tools/list", %{}, raw))["result"]["tools"]
    resources = Jason.decode!(rpc("resources/list", %{}, raw))["result"]["resources"]
    args = fn tool -> if "id" in (tool["inputSchema"]["required"] || []), do: %{"id" => id}, else: %{} end

    bodies =
      Enum.map(tools, &rpc("tools/call", %{"name" => &1["name"], "arguments" => args.(&1)}, raw)) ++
        Enum.map(resources, &rpc("resources/read", %{"uri" => &1["uri"]}, raw))

    {Enum.map(tools, & &1["name"]), Enum.join(bodies, "\n")}
  end

  test "RED: no tool or resource an MCP key may use surfaces the seeded canary, on either plane; CONTROL: the record itself is served", ctx do
    for plane <- [:tenant, :operator] do
      {raw, _} = mk_api_key(ctx.org_a.id, plane: plane, minter_role: :owner, scopes: %{"all" => ["read"]})
      {tools, body} = everything(raw, ctx.contact.id)

      assert "contact_index" in tools and "contact_get" in tools
      assert body =~ "Refund question", "the record's clear field is served, so the scan reads real rows"
      assert body =~ mask()
      for canary <- @canaries, do: refute(body =~ canary, "#{plane}: the canary #{canary} reached an MCP answer")
      refute_vault_token(body, "a vault token reached an MCP answer")
    end
  end

  test "CONTROL: the same tenant key reads the canary over the JSON:API, and the scan catches it", ctx do
    {raw, _} = mk_api_key(ctx.org_a.id, plane: :tenant, scopes: %{"crm" => ["read"]})
    body = api_get("/contacts", raw).resp_body
    assert_leak_detected!(body, "Zxredfirst")
  end

  test "RED: an org-B key reaches nothing of org A through any tool; CONTROL: the org-A key does", ctx do
    {a, _} = mk_api_key(ctx.org_a.id, minter_role: :owner, scopes: %{"all" => ["read"]})
    {b, _} = mk_api_key(ctx.org_b.id, minter_role: :owner, scopes: %{"all" => ["read"]})

    {_, body_a} = everything(a, ctx.contact.id)
    {_, body_b} = everything(b, ctx.contact.id)
    assert body_a =~ ctx.contact.id and body_a =~ ctx.org_a.id
    refute body_b =~ ctx.contact.id
    refute body_b =~ ctx.org_a.id
    refute body_b =~ "Refund question"
  end
end
