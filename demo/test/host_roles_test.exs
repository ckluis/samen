defmodule Demo.HostRolesTest do
  @moduledoc """
  Which role demo's own records ask for: a viewer reads, and an admin writes an organization or a membership. Every RED step pairs with a
  CONTROL. The gate asks the same of every own table (`mix samen.verify.resources --role-floors`).
  """
  use Demo.DataCase, async: false

  alias Demo.Crm.{Contact, Membership, Org}


  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}

  test "organizations and memberships are written by an admin; CONTROL: a member reads them" do
    org = Ash.UUID.generate()
    contact = Contact |> Ash.Changeset.for_create(:create, %{org_id: org, display_name: "Ada"}, authorize?: false) |> Ash.create!()

    for {resource, attrs} <- [{Org, %{name: "Acme"}}, {Membership, %{contact_id: contact.id}}] do
      create = fn actor -> resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor) |> Ash.create() end
      for low <- [%{org_id: org}, actor(org, :viewer), actor(org, :member)], do: assert({:error, %Ash.Error.Forbidden{}} = create.(low))
      assert {:ok, _} = create.(actor(org, :admin))
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: %{org_id: org})
      assert [_] = Ash.read!(resource, actor: actor(org, :viewer))
      assert Samen.ResourceGovernance.role_problems(resource) == []
    end
  end

  test "a contact is read by a viewer, and its reveal asks for a member" do
    org = Ash.UUID.generate()
    contact = Contact |> Ash.Changeset.for_create(:create, %{org_id: org, display_name: "Ada"}, authorize?: false) |> Ash.create!()
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Contact, actor: %{org_id: org})
    assert [_] = Ash.read!(Contact, actor: actor(org, :viewer))

    reveal = fn role -> Contact |> Ash.ActionInput.for_action(:reveal_contact, %{subject_id: contact.id}, actor: actor(org, role)) |> Ash.run_action() end
    assert {:error, %Ash.Error.Forbidden{}} = reveal.(:viewer)
    assert {:error, denied} = reveal.(:member)
    refute is_struct(denied, Ash.Error.Forbidden)
  end
end
