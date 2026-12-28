defmodule PawChart.LanguageOfPagesTest do
  @moduledoc "Every page of this app sets the language of who reads it, so the app can offer a second one without a page left behind."
  # MUTATION_OWNS: samen_core/lib/samen/lint/route_governance.ex
  use ExUnit.Case, async: true

  alias Samen.Lint.RouteGovernance

  test "no route of the app is without a language" do
    assert %{checked: checked} = RouteGovernance.report([PawChartWeb.Router])
    assert checked > 50
    assert RouteGovernance.without_language([PawChartWeb.Router]) == []
  end
end
