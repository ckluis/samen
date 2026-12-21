defmodule Samen.Web.OperatorAccountsSignupTest do
  @moduledoc """
  The operator's account list shows EVERY organisation but the operator's own: the ones the operator filed under its
  book (`org_id` = the operator org) and the ones a person made by signing up (`org_id` empty: the `Org` `:create`
  action accepts a name and a slug only). Both the paged list and the full read take the same rows.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.Operator.AccountsLive
  alias Samen.Web.Operator.Reads
  alias Samen.WebTest.Operator, as: Op

  defp make_org(name, org_id) do
    org = Op.Org |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false) |> Ash.create!()

    if org_id do
      org |> Ash.Changeset.for_update(:update, %{}, authorize?: false) |> Ash.Changeset.force_change_attribute(:org_id, org_id) |> Ash.update!()
    else
      org
    end
  end

  defp seed do
    op = make_org("Samen SaaS, Inc.", nil)
    filed = make_org("Filed By Operator Co", op.id)
    signed_up = make_org("Signed Up Co", nil)
    {op, filed, signed_up}
  end

  test "the paged list and the full read show the org that signed up and the org the operator filed, never the operator's own" do
    {op, _filed, _signed_up} = seed()
    mount = build_operator_mount(op.id)
    scope = Samen.Web.Operator.scope(mount)

    page = Reads.accounts_page(mount, scope, %Samen.Web.ListState{page_size: 50})
    names = page.items |> Enum.map(& &1.name) |> Enum.sort()
    assert names == ["Filed By Operator Co", "Signed Up Co"]

    all = mount |> Reads.accounts(scope, op.id) |> Enum.map(& &1.name) |> Enum.sort()
    assert all == names

    socket =
      %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
      |> Phoenix.Component.assign(:samen_mount, mount)
      |> Phoenix.Component.assign(:samen_operator_role, :operator_admin)
      |> Phoenix.Component.assign(:samen_acting_as, false)
      |> AccountsLive.load()

    html = render_html(AccountsLive, socket.assigns)
    assert html =~ "Signed Up Co"
    assert html =~ "Filed By Operator Co"
    refute html =~ "Samen SaaS, Inc.</span>"
  end

  test "RED: an organisation filed under ANOTHER organisation is never listed; CONTROL: the ones filed under the operator and under none are" do
    {op, _filed, _signed_up} = seed()
    other = make_org("Another Book Co", nil)
    _foreign = make_org("Filed Elsewhere Co", other.id)
    mount = build_operator_mount(op.id)
    scope = Samen.Web.Operator.scope(mount)

    names = mount |> Reads.accounts_page(scope, %Samen.Web.ListState{page_size: 50}) |> Map.fetch!(:items) |> Enum.map(& &1.name)
    refute "Filed Elsewhere Co" in names
    assert "Filed By Operator Co" in names and "Signed Up Co" in names and "Another Book Co" in names

    all = mount |> Reads.accounts(scope, op.id) |> Enum.map(& &1.name)
    refute "Filed Elsewhere Co" in all
  end
end
