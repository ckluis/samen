defmodule Demo.McpRelatedTest do
  @moduledoc """
  The related and relationship routes of a generated MCP tool reach a destination resource: the destination read carries
  the egress context (PII stays masked), runs under the caller's policies (an org-scoped destination returns nothing of
  another org), projects only the destination's shown attributes, and a relationship route returns identifiers only.
  The fixture's destination is `Demo.Crm.Contact`, which has vault-routed fields.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase
  import Samen.VaultTokenAssert

  alias Samen.AI.Mcp.Call

  @route Demo.McpRoute.Router
  @canaries ["Zxrelfirst", "Zxrellast", "zxrel@example.com", "1982-04-05"]

  setup do
    Ash.DataLayer.Ets.stop(Demo.McpRoute.Ticket)
    org_a = mk_org("RelA#{System.unique_integer([:positive])}")
    org_b = mk_org("RelB#{System.unique_integer([:positive])}")

    contact =
      mk_contact(org_a.id, %{
        display_name: "Related Display",
        full_name: %{first: "Zxrelfirst", last: "Zxrellast"},
        emails: ["zxrel@example.com"],
        dob: ~D[1982-04-05]
      })

    ticket = Ash.Seed.seed!(Demo.McpRoute.Ticket, %{name: "ticket", contact_id: contact.id})
    %{org_a: org_a, org_b: org_b, contact: contact, ticket: ticket}
  end

  defp actor_for(org, opts \\ []) do
    {raw, _} = mk_api_key(org.id, [scopes: %{"all" => ["read"]}] ++ opts)
    api_get("/orgs", raw).private.samen_api_actor
  end

  describe "the destination read" do
    test "POSITIVE CONTROL: the tenant key's own JSON:API read of the contact resolves the canary in clear", %{org_a: org} do
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      body = api_get("/contacts", raw).resp_body
      for canary <- @canaries, do: assert(body =~ canary)
    end

    test "RED: the destination of a related route is masked on the tenant plane, no canary and no vault token; CONTROL: the row is the contact", ctx do
      a = actor_for(ctx.org_a)

      assert {:ok, %{"data" => [row]} = result} = Call.run(a, @route, "ticket_get_related_contact", %{"id" => ctx.ticket.id})
      assert row["id"] == ctx.contact.id
      assert row["display_name"] == "Related Display"
      assert Map.take(row, ["full_name", "emails", "dob"]) == %{"full_name" => mask(), "emails" => mask(), "dob" => mask()}

      body = Jason.encode!(result)
      for canary <- @canaries, do: refute(body =~ canary, "the related body carries #{inspect(canary)}")
      refute_vault_token(body, "a vault token reached the related body")
    end

    test "RED: a related row projects the destination's shown attributes only; CONTROL: it is the contact's list", ctx do
      a = actor_for(ctx.org_a)
      {:ok, %{"data" => [row]}} = Call.run(a, @route, "ticket_get_related_contact", %{"id" => ctx.ticket.id})

      shown = Samen.Api.Help.shown_attributes(Demo.Crm.Contact) |> Enum.map(&to_string(&1.name)) |> Enum.sort()
      assert row |> Map.keys() |> Enum.sort() == shown
      refute Map.has_key?(row, "org_id")
    end

    test "RED: another organization's contact is not returned through a related route; CONTROL: its own org gets it", ctx do
      b = actor_for(ctx.org_b)
      assert {:ok, %{"data" => []}} = Call.run(b, @route, "ticket_get_related_contact", %{"id" => ctx.ticket.id})
      assert {:ok, %{"data" => []}} = Call.run(b, @route, "ticket_relationship_contact", %{"id" => ctx.ticket.id})

      a = actor_for(ctx.org_a)
      assert {:ok, %{"data" => [%{"id" => id}]}} = Call.run(a, @route, "ticket_get_related_contact", %{"id" => ctx.ticket.id})
      assert id == ctx.contact.id
    end
  end

  describe "a relationship route" do
    test "RED: it returns identifiers and nothing else; CONTROL: the related route returns the attributes", ctx do
      a = actor_for(ctx.org_a)

      assert {:ok, %{"data" => [%{"id" => id} = identifier]}} = Call.run(a, @route, "ticket_relationship_contact", %{"id" => ctx.ticket.id})
      assert id == ctx.contact.id
      assert Map.keys(identifier) == ["id"]

      assert {:ok, %{"data" => [full]}} = Call.run(a, @route, "ticket_get_related_contact", %{"id" => ctx.ticket.id})
      assert Map.has_key?(full, "display_name")
    end
  end
end
