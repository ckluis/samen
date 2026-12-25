defmodule Demo.SupportTicketBreachedNotNullTest do
  @moduledoc """
  `Support.Ticket.breached` is a NOT NULL column (`stk_breached boolean NOT NULL DEFAULT false`), so the resource must not
  accept a NULL for it. No action takes `breached` as input: it belongs to the deadline worker, which forces it. The attribute is
  `allow_nil?: false` (its `default: false` fills an omitted value), so a worker that forces a NULL gets an Ash validation error that
  names the field, and not an error of the database.
  """
  use Demo.DataCase, async: false

  alias Samen.Scopes.Identity.Org
  alias Samen.Scopes.Support.Ticket

  defp mk_org do
    {:ok, org} = Org |> Ash.Changeset.for_create(:create, %{name: "breached-nn"}) |> Ash.create(authorize?: false)
    org
  end

  defp create(attrs, forced \\ %{}) do
    Ticket |> Ash.Changeset.for_create(:create, attrs) |> Ash.Changeset.force_change_attributes(forced) |> Ash.create(authorize?: false)
  end

  test "control: an omitted `breached` is written as false, and a forced value is kept" do
    org = mk_org()

    assert {:ok, %{breached: false}} = create(%{subject: "a", org_id: org.id})
    assert {:ok, %{breached: false}} = create(%{subject: "b", org_id: org.id}, %{breached: false})
    assert {:ok, %{breached: true}} = create(%{subject: "c", org_id: org.id}, %{breached: true})
  end

  test "RED: an explicit nil `breached` is refused by validation naming the field, not by the database" do
    org = mk_org()

    assert {:error, %Ash.Error.Invalid{errors: errors}} = create(%{subject: "d", org_id: org.id}, %{breached: nil})
    assert Enum.any?(errors, &(Map.get(&1, :field) == :breached))
    refute Ash.Resource.Info.attribute(Ticket, :breached).allow_nil?
  end
end
