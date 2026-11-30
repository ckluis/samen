defmodule Samen.AI.Mcp.AllowedEntryTest do
  @moduledoc """
  A tool is allowed by the help entry of its own `{type, resource}` and route. Two resources may share a JSON:API
  type; help lists one entry per type, so the tool of the other resource is not allowed by it, whatever the route.
  """
  use ExUnit.Case, async: true

  alias Samen.AI.Mcp.Tools

  @route %{type: :index, route: "/", relationship: nil, action: :read}
  @entry %{route: @route, action: :read, class: :read, conditional: false, parts: []}

  defp spec(resource), do: %{type: "twin", resource: resource, route: @route}

  test "RED: the help entry of one resource does not allow the tool of another that shares its type and route; CONTROL: it allows its own" do
    allowed = Tools.allowed_index([%{type: "twin", resource: ResourceA, domain: Domain, allowed: [@entry]}])

    assert Tools.allowed_entry(allowed, spec(ResourceA)) == @entry
    assert Tools.allowed_entry(allowed, spec(ResourceB)) == nil
    assert Tools.allowed_entry(allowed, %{spec(ResourceA) | type: "other"}) == nil
  end
end
