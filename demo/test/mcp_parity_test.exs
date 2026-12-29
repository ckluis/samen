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
        answer(Call.run(actor, @router, spec.name, args(spec, ids)))

      # the read under Ash's authorization alone, the help gate left out: an error that is not a refusal (a policy check
      # that raised) is not an allowed read either
      :ash, spec ->
        case Call.run_ash_alone_for_test(actor, @router, spec.name, args(spec, ids)) do
          {:error, %{"code" => "service_unavailable"}} -> :refused
          other -> answer(other)
        end
    end
  end

  defp args(spec, ids), do: if(spec.route.type == :get, do: %{"id" => ids[spec.type]}, else: %{})

  defp answer({:error, %{"code" => code}}) when code in @refusals, do: :refused
  defp answer(_), do: :allowed

  defp ids(org) do
    user = mk_user(org.id, "parity-user")
    mbr = mk_membership(org.id, user.id, :member)
    contact = mk_contact(org.id, %{display_name: "Row"})
    %{"contact" => contact.id, "org" => org.id, "user" => user.id, "membership" => mbr.id, "feedback" => mk_feedback(org.id).id}
  end

  test "(c) a tool is listed iff help lists the route iff a real request is not refused iff the call is not refused" do
    org = mk_org("McpParity")
    ids = ids(org)
    sets = fn family, type -> [%{"all" => ["read"]}, %{family => ["read"]}, %{"#{family}.#{type}" => ["read"]}, %{}] end

    rows =
      for role <- @roles, plane <- @planes, scopes <- sets.("crm", "contact") ++ sets.("identity", "org") ++ sets.("support_scope", "feedback") do
        {raw, _} = mk_api_key(org.id, minter_role: role, plane: plane, scopes: scopes)
        actor = actor(raw)
        report = Parity.report(@router, actor, driver(raw, actor, ids))

        assert Parity.mismatches(report) == [],
               "role=#{role} plane=#{plane} scopes=#{inspect(scopes)}: #{inspect(Parity.mismatches(report))}"

        report
      end

    all = List.flatten(rows)
    assert length(all) == length(@roles) * length(@planes) * 12 * 10
    # not vacuous: the matrix saw a listed tool and an unlisted one, and the real request agreed with each
    assert Enum.any?(all, &(&1.listed? and &1.request == :allowed and &1.call == :allowed))
    assert Enum.any?(all, &(not &1.listed? and &1.request == :refused and &1.call == :refused))
    # and the read under Ash alone saw both: it refused what help hides and read what help lists
    assert Enum.any?(all, &(&1.listed? and &1.ash == :allowed))
    assert Enum.any?(all, &(not &1.listed? and &1.ash == :refused))
  end

  test "TWIN: a driver that always allows is caught as a mismatch (the guard can fail)" do
    org = mk_org("McpParityTwin")
    {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
    actor = actor(raw)

    always = fn _kind, _spec -> :allowed end
    assert Parity.mismatches(Parity.report(@router, actor, always)) != []

    honest = driver(raw, actor, ids(org))
    assert Parity.mismatches(Parity.report(@router, actor, honest)) == []

    # the read under Ash alone is a column of its own: a driver whose only wrong answer is that one is caught too
    ash_lies = fn
      :ash, _spec -> :allowed
      kind, spec -> honest.(kind, spec)
    end

    assert Parity.mismatches(Parity.report(@router, actor, ash_lies)) != []
  end
end
