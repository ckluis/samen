defmodule PawChart.HostRolesTest do
  @moduledoc """
  Which role pawchart's own records ask for: a viewer reads, a member writes. Every RED step pairs with a CONTROL. The gate asks the
  same of every own table (`mix samen.verify.resources --role-floors`).
  """
  use PawChart.DataCase, async: false

  alias PawChart.Clinic.{Patient, Pet}

  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}

  test "every own record of the app asks for a viewer to read and a member to write; RED: an actor without a role gets nothing" do
    org = Ash.UUID.generate()

    for {resource, attrs} <- [{Patient, %{full_name: %{first: "Ada", last: "Owner"}}}, {Pet, %{name: "Rex", species: "canine"}}] do
      create = fn actor -> resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor) |> Ash.create() end
      for low <- [%{org_id: org}, actor(org, :viewer)], do: assert({:error, %Ash.Error.Forbidden{}} = create.(low))
      assert {:ok, record} = create.(actor(org, :member))

      for low <- [%{org_id: org}, actor(org, :viewer)] do
        assert {:error, %Ash.Error.Forbidden{}} = record |> Ash.Changeset.for_update(:update, %{}, actor: low) |> Ash.update()
        assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(record, actor: low)
      end

      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: %{org_id: org})
      assert [_] = Ash.read!(resource, actor: actor(org, :viewer))
      assert Samen.ResourceGovernance.role_problems(resource) == []
    end

    reveal = fn actor -> Pet |> Ash.ActionInput.for_action(:reveal_pet, %{subject_id: Ash.UUID.generate()}, actor: actor) |> Ash.run_action() end
    assert {:error, %Ash.Error.Forbidden{}} = reveal.(actor(org, :viewer))

    # CONTROL: a member is asked for the grant, which is not there
    assert {:error, denied} = reveal.(actor(org, :member))
    refute is_struct(denied, Ash.Error.Forbidden)
  end
end
