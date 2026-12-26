defmodule Samen.Web.SchemaTableCoverageTest do
  @moduledoc """
  `Samen.Schema.TableCoverage` (ADR-055) over `samen_web/lib`: every table the web library names is covered by the
  lists the framework keeps, and the library defines no blueprint of its own: the scopes are samen_core's. The samen_core half is
  `Samen.Schema.TableCoverageTest`.
  """
  use ExUnit.Case, async: true

  alias Samen.Schema.TableCoverage

  @lib Path.expand("../lib", __DIR__)

  test "every table samen_web defines is covered" do
    found = TableCoverage.scan([@lib])
    assert map_size(found.literal) > 0, "the scan found no table at all"
    assert found.patterns == %{}
    assert TableCoverage.uncovered(found, TableCoverage.lists()) == []
  end

  test "the same scan reports a table the lists do not know (positive control that the check can fail)" do
    found = TableCoverage.scan([@lib])
    lists = TableCoverage.lists()
    assert TableCoverage.uncovered(found, %{lists | component: lists.component -- Map.keys(found.literal), optional: Map.drop(lists.optional, Map.keys(found.literal))}) != []
  end
end
