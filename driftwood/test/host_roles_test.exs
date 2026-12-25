defmodule Driftwood.HostRolesTest do
  @moduledoc """
  Which role driftwood's own records ask for: a viewer reads, a member writes. Every RED step pairs with a CONTROL. The gate asks the
  same of every own table (`mix samen.verify.resources --role-floors`).
  """
  use Driftwood.ApiCase, async: false

  alias Driftwood.Freight.{ApiKey, DispatchEvent, Driver, Settlement}

  defp actor(org, role), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}

  test "every own record of the app asks for a viewer to read and a member to write; RED: an actor without a role gets nothing" do
    org = Ash.UUID.generate()
    create = fn actor -> Driver |> Ash.Changeset.for_create(:create, %{org_id: org, status: :available}, actor: actor) |> Ash.create() end

    for low <- [%{org_id: org}, actor(org, :viewer)], do: assert({:error, %Ash.Error.Forbidden{}} = create.(low))
    assert {:ok, driver} = create.(actor(org, :member))

    for low <- [%{org_id: org}, actor(org, :viewer)] do
      assert {:error, %Ash.Error.Forbidden{}} = driver |> Ash.Changeset.for_update(:update, %{status: :terminated}, actor: low) |> Ash.update()
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(driver, actor: low)
      assert {:error, %Ash.Error.Forbidden{}} = Driver |> Ash.ActionInput.for_action(:reveal_driver, %{subject_id: driver.id}, actor: low) |> Ash.run_action()
    end

    # CONTROL: a member is asked for the grant, which is not there
    assert {:error, denied} = Driver |> Ash.ActionInput.for_action(:reveal_driver, %{subject_id: driver.id}, actor: actor(org, :member)) |> Ash.run_action()
    refute is_struct(denied, Ash.Error.Forbidden)

    for resource <- [Driver, Settlement, DispatchEvent, ApiKey] do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: %{org_id: org})
      assert {:ok, _} = Ash.read(resource, actor: actor(org, :viewer))
      assert Samen.ResourceGovernance.role_problems(resource) == []
    end

    assert [_] = Ash.read!(Driver, actor: actor(org, :viewer))
  end

  test "no actor runs the dispatch without the compliance check" do
    for role <- [:viewer, :member, :admin, :owner] do
      refute Ash.can?({DispatchEvent, :create_ungated}, actor(Ash.UUID.generate(), role))
      assert {:create_ungated, :create, :nobody} in Samen.Policy.Rights.table(DispatchEvent)
    end
  end
end
