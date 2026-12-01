defmodule Samen.Web.SchemaTableCoverageTest do
  @moduledoc """
  `Samen.Schema.TableCoverage` (ADR-055) over `samen_web/lib`: every table the web library defines (today the chat scope's
  blueprint tables) is covered by the lists the framework keeps, and the web list has not rotted. The samen_core half is
  `Samen.Schema.TableCoverageTest`.
  """
  use ExUnit.Case, async: true

  alias Samen.Schema.TableCoverage

  @lib Path.expand("../lib", __DIR__)

  test "every table samen_web defines is covered" do
    found = TableCoverage.scan([@lib])
    assert map_size(found.patterns) >= 4, "the scan found no chat blueprint tables: #{inspect(found)}"
    assert TableCoverage.uncovered(found, TableCoverage.lists()) == []
    assert TableCoverage.stale(found, TableCoverage.lists(), [:web_suites]) == []
  end

  test "the same scan reports a table the lists do not know (positive control that the check can fail)" do
    found = TableCoverage.scan([@lib])
    lists = TableCoverage.lists()
    assert TableCoverage.uncovered(found, %{lists | web_suites: []}) |> Enum.any?(&String.starts_with?(&1, "chat/"))
  end
end
