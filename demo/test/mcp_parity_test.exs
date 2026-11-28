defmodule Demo.McpParityTest do
  @moduledoc """
  (c) MCP lists a tool iff /help lists the route iff a real JSON:API request is not refused iff the MCP call is not
  refused, over role x plane x scope set x read route. The comparison is `Samen.AI.Mcp.Parity`; this file only drives
  the real request and the real call.
  """
  use Demo.ApiCase, async: false

  alias Samen.AI.Mcp.{Call, Parity}

  @router DemoWeb.Api.Router
  @roles [:owner, :admin, :member, :viewer]
  @planes [:tenant, :operator]
  @refusals ["forbidden", "key_has_no_scopes"]

  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor

  defp driver(raw, actor, ids) do
    fn
      :request, spec ->
        url = String.replace(spec.route.route, ":id", ids[spec.type])
        if api_get(url, raw).status == 403, do: :refused, else: :allowed

      :call, spec ->
        args = if spec.route.type == :get, do: %{"id" => ids[spec.type]}, else: %{}

        case Call.run(actor, @router, spec.name, args) do
          {:error, %{"code" => code}} when code in @refusals -> :refused
          _ -> :allowed
        end
    end
  end

  defp ids(org) do
    user = mk_user(org.id, "parity-user")
    mbr = mk_membership(org.id, user.id, :member)
    contact = mk_contact(org.id, %{display_name: "Row"})
    %{"contact" => contact.id, "org" => org.id, "user" => user.id, "membership" => mbr.id}
  end

  test "(c) a tool is listed iff help lists the route iff a real request is not refused iff the call is not refused" do
    org = mk_org("McpParity")
    ids = ids(org)
    sets = fn family, type -> [%{"all" => ["read"]}, %{family => ["read"]}, %{"#{family}.#{type}" => ["read"]}, %{}] end

    rows =
      for role <- @roles, plane <- @planes, scopes <- sets.("crm", "contact") ++ sets.("identity", "org") do
        {raw, _} = mk_api_key(org.id, minter_role: role, plane: plane, scopes: scopes)
        actor = actor(raw)
        report = Parity.report(@router, actor, driver(raw, actor, ids))

        assert Parity.mismatches(report) == [],
               "role=#{role} plane=#{plane} scopes=#{inspect(scopes)}: #{inspect(Parity.mismatches(report))}"

        report
      end

    all = List.flatten(rows)
    assert length(all) == length(@roles) * length(@planes) * 8 * 8
    # not vacuous: the matrix saw a listed tool and an unlisted one, and the real request agreed with each
    assert Enum.any?(all, &(&1.listed? and &1.request == :allowed and &1.call == :allowed))
    assert Enum.any?(all, &(not &1.listed? and &1.request == :refused and &1.call == :refused))
  end

  test "TWIN: a driver that always allows is caught as a mismatch (the guard can fail)" do
    org = mk_org("McpParityTwin")
    {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
    actor = actor(raw)

    always = fn _kind, _spec -> :allowed end
    assert Parity.mismatches(Parity.report(@router, actor, always)) != []

    honest = driver(raw, actor, ids(org))
    assert Parity.mismatches(Parity.report(@router, actor, honest)) == []
  end
end
