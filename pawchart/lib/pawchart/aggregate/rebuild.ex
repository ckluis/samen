# authz-scope-file: rebuilds the cross-tenant aggregate table from all clinics' animals; it writes counts, never a person's data
defmodule PawChart.Aggregate.Rebuild do
  @moduledoc """
  Counts `PawChart.Aggregate.PatientVolumeBySpecies` from the animals of every clinic, in one transaction that replaces the rows.

  It reads two columns, the species and the organisation, and writes the species with two counts. The species is free text that a
  clinic types, and the word would be read across clinics, so only the words of a fixed list are written: another word counts as
  `other`, no word as `unknown`. Whether a count is shown is decided when it is read (`Samen.Aggregate.read_all/2`). `PawChart.Jobs.AggregateWorker` runs it every ten minutes.
  """

  # what a clinic may write => the word of the row
  @species %{
    "dog" => "canine", "canine" => "canine", "cat" => "feline", "feline" => "feline", "horse" => "equine", "equine" => "equine",
    "bird" => "avian", "avian" => "avian", "rabbit" => "rabbit", "reptile" => "reptile", "cow" => "bovine", "bovine" => "bovine",
    "" => "unknown"
  }

  @doc "Counts again; returns the number of rows."
  @spec run(module()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run(repo \\ PawChart.Repo) do
    repo.transaction(fn ->
      repo.query!("DELETE FROM pag_patient_volume_by_species", [])

      %{num_rows: rows} =
        repo.query!(
          """
          INSERT INTO pag_patient_volume_by_species
            (pag_species, pag_clinic_count, pag_pet_count, pag_refreshed_at, pag_inserted_at, pag_updated_at)
          SELECT COALESCE(known.word, 'other'), COUNT(DISTINCT pet_org_id)::int, COUNT(*)::int, now(), now(), now()
          FROM pet_pet LEFT JOIN unnest($1::text[], $2::text[]) AS known(typed, word) ON known.typed = lower(btrim(COALESCE(pet_species, '')))
          GROUP BY 1
          """,
          [Map.keys(@species), Map.values(@species)]
        )

      rows
    end)
  end
end
