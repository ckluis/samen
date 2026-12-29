defmodule PawChart.McpParityTest do
  @moduledoc """
  A generated MCP tool is listed iff `/api/help` lists its route iff a real JSON:API request is not refused iff the
  tool call is not refused, over plane x role x scope set x read route of the clinic's API (`Samen.AI.Mcp.Parity`).
  """
  use PawChart.ApiCase, async: false

  alias Samen.AI.Mcp.{Call, Parity, Tools}

  @router PawChartWeb.Api.Router
  @refusals ["forbidden", "key_has_no_scopes"]
  @scope_sets [%{"all" => ["read"]}, %{"crm" => ["read"]}, %{"crm.company" => ["read"]}, %{"billing" => ["read"]}, %{}]

  defp args(%{route: %{type: :get}}), do: %{"id" => Ecto.UUID.generate()}
  defp args(_spec), do: %{}

  defp answer({:error, %{"code" => code}}) when code in @refusals, do: :refused
  defp answer(_), do: :allowed

  defp driver(raw, actor) do
    fn
      :request, spec ->
        path = String.replace(spec.route.route, ":id", Ecto.UUID.generate())
        if api_get(path, raw).status == 403, do: :refused, else: :allowed

      :call, spec ->
        answer(Call.run(actor, @router, spec.name, args(spec)))

      :ash, spec ->
        answer(Call.run_ash_alone_for_test(actor, @router, spec.name, args(spec)))
    end
  end

  test "every read route of the clinic's API is a tool; none is left out" do
    assert {:ok, tools} = Tools.vocabulary(@router)

    assert Enum.map(tools, & &1.name) ==
             ~w(attachment_get attachment_index company_get company_index feedback_get feedback_index opportunity_get opportunity_index person_get person_index pipeline_get pipeline_index)

    assert Tools.omitted(@router) == {:ok, []}
  end

  test "a tool is listed iff help lists the route iff a request is not refused iff the call is not refused" do
    org = mk_org()

    rows =
      for role <- [:owner, :viewer], plane <- [:tenant, :operator], scopes <- @scope_sets do
        {raw, _} = mk_api_key(org, minter_role: role, plane: plane, scopes: scopes)
        actor = key_actor(raw)
        report = Parity.report(@router, actor, driver(raw, actor))
        assert Parity.mismatches(report) == [], "role=#{role} plane=#{plane} scopes=#{inspect(scopes)}"
        report
      end
      |> List.flatten()

    assert length(rows) == 2 * 2 * 5 * 12
    assert Enum.any?(rows, & &1.listed?) and Enum.any?(rows, &(not &1.listed?))
  end

  test "TWIN: a driver that always allows is caught as a mismatch" do
    {raw, _} = mk_api_key(mk_org(), scopes: %{"crm.company" => ["read"]})
    assert Parity.mismatches(Parity.report(@router, key_actor(raw), fn _kind, _spec -> :allowed end)) != []
  end
end
