defmodule Samen.AI.EvalDatasetTest do
  @moduledoc "Datasets for evals an organisation keeps (ADR-063 §2): versions that never change, an admin's to write, and no personal data."
  use ExUnit.Case, async: false

  alias Samen.AI.Eval.Dataset
  alias Samen.AI.EvalDataset
  alias SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    org = Ash.UUID.generate()
    %{org: org, admin: scope(org, :admin), member: scope(org, :member)}
  end

  defp scope(org, role), do: %Samen.Scope{actor: %{id: "u:#{org}", org_id: org, role: role, plane: :tenant}}

  defp content(input \\ "My parcel has not come.") do
    %{"name" => "triage", "feature" => "classify", "bar" => 0.8, "cases" => [%{"id" => "a", "input" => input, "expect" => [%{"scorer" => "equals", "value" => "delivery"}]}]}
  end

  test "each write is the next version, and a version stays as it was", %{admin: admin, member: member} do
    assert {:ok, %{version: 1}} = EvalDataset.new_version(admin, content())
    assert {:ok, %{version: 2}} = EvalDataset.new_version(admin, content("Where is my parcel?"))
    assert {:ok, %Dataset{version: 1, bar: 0.8, cases: [%{"input" => "My parcel has not come."}]}} = EvalDataset.fetch(member, "triage", 1)
    assert {:ok, %Dataset{version: 2} = latest} = EvalDataset.fetch(member, "triage")
    # what the database gives back is the same dataset as the file it came from
    assert {:ok, %Dataset{digest: digest}} = Dataset.new(Map.put(content("Where is my parcel?"), "version", 9))
    assert latest.digest == digest
    assert for(%{type: type} <- Ash.Resource.Info.actions(EvalDataset), type in [:update, :destroy], do: type) == []
  end

  test "an admin writes, members read, and another organisation sees nothing", %{org: org, admin: admin, member: member} do
    for role <- [:member, :viewer], do: assert({:error, %Ash.Error.Forbidden{}} = EvalDataset.new_version(scope(org, role), content()))
    assert {:ok, _} = EvalDataset.new_version(admin, content())
    assert {:ok, _} = EvalDataset.fetch(member, "triage")
    stranger = scope(Ash.UUID.generate(), :admin)
    assert {:error, :not_found} = EvalDataset.fetch(stranger, "triage")
    assert {:ok, %{version: 1}} = EvalDataset.new_version(stranger, content())
    assert {:error, _} = EvalDataset |> Ash.Changeset.for_create(:new_version, %{org_id: org, name: "x", feature: "classify", cases: content()["cases"]}, scope: stranger) |> Ash.create()
  end

  test "text that looks like personal data, a vault token and a case that is not well formed are refused, and nothing is written", %{admin: admin} do
    for input <- ["Write to mara@example.com", "Call +1 415 555 0100", "vt_" <> String.duplicate("a", 32), ""] do
      assert {:error, %Ash.Error.Invalid{} = error} = EvalDataset.new_version(admin, content(input))
      refute Exception.message(error) =~ "mara@example.com"
    end

    assert Ash.count!(EvalDataset, authorize?: false) == 0
    # CONTROL
    assert {:ok, _} = EvalDataset.new_version(admin, content())
    assert Ash.count!(EvalDataset, authorize?: false) == 1
  end
end
