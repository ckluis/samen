defmodule Samen.ClearNamesTest do
  @moduledoc """
  The step that takes a protected name out of a plain label (`Samen.ClearNames`, `mix samen.names.clear_copies`): what counts as a copy,
  that a dry run changes nothing, and that what it prints holds no name.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Samen.Names.ClearCopies
  alias Samen.ClearNames
  alias SamenCore.Support.CrmScopeFixture
  alias SamenCore.Support.CrmScopeFixture.Person
  alias SamenCore.Support.MeaningFixture

  @repo SamenCore.TestRepo
  @where [domains: [CrmScopeFixture]]

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(@repo)
    Application.put_env(:samen_core, :kms_adapter, Samen.Kms.FileBacked)
    Samen.Kms.FileBacked.simulate_outage(false)
    on_exit(fn -> Samen.Kms.FileBacked.simulate_outage(false) end)
    :ok
  end

  defp person(label, name \\ %{first: "Grace", last: "Hopper"}) do
    Person |> Ash.Changeset.for_create(:create, %{org_id: Ash.UUID.generate(), display_name: label, full_name: name}) |> Ash.create!(authorize?: false)
  end

  defp label(%{id: id}) do
    %{rows: [[label]]} = @repo.query!("SELECT scp_display_name FROM scp_person WHERE scp_id = $1", [Ecto.UUID.dump!(id)])
    label
  end

  defp run(opts \\ []) do
    [{Person, counts}] = ClearNames.run(opts ++ @where)
    counts
  end

  test "looks at the contacts of the framework and at nothing else" do
    assert ClearNames.resources(@where) == [Person]
    assert ClearNames.resources(resources: [Person, CrmScopeFixture.Company, SamenCore.Support.Archivable.Person]) == [Person]
  end

  test "a resource whose protected field is another one than the name has no name to compare its label with" do
    labelled = fn pii ->
      body = """
      pii do
        #{pii}
      end

      attributes do
        attribute :display_name, :string, public?: true, description: "What the fixture is called."
      end

      policies do
        policy always() do
          authorize_if always()
        end
      end
      """

      MeaningFixture.compile!(body, :scratch, framework: true)
    end

    on_exit(fn -> MeaningFixture.purge(SamenCore.PiiRedPath.UnclassifiedNonPii) end)
    born = labelled.("vault :pii_dob\n pii_attribute :dob, :date, vault: :pii_dob")
    assert Samen.Info.framework?(born)
    assert ClearNames.resources(resources: [born]) == []
    # CONTROL: the same resource with the name
    named = labelled.("vault :pii_name\n pii_attribute :full_name, Samen.Type.FullName, vault: :pii_name")
    assert ClearNames.resources(resources: [named]) == [named]
  end

  test "a label that repeats the name is replaced; a label of another kind stays" do
    copies = for label <- ["Grace Hopper", "hopper, GRACE", "Grace Hopper (VP)", "Hopper", "Hopper."], do: person(label)
    others = for label <- ["Contact at Hopper Compilers", "Buyer", "Contact"], do: {label, person(label)}
    unnamed = person("Grace Hopper", nil)

    # the dry run counts and changes nothing
    assert run() == %{checked: 9, copies: 5, erased: 0, unreadable: 0, changed: 0}
    assert Enum.map(copies, &label/1) == ["Grace Hopper", "hopper, GRACE", "Grace Hopper (VP)", "Hopper", "Hopper."]

    assert %{copies: 5, changed: 5} = run(apply: true)
    assert Enum.map(copies, &label/1) == List.duplicate("Contact", 5)
    for {label, person} <- others, do: assert(label(person) == label)
    assert label(unnamed) == "Grace Hopper"
    # the name itself is untouched, and there is nothing left to do
    Samen.RedPath.assert_vault_routed!(@repo, Person, hd(copies).id, [:full_name], ["Grace"])
    assert %{copies: 0, changed: 0} = run(apply: true)
  end

  test "an archived contact counts too" do
    person = person("Grace Hopper")
    {:ok, _} = Samen.Archival.archive(person, authorize?: false)
    assert %{checked: 1, copies: 1, changed: 1} = run(apply: true)
    assert label(person) == "Contact"
  end

  test "the label of an erased person is replaced whatever it says; a store that gives no answer leaves the row" do
    erased = person("Buyer")
    {:ok, _} = Samen.Erasure.shred(erased.id, repo: @repo)
    kept = person("Grace Hopper")
    assert %{checked: 2, erased: 1, copies: 1} = run()

    Samen.Kms.FileBacked.simulate_outage(true)
    assert %{unreadable: 1, erased: 1, copies: 0, changed: 1} = run(apply: true)
    assert label(kept) == "Grace Hopper"

    Samen.Kms.FileBacked.simulate_outage(false)
    assert %{changed: 1} = run(apply: true)
    assert {label(erased), label(kept)} == {"Erased contact", "Contact"}
  end

  test "every row is seen when there are more than one page of them" do
    for n <- 1..201, do: @repo.insert_all("scp_person", [%{scp_id: Ecto.UUID.bingenerate(), scp_org_id: Ecto.UUID.bingenerate(), scp_display_name: "n#{n}", scp_inserted_at: DateTime.utc_now(), scp_updated_at: DateTime.utc_now()}])
    assert run().checked == 201
  end

  test "the report holds counts and no name" do
    person("Grace Hopper")
    dry = ClearNames.run(@where) |> ClearCopies.format(false) |> Enum.join("\n")
    assert dry =~ "1 checked, 1 repeat the name"
    assert dry =~ "nothing was changed"
    done = ClearNames.run([apply: true] ++ @where) |> ClearCopies.format(true) |> Enum.join("\n")
    assert done =~ "1 changed"
    refute dry <> done =~ ~r/grace|hopper/i
    assert ClearCopies.format([], false) == ["no resource holds a display name beside a protected name; nothing to do"]
  end
end
