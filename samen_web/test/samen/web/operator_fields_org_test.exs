defmodule Samen.Web.OperatorFieldsOrgTest do
  @moduledoc """
  The operator's fields on the organisation itself, which its own admins update: `credit_limit` is written by the operator only (no
  `written_by:`), `invoice_day` is opened to the tenant. Both sides of the rule on the organisation's own `:update`, the action
  behind its settings page.
  """
  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Auth.OrgActor
  alias Samen.WebTest.Operator
  alias Samen.WebTest.Operator.Org
  alias Samen.WebTest.RoleHarness

  setup do
    people = RoleHarness.setup_accounts()
    Map.put(people, :scope, &scope(people, &1))
  end

  # the acting scope a page has for this person, from the real membership row
  defp scope(people, role) do
    {:ok, actor} = OrgActor.resolve(%{user: Operator.User, membership: Operator.Membership}, people[role].credential.id, people.org_id)
    assert actor.role == role
    %Samen.Scope{actor: Map.put(actor, :plane, :tenant)}
  end

  defp org(id), do: Ash.get!(Org, id, authorize?: false)
  defp update(id, attrs, opts), do: id |> org() |> Ash.Changeset.for_update(:update, attrs, opts) |> Ash.update()

  test "the organisation's owner and admin update their organisation and the field opened to them, never the operator's field", %{org_id: id, scope: scope} do
    for role <- [:owner, :admin] do
      assert {:error, %Ash.Error.Forbidden{}} = update(id, %{name: "Mine", x_credit_limit: "EUR 900000"}, scope: scope.(role))
      assert org(id).x_credit_limit == nil
      refute org(id).name == "Mine"

      assert {:ok, _} = update(id, %{name: "By #{role}", x_invoice_day: 12}, scope: scope.(role))
      assert org(id).name == "By #{role}"
      assert Decimal.equal?(org(id).x_invoice_day, 12)
    end

    assert {:error, %Ash.Error.Forbidden{}} = update(id, %{x_invoice_day: 3}, scope: scope.(:member))
  end

  test "the operator writes it, and the organisation's people cannot change or empty it afterwards", %{org_id: id, scope: scope} do
    assert {:ok, _} = update(id, %{x_credit_limit: "EUR 5000"}, scope: scope.(:admin), context: %{samen_operator_write: true})
    assert Money.equal?(org(id).x_credit_limit, Money.new(:EUR, "5000"))

    for value <- [nil, "EUR 6000"], do: assert({:error, %Ash.Error.Forbidden{}} = update(id, %{x_credit_limit: value}, scope: scope.(:owner)))
    assert Money.equal?(org(id).x_credit_limit, Money.new(:EUR, "5000"))

    # sending the value it already has changes nothing, so it is no write
    assert {:ok, _} = update(id, %{name: "Same", x_credit_limit: "EUR 5000"}, scope: scope.(:owner))

    assert {:ok, _} = update(id, %{x_credit_limit: "EUR 7000"}, authorize?: false)
    assert Money.equal?(org(id).x_credit_limit, Money.new(:EUR, "7000"))
  end

  test "an atomic update is held to it too", %{org_id: id, scope: scope} do
    bulk = fn attrs, opts -> Org |> Ash.Query.filter(id == ^id) |> Ash.bulk_update(:update, attrs, [strategy: [:atomic, :stream], return_errors?: true] ++ opts) end

    assert %{status: :error} = bulk.(%{x_credit_limit: "EUR 900000"}, scope: scope.(:owner))
    assert org(id).x_credit_limit == nil
    assert %{status: :success} = bulk.(%{x_invoice_day: 7}, scope: scope.(:owner))
    assert Decimal.equal?(org(id).x_invoice_day, 7)
  end

  test "signing up, which nobody is signed in for, cannot set it either" do
    create = &(Org |> Ash.Changeset.for_create(:create, Map.put(&1, :name, "New")) |> Ash.create())
    assert {:error, %Ash.Error.Forbidden{}} = create.(%{x_credit_limit: "EUR 900000"})
    assert {:ok, _} = create.(%{x_invoice_day: 1})
  end
end
