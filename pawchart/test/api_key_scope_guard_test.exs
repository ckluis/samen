defmodule PawChart.ApiKeyScopeGuardTest do
  @moduledoc """
  Guards for API-key scope enforcement on this host: every resource exposed over JSON:API carries the scope policy
  FIRST (so a later `bypass` cannot skip it), and no two domains of the JSON:API router share a scope family.
  """
  use ExUnit.Case, async: true

  @app :pawchart
  @router PawChartWeb.Api.Router

  test "every JSON:API resource has the key-scope policy as its first policy (and the walk saw them)" do
    report = Samen.ApiKeyScopeGuard.report(Application.fetch_env!(@app, :ash_domains))

    assert report.walked >= 60, "the walk saw only #{report.walked} resources"
    assert length(report.exposed) == 6, "the walk found #{length(report.exposed)} JSON:API resources"
    assert report.unguarded == []
  end

  test "the guard is refutable: a resource without the policy is reported" do
    assert Samen.ApiKeyScopeGuard.guarded?(Samen.Scopes.Crm.Person)
    refute Samen.ApiKeyScopeGuard.guarded?(Samen.Scopes.Identity.ApiKey)
  end

  test "scope families are unique per router" do
    assert Map.keys(Samen.ApiKeyScopeGuard.families(@router)) == ["crm", "support"]
    assert Samen.ApiKeyScopeGuard.duplicate_families(@router) == []
    assert Samen.ApiKeyScopeGuard.dotted_families(@router) == []
  end
end
