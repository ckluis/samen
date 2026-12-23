defmodule Samen.Web.OperatorRecordsActorSourceScanTest do
  @moduledoc """
  The operator's record drill-in takes its actor from ONE place, the impersonation gate (ADR-056 D4). The scan reads the
  view as syntax: no other source of an actor or a scope is named in it.
  """
  use ExUnit.Case, async: true

  @view Path.expand("../../../lib/samen/web/operator/records_live.ex", __DIR__)
  @modules ~w(TenantActor Plane CurrentOrg Scope)a
  @functions ~w(scope system_scope operator_scope plane_actor assign_actor for_session from_session!)a

  # Every other source of an actor the code names: a module that builds one, or a call that returns one.
  defp sources(source) do
    {_ast, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {:__aliases__, _, parts} = node, acc ->
          {node, Enum.filter(parts, &(&1 in @modules)) ++ acc}

        {{:., _, [_, fun]}, _, _} = node, acc when fun in @functions ->
          {node, [fun | acc]}

        # an actor written by hand
        {:%{}, _, pairs} = node, acc when is_list(pairs) ->
          {node, if(Enum.any?(pairs, &match?({k, _} when k in [:plane, :role], &1)), do: [:hand_built | acc], else: acc)}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(found)
  end

  test "RecordsLive derives its actor only from the impersonation gate" do
    source = File.read!(@view)
    assert sources(source) == []
    assert source =~ "Impersonation.gate("
    assert source =~ "Impersonation.read_scope(actor)"
  end

  test "the request and the POST door take their actor from the gate too" do
    reveal = File.read!(Path.join(Path.dirname(@view), "record_reveal.ex"))
    assert sources(reveal) == []
    assert reveal =~ "Impersonation.gate("
    assert reveal =~ "Impersonation.read_scope(actor)"
    assert sources(File.read!(Path.join(Path.dirname(@view), "records_controller.ex"))) == []
  end

  test "the scan sees the other sources (it can fail)" do
    for bad <- [
          "Samen.Web.TenantActor.system_scope(mount, org)",
          "alias Samen.Web.{Mount, Plane}\nPlane.scope(plane, org)",
          "Mount.scope(mount, org)",
          "%Samen.Scope{actor: actor}",
          "Map.merge(actor, %{plane: :tenant})"
        ],
        do: assert(sources(bad) != [], bad)

    assert sources("Impersonation.read_scope(actor)") == []
  end
end
