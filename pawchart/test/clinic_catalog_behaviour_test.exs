defmodule PawChart.ClinicCatalogBehaviourTest do
  @moduledoc "Catalog text of pawchart's own tables, pinned to behaviour. Every RED step pairs with a CONTROL."
  use PawChart.DataCase, async: false

  alias PawChart.Aggregate.PatientVolumeBySpecies
  alias PawChart.Clinic.{Patient, Pet}
  alias Samen.AI.Catalog

  defp table(resource) do
    name = AshPostgres.DataLayer.Info.table(resource)
    Enum.find(Catalog.schema()["tables"], &(&1["table_name"] == name))
  end

  defp field(resource, name), do: Enum.find(table(resource)["fields"], &(&1["logical_name"] == name))
  defp said(resource, name), do: field(resource, name)["description"]
  defp actor(org, role \\ :member), do: %{id: Ash.UUID.generate(), org_id: org, role: role, verified?: true, kind: :tenant, plane: :tenant}
  defp create(resource, org, attrs), do: resource |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor(org)) |> Ash.create()

  test "every table of pawchart is described" do
    assert length(Catalog.schema()["tables"]) > 60
    assert Enum.filter(Catalog.schema()["tables"], &(&1["description"] in [nil, ""])) == []
  end

  test "a pet: its owner is of the same clinic, its nature is one of four words, its weight is in kilograms" do
    owner_text = Enum.find(table(Pet)["relationships"], &(&1["name"] == "owner"))["description"]
    assert owner_text =~ "a write is refused unless they are in the same organization"
    assert said(Pet, "temperament") =~ "docile, anxious, aggressive, or unknown, the default"
    assert field(Pet, "weight_kg")["units"] == "kilograms"

    org = Ash.UUID.generate()
    person = %{full_name: %{first: "Olivia", last: "Ownerton"}}
    {:ok, foreign} = create(Patient, Ash.UUID.generate(), person)
    {:ok, own} = create(Patient, org, person)

    # RED: an owner of another clinic, a word outside the list; CONTROL: an owner of this one
    assert {:error, _} = create(Pet, org, %{name: "Biscuit", owner_id: foreign.id})
    assert {:error, _} = create(Pet, org, %{name: "Biscuit", temperament: :grumpy})
    assert {:ok, %{temperament: :unknown}} = create(Pet, org, %{name: "Biscuit", owner_id: own.id})
  end

  test "the number of the chip is clear to the clinic and masked to support, the name of the animal is stored in clear" do
    assert said(Pet, "microchip") =~ "read in clear on the owning organization's tenant plane, masked on other planes unless a reveal grant covers it"
    assert said(Pet, "name") =~ "stored in clear"
    org = Ash.UUID.generate()
    {:ok, pet} = create(Pet, org, %{name: "Biscuit", microchip: "985-CHIP"})
    read = fn actor -> Pet |> Ash.Query.ensure_selected([:microchip]) |> Ash.read!(actor: actor) |> Enum.find(&(&1.id == pet.id)) end

    # CONTROL: the clinic; RED: support without a grant
    assert %{name: "Biscuit", microchip: "985-CHIP"} = read.(actor(org))
    support = Map.merge(actor(org), %{plane: :operator, impersonation: %{session_id: "s-1"}})
    assert %{name: "Biscuit", microchip: %Samen.Masked{}} = read.(support)
  end

  test "marketing_opt_in is off until the person agrees" do
    assert said(Patient, "marketing_opt_in") =~ "off by default"
    assert {:ok, %{marketing_opt_in: false}} = create(Patient, Ash.UUID.generate(), %{full_name: %{first: "A", last: "B"}})
  end

  test "the count of animals is withheld for too few clinics, and no clinic reads it" do
    assert said(PatientVolumeBySpecies, "pet_count") =~ "It is withheld when the count of organizations behind it is below the privacy floor."
    assert table(PatientVolumeBySpecies)["description"] =~ "Read by the operator's token-blind aggregate actor only."

    for {species, clinics} <- [{"axolotl", 1}, {"canine", 50}] do
      PawChart.Repo.query!(
        "INSERT INTO pag_patient_volume_by_species (pag_id, pag_species, pag_clinic_count, pag_pet_count, pag_refreshed_at, pag_inserted_at, pag_updated_at) VALUES (gen_random_uuid(), $1, $2, 90, now(), now(), now())",
        [species, clinics]
      )
    end

    {:ok, rows} = Samen.Aggregate.read_all(PatientVolumeBySpecies)
    by = Map.new(rows, &{&1.species, &1.pet_count})
    assert %Samen.Aggregate.Suppressed{} = by["axolotl"]
    assert by["canine"] == 90
    owner = actor(Ash.UUID.generate(), :owner)
    assert match?({:error, _}, Ash.read(PatientVolumeBySpecies, actor: owner)) or Ash.read!(PatientVolumeBySpecies, actor: owner) == []
  end

  test "the counts of animals: words of the fixed list only, one row for each, counted by the scheduled job" do
    [one, two] = [Ash.UUID.generate(), Ash.UUID.generate()]
    for {org, species} <- [{one, "Dog "}, {two, "canine"}, {two, "canine"}, {one, "Rex of Mrs. Ownerton"}, {two, nil}], do: {:ok, _} = create(Pet, org, %{name: "Animal", species: species})

    PawChart.Repo.query!("INSERT INTO pag_patient_volume_by_species (pag_species, pag_inserted_at, pag_updated_at) VALUES ('stale', now(), now())")
    assert :ok = PawChart.Jobs.AggregateWorker.perform(%Oban.Job{})

    counted = "SELECT pag_species, pag_clinic_count, pag_pet_count FROM pag_patient_volume_by_species ORDER BY 1"
    assert PawChart.Repo.query!(counted).rows == [["canine", 2, 3], ["other", 1, 1], ["unknown", 1, 1]]

    # the operator's read: a count behind which there is one clinic is withheld
    {:ok, rows} = Samen.Aggregate.read_all(PatientVolumeBySpecies)
    shown = Map.new(rows, &{&1.species, &1.pet_count})
    assert shown["canine"] == 3
    assert Samen.Aggregate.Suppressed.suppressed?(shown["other"])
  end

  test "the cross-tenant counts are scheduled with the framework's own jobs" do
    opts = [repo: PawChart.Repo, plugins: [Oban.Plugins.Pruner]] |> PawChart.Jobs.AggregateWorker.schedule() |> Samen.Jobs.install_defaults()
    assert [{_, cron}] = Enum.filter(opts[:plugins], &match?({Oban.Plugins.Cron, _}, &1))
    assert PawChart.Jobs.AggregateWorker in Enum.map(cron[:crontab], &elem(&1, 1))
    assert Samen.Jobs.default_crontab() -- cron[:crontab] == []
    assert Oban.Plugins.Pruner in opts[:plugins]
    assert PawChart.Jobs.AggregateWorker.schedule(plugins: false) == [plugins: false]
  end
end
