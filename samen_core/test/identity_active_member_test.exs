defmodule Samen.Identity.ActiveMemberTest do
  @moduledoc "Where the kernel looks for an app's memberships: `Samen.Identity.ActiveMember`, its own setting, and the earlier spelling."
  use ExUnit.Case, async: false

  alias Samen.Identity.ActiveMember
  alias SamenCore.Support.MovedSuites

  @org "11111111-1111-1111-1111-111111111111"

  setup do
    before = for key <- [ActiveMember, Samen.AI.Agent], do: {key, Application.fetch_env(:samen_core, key)}

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    Application.delete_env(:samen_core, ActiveMember)
    Application.put_env(:samen_core, Samen.AI.Agent, [])
    :ok
  end

  def admin("ada", @org), do: {:ok, :admin}
  def admin(_id, _org), do: {:error, :not_authorized}
  def viewer(_id, _org), do: {:ok, :viewer}

  test "its own setting names the memberships" do
    Application.put_env(:samen_core, ActiveMember, membership: {__MODULE__, :admin})
    assert {:ok, %{actor: %{id: "ada", role: :admin, org_id: @org}}} = ActiveMember.resolve("ada", @org)
    assert {:error, :not_authorized} = ActiveMember.resolve("bob", @org)
  end

  test "only its own setting is read: one under the agents' key names no memberships" do
    Application.put_env(:samen_core, Samen.AI.Agent, approver_membership: {__MODULE__, :viewer})
    assert ActiveMember.seam() == nil
    assert {:error, :approver_unresolvable} = ActiveMember.resolve("ada", @org)

    Application.put_env(:samen_core, ActiveMember, membership: {__MODULE__, :admin})
    assert {:ok, %{actor: %{role: :admin}}} = ActiveMember.resolve("ada", @org)
  end

  test "an app that says nothing gets no member" do
    assert ActiveMember.seam() == nil
    assert {:error, :approver_unresolvable} = ActiveMember.resolve("ada", @org)
  end

  test "the former name of a membership resource means the resource of the suite the app lists" do
    Application.put_env(:samen_core, ActiveMember, membership: Driftwood.Operator.Membership)
    assert ActiveMember.seam() == Driftwood.Operator.Membership
    MovedSuites.run!([MovedSuites.Identity])
    assert ActiveMember.seam() == MovedSuites.Identity.Membership
  end
end
