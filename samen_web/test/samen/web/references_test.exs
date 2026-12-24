defmodule Samen.Web.ReferencesTest do
  @moduledoc "The choices and titles of a reference field: read as the acting scope, bounded, and never losing the present one."
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.References
  alias Samen.WebTest.Crm.{Company, Person}

  defp scope(org_id), do: %Samen.Scope{actor: %{id: Ash.UUID.generate(), org_id: org_id, role: :admin, plane: :tenant}}
  defp company!(org_id, name), do: Samen.Factory.create!(Company, %{org_id: org_id, name: name}, authorize?: false)

  setup do
    {org, other} = {Ash.UUID.generate(), Ash.UUID.generate()}
    %{org: org, other: other, acme: company!(org, "Acme"), zeta: company!(org, "Zeta"), foreign: company!(other, "Foreign")}
  end

  test "the choices are the organisation's own, by name", %{org: org, acme: acme, zeta: zeta} do
    assert References.options(Company, :name, scope(org)) == [{"Acme", acme.id}, {"Zeta", zeta.id}]
  end

  test "red: another organisation's entry is no choice, and as the present value it is not named", %{org: org, other: other, foreign: foreign} do
    options = References.options(Company, :name, scope(org), foreign.id)
    refute inspect(options) =~ "Foreign"
    assert {"#" <> _, id} = hd(options)
    assert id == foreign.id
    # The control: its own organisation does read it.
    assert [{"Foreign", _}] = References.options(Company, :name, scope(other))
  end

  test "the list is bounded and says so; the present entry stays a choice", %{org: org, acme: acme, zeta: zeta} do
    assert [{"Acme", _}, note] = References.options(Company, :name, scope(org), acme.id, 1)
    assert note[:disabled] and note[:key] == "Only the first 1 are listed"
    assert [{"Zeta", id}, {"Acme", _}, _] = References.options(Company, :name, scope(org), zeta.id, 1)
    assert id == zeta.id
  end

  test "without a title field an entry is called by its id", %{org: org, acme: acme} do
    assert {"#" <> String.slice(acme.id, 0, 8), acme.id} in References.options(Company, nil, scope(org))
  end

  test "a list gets the entries it names, and not another organisation's", %{org: org, other: other, acme: acme} do
    person = Samen.Factory.create!(Person, %{org_id: org, display_name: "Ada", company_id: acme.id}, authorize?: false)
    assert [%{company: %{name: "Acme"}}] = References.load([person], [:company], scope(org))
    assert [%{company: nil}] = References.load([person], [:company], scope(other))
  end
end
