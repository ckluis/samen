defmodule PawChart.McpUpgradeTest do
  @moduledoc """
  What replaces each earlier MCP call, over the clinic's own `/mcp`: `<type>_index` serves the rows and the published
  fields `browse(resource: ...)` served, `samen://help` describes what the key may do, and an earlier tool name is refused
  with the pointer to `tools/list`. The rows here are the ones this test recorded from `browse` before it was removed.
  """
  use PawChart.ApiCase, async: false

  @mask Samen.Masked.mask()

  setup do
    org = mk_org()
    companies = for name <- ["Aurora Referral Vets", "Borealis Labs"], do: mk_company(org, %{name: name, industry: "veterinary"})
    person = mk_person(org)
    mk_company(mk_org(), %{name: "Another organization's company"})
    {raw, _} = mk_api_key(org, scopes: %{"all" => ["read"]})
    %{raw: raw, companies: companies, person: person}
  end

  defp rows(tool, raw) do
    result = mcp_result("tools/call", %{"name" => tool, "arguments" => %{}}, raw)
    assert result["isError"] == false
    result["structuredContent"]["data"]
  end

  test "company_index returns the ids and the published values browse(resource: vca_company) returned", ctx do
    expected =
      for company <- ctx.companies do
        %{"id" => company.id, "name" => company.name, "industry" => "veterinary", "domain" => nil, "size" => nil, "website" => nil}
      end

    assert Enum.sort_by(rows("company_index", ctx.raw), & &1["id"]) == Enum.sort_by(expected, & &1["id"])
  end

  test "a person's vault-routed fields are still the mask", ctx do
    assert [row] = rows("person_index", ctx.raw)
    assert row["id"] == ctx.person.id
    assert row["display_name"] == "Front desk"
    assert Map.take(row, ~w(full_name emails phones)) == %{"full_name" => @mask, "emails" => @mask, "phones" => @mask}
  end

  test "RED: an old tool name is refused with the tools/list hint; CONTROL: a generated name answers", ctx do
    for name <- ~w(browse search drafts action_proposals) do
      result = mcp_result("tools/call", %{"name" => name, "arguments" => %{"resource" => "vca_company"}}, ctx.raw)
      assert result["isError"] == true
      assert result["structuredContent"]["error"]["code"] == "forbidden"
      assert [%{"text" => text}] = result["content"]
      assert text =~ "tools/list"
    end

    assert length(rows("company_index", ctx.raw)) == 2
  end

  test "browse's catalogue is samen://help for the same key: the same types /api/help lists", ctx do
    assert %{"contents" => [%{"text" => text}]} = mcp_result("resources/read", %{"uri" => "samen://help"}, ctx.raw)
    types = Enum.map(Jason.decode!(text)["resources"], & &1["type"])
    assert types == ~w(attachment company feedback opportunity person pipeline)
    assert types == Enum.map(json(http_get("/api/help", ctx.raw))["resources"], & &1["type"])
  end
end
