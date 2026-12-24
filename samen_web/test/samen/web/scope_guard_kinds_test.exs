defmodule Samen.Web.ScopeGuardKindsTest do
  @moduledoc """
  `mix samen.gen.scope` writes a sign-in coverage test into an app. It checks the mounts whose kind is in its own list, so a
  route macro whose kind is missing there is not checked in any app. The kinds are read from the router's source.
  """
  use ExUnit.Case, async: true

  @router Path.expand("../../../lib/samen/web/router.ex", __DIR__)

  # `:settings` is the kind of the identity pages (settings, setup wizard, home, plan): the guard leaves them to the tests of
  # the sign-in routes.
  @left_out ~w(settings)a

  defp guarded do
    [_, words] = Regex.run(~r/@tenant_kinds ~w\(([^)]+)\)a/, Samen.Gen.PostTemplates.tenant_authn_coverage_test())
    words |> String.split() |> Enum.map(&String.to_atom/1)
  end

  # The kind each macro behind the tenant gate gives its mount. `samen_module_routes` takes the kind from the caller.
  defp gated do
    [_ | macros] = @router |> File.read!() |> String.split("\n  defmacro ")

    for macro <- macros,
        macro =~ "{Samen.Web.TenantAuthz, :require_tenant}",
        [_, kind] <- Regex.scan(~r/Samen\.Web\.Mount\.new\(\s*:(\w+)/, macro),
        uniq: true,
        do: String.to_atom(kind)
  end

  test "the guard checks every kind a tenant-gated route macro mounts, the record screen included" do
    assert length(gated()) >= 10
    assert :records in gated()
    assert (gated() -- @left_out) -- guarded() == []
  end
end
