defmodule Demo.McpMaskingTest do
  @moduledoc """
  The generated MCP tools never carry a vault-routed value in clear. The same tenant key whose JSON:API read resolves
  the canary in clear (the positive control) gets the mask from the generated tool, and no vault token appears; an
  operator key gets the mask too.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase
  import Samen.VaultTokenAssert

  alias Samen.AI.Mcp.Call

  @router DemoWeb.Api.Router
  @canary_first "Zxcanaryfirst"
  @canary_last "Zxcanarylast"
  @canary_email "zxcanary@example.com"
  @canary_dob "1971-02-03"
  @canaries [@canary_first, @canary_last, @canary_email, @canary_dob]

  setup do
    org = mk_org("McpMasking")

    contact =
      mk_contact(org.id, %{
        display_name: "ZxCanaryDisplay",
        full_name: %{first: @canary_first, last: @canary_last},
        emails: [@canary_email],
        dob: ~D[1971-02-03]
      })

    %{org: org, contact: contact}
  end

  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor

  defp assert_masked_everywhere(body) do
    for canary <- @canaries, do: refute(body =~ canary, "the tool body carries the canary #{inspect(canary)}")
    refute_vault_token(body, "a vault token reached the tool body")
  end

  test "POSITIVE CONTROL: the tenant key's /api/v1/contacts resolves the canary in clear", %{org: org} do
    {raw, _} = mk_api_key(org.id, plane: :tenant, scopes: %{"crm" => ["read"]})
    body = api_get("/contacts", raw).resp_body
    assert body =~ @canary_first
    assert body =~ @canary_email
  end

  test "RED: the same tenant key's contact_index returns the mask and no canary or vault token", %{org: org, contact: contact} do
    {raw, _} = mk_api_key(org.id, plane: :tenant, scopes: %{"crm" => ["read"]})

    assert {:ok, %{"data" => [row]} = result} = Call.run(actor(raw), @router, "contact_index", %{})
    assert row["id"] == contact.id
    assert row["display_name"] == "ZxCanaryDisplay"
    assert Map.take(row, ["full_name", "emails", "dob"]) == %{"full_name" => mask(), "emails" => mask(), "dob" => mask()}
    assert_masked_everywhere(Jason.encode!(result))

    assert {:ok, %{"data" => get_row} = got} = Call.run(actor(raw), @router, "contact_get", %{"id" => contact.id})
    assert get_row["emails"] == mask()
    assert_masked_everywhere(Jason.encode!(got))
  end

  test "RED: an operator key's contact_index returns the mask and no canary", %{org: org} do
    {raw, _} = mk_api_key(org.id, plane: :operator, scopes: %{"crm" => ["read"]})

    assert {:ok, %{"data" => [row]} = result} = Call.run(actor(raw), @router, "contact_index", %{})
    assert Map.take(row, ["full_name", "emails", "dob"]) == %{"full_name" => mask(), "emails" => mask(), "dob" => mask()}
    assert_masked_everywhere(Jason.encode!(result))
  end

  test "the row carries id and the shown attributes only, `id` being a shown attribute (org_id and the other columns are not served)", %{org: org} do
    {raw, _} = mk_api_key(org.id, plane: :tenant, scopes: %{"crm" => ["read"]})
    {:ok, %{"data" => [row]}} = Call.run(actor(raw), @router, "contact_index", %{})

    assert Map.keys(row) |> Enum.sort() == Enum.sort(Enum.map(Samen.Api.Help.shown_attributes(Demo.Crm.Contact), &to_string(&1.name)))
    refute Map.has_key?(row, "org_id")
  end

  test "TWIN: assert_leak_detected! catches an injected canary in a tool body", %{org: org} do
    {raw, _} = mk_api_key(org.id, plane: :tenant, scopes: %{"crm" => ["read"]})
    {:ok, result} = Call.run(actor(raw), @router, "contact_index", %{})
    leaked = Jason.encode!(Map.put(result, "leak", @canary_email))

    assert_leak_detected!(leaked, @canary_email)
    assert_raise ExUnit.AssertionError, fn -> assert_masked_everywhere(leaked) end
  end
end
