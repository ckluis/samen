defmodule PawChart.McpUpgradeTest do
  @moduledoc """
  What a client of the clinic's MCP endpoint gets for a key, tool by tool: the same rows, the same published fields and
  the same masks through `browse(resource: ...)` and through the tool generated from the API route.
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

  defp browse(resource, raw) do
    result = mcp_result("tools/call", %{"name" => "browse", "arguments" => %{"resource" => resource}}, raw)
    assert result["isError"] == false
    result["structuredContent"]["records"]
  end

  defp generated(tool, raw) do
    assert {:ok, %{"data" => rows}} = Samen.AI.Mcp.Call.run(key_actor(raw), PawChartWeb.Api.Router, tool, %{})
    rows
  end

  defp by_id(rows), do: Map.new(rows, &{&1["id"], &1})

  test "browse(resource: vca_company) and company_index return the same ids and the same published values", ctx do
    old = by_id(browse("vca_company", ctx.raw))
    new = by_id(generated("company_index", ctx.raw))

    assert Enum.sort(Map.keys(new)) == Enum.sort(Enum.map(ctx.companies, & &1.id))
    assert Map.keys(old) == Map.keys(new)
    for {id, row} <- new, do: assert(Map.take(old[id], Map.keys(row)) == row)
    assert Enum.all?(Map.values(new), &(&1["industry"] == "veterinary"))
  end

  test "a person's vault-routed fields are the mask in both", ctx do
    masked = %{"full_name" => @mask, "emails" => @mask, "phones" => @mask}

    for rows <- [browse("vcb_person", ctx.raw), generated("person_index", ctx.raw)] do
      assert [row] = rows
      assert row["id"] == ctx.person.id
      assert row["display_name"] == "Front desk"
      assert Map.take(row, Map.keys(masked)) == masked
    end
  end
end
