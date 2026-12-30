defmodule Samen.Dsar.Records do
  @moduledoc false
  # The records behind a subject export (`Samen.Dsar.export_subject/2`), and the list of what the export does not hold.
  #
  # A vault subject is ONE record: `pii_vault.subject_id` is the primary key of the record that owns the field. The vault
  # itself names neither the record nor its organisation, so `locate/4` looks the record up in the registered domains
  # (`Samen.HostDomains`) by that key. The lookup is a bare query, not an Ash read: an archived record is found too, and
  # nothing is revealed.
  #
  # The lookup answers three things: which organisation owns the record, whether the record is archived, and which vault
  # tokens the record holds now (every write of a vaulted field stores a new vault row, so the rows a record no longer
  # points at are earlier values).

  import Ecto.Query, only: [from: 2]

  alias Samen.Erasure.Completeness
  alias Samen.Masked
  alias Samen.RowSecurity

  @type organization :: %{
          checked: boolean(),
          reason: nil | :no_registered_resources | :no_record | :record_without_organization,
          note: String.t()
        }

  @type located :: %{
          records: [%{resource: String.t(), org_id: String.t() | nil, archived_at: DateTime.t() | nil, suite_off: Samen.Suites.id() | nil}],
          organization: organization(),
          modules: [module()],
          tokens: MapSet.t(String.t()) | nil
        }

  @notes %{
    nil => "Every record found for this id belongs to the organisation the export was asked for.",
    no_registered_resources:
      "Not checked: the app registers no resource that holds protected fields, so the organisation that owns this id is unknown.",
    no_record: "Not checked: no record with this id was found, so the organisation that owned it is unknown.",
    record_without_organization:
      "Not checked: the record with this id belongs to no organisation, so nothing says the organisation asking owns it."
  }

  @doc "Every Ash resource of `domains` (default: the app's registered domains)."
  @spec resources([module()] | nil) :: [module()]
  def resources(domains) do
    (domains || Samen.HostDomains.registry())
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
  end

  @doc """
  Find the records whose primary key is `subject_id` among `resources` and decide the organisation check.

  `{:error, :subject_not_in_org}` when any record found belongs to another organisation. Otherwise `{:ok, located}`:
  `organization.checked` is true only when a record was found and it names `org_id`. A database that cannot be read
  raises: an export is not built on a lookup that did not run.
  """
  @spec locate(String.t(), String.t(), Ecto.Repo.t(), [module()]) :: {:ok, located()} | {:error, :subject_not_in_org}
  def locate(subject_id, org_id, repo, resources) do
    RowSecurity.across("to refuse a person of another organization", fn ->
      holders = Enum.filter(resources, &holds_protected_fields?/1)
      found = Enum.flat_map(holders, &find(&1, subject_id, repo))
      orgs = Enum.map(found, & &1.org_id)

      cond do
        Enum.any?(orgs, &(&1 != nil and &1 != org_id)) -> {:error, :subject_not_in_org}
        org_id in orgs -> {:ok, located(found, nil)}
        holders == [] -> {:ok, located(found, :no_registered_resources)}
        found == [] -> {:ok, located(found, :no_record)}
        true -> {:ok, located(found, :record_without_organization)}
      end
    end)
  end

  # the reader of the export sees rows the app shows nowhere
  defp suite_off(resource), do: if(Samen.Suites.on?(resource), do: nil, else: Samen.Suites.id_of(resource))

  defp located(found, reason) do
    %{
      records: Enum.map(found, &%{resource: inspect(&1.resource), org_id: &1.org_id, archived_at: &1.archived_at, suite_off: suite_off(&1.resource)}),
      organization: %{checked: reason == nil, reason: reason, note: Map.fetch!(@notes, reason)},
      modules: Enum.map(found, & &1.resource),
      # with no record there is nothing to compare a vault row with
      tokens: if(found == [], do: nil, else: found |> Enum.flat_map(& &1.tokens) |> MapSet.new())
    }
  end

  @doc "Does `resource` keep protected fields in the database under a key of one column, the vault subject?"
  @spec holds_protected_fields?(module()) :: boolean()
  def holds_protected_fields?(resource) do
    postgres?(resource) and Samen.Pii.Info.fields(resource) != [] and
      match?([_], Ash.Resource.Info.primary_key(resource))
  end

  defp postgres?(resource), do: Ash.Resource.Info.data_layer(resource) == AshPostgres.DataLayer

  defp find(resource, subject_id, repo) do
    [pk] = Ash.Resource.Info.primary_key(resource)
    pii = Enum.map(Samen.Pii.Info.fields(resource), & &1.name)
    extra = Enum.filter([:org_id, :archived_at], &attribute(resource, &1))

    case cast(resource, pk, subject_id) do
      {:ok, id} ->
        query = from(r in source(resource), where: field(r, ^pk) == ^id, select: map(r, ^(extra ++ pii)))

        for row <- repo.all(query) do
          %{
            resource: resource,
            org_id: row[:org_id] && to_string(row[:org_id]),
            archived_at: row[:archived_at],
            tokens: for(name <- pii, %Masked{token: token} <- [row[name]], do: token)
          }
        end

      # an id that is not of the key's type names no record of this resource
      :error ->
        []
    end
  end

  @doc """
  What this export does not hold, named: one entry per kind, with the resources or columns concerned.

  Derived from the same discovery the erasure gate uses (`Samen.Erasure.Completeness.discover/1`), so a kind of data the
  erasure knows about cannot be missing here. `:other_records` is always present.
  """
  @spec not_included(String.t(), String.t(), Ecto.Repo.t(), [module()], located()) :: [map()]
  def not_included(subject_id, org_id, repo, resources, located) do
    RowSecurity.with_org(org_id, fn ->
      residues = Completeness.discover(resources: Enum.filter(resources, &postgres?/1))

      Enum.concat([
        unknown_resources(resources),
        record_columns(located.modules, residues),
        lookup_indexes(located.modules, residues),
        custom_fields(residues),
        files(residues, subject_id, org_id, repo),
        reviewed_columns(repo),
        transcripts(residues),
        [
          %{
            kind: :other_records,
            note:
              "This export covers one record. Other records about the same person, in this organisation or another, have " <>
                "their own ids and are exported one by one."
          }
        ]
      ])
    end)
  end

  defp unknown_resources([]) do
    [%{kind: :unknown_resources, note: "The app registers no resources, so this list cannot name what else it holds."}]
  end

  defp unknown_resources(_resources), do: []

  defp record_columns(modules, residues) do
    named_elsewhere = Enum.map(residues.derived_linkable ++ residues.custom_bag, &{&1.resource, &1.column})

    for resource <- modules do
      pii = Enum.map(Samen.Pii.Info.fields(resource), & &1.name)

      columns =
        for attr <- Ash.Resource.Info.attributes(resource),
            attr.name not in pii,
            {resource, to_string(attr.source || attr.name)} not in named_elsewhere,
            do: to_string(attr.name)

      %{
        kind: :record_columns,
        resource: inspect(resource),
        columns: Enum.sort(columns),
        note: "Columns of the record that are stored in clear, outside the vault. Read them from the record itself."
      }
    end
  end

  defp lookup_indexes(modules, residues) do
    for %{resource: resource} = r <- residues.derived_linkable, resource in modules do
      %{
        kind: :lookup_index,
        resource: inspect(resource),
        columns: [to_string(r.column)],
        note: "A one-way index of a protected value, used to find the record. The value cannot be read from it."
      }
    end
  end

  defp custom_fields(%{custom_bag: []}), do: []

  defp custom_fields(%{custom_bag: bags}) do
    [
      %{
        kind: :custom_fields,
        resources: names(bags),
        note: "Fields the organisation defined itself, kept on each record."
      }
    ]
  end

  defp files(%{storage_key: []}, _subject_id, _org_id, _repo), do: []

  defp files(%{storage_key: holders}, subject_id, org_id, repo) do
    linked = Enum.filter(holders, & &1.subject_field)

    [
      %{
        kind: :files,
        resources: names(holders),
        count: linked |> Enum.map(&count_files(&1, subject_id, org_id, repo)) |> Enum.sum(),
        note: "Uploaded files. The count is of this organisation's files that name this id as uploader or as the person concerned."
      }
    ]
  end

  defp count_files(%{resource: resource, subject_field: field}, subject_id, org_id, repo) do
    with {:ok, id} <- cast(resource, field, subject_id),
         {:ok, query} <- in_org(from(r in source(resource), where: field(r, ^field) == ^id), resource, org_id) do
      [count] = repo.all(from(r in query, select: count()))
      count
    else
      :error -> 0
    end
  end

  defp in_org(query, resource, org_id) do
    if attribute(resource, :org_id) do
      with {:ok, org} <- cast(resource, :org_id, org_id), do: {:ok, from(r in query, where: r.org_id == ^org)}
    else
      {:ok, query}
    end
  end

  defp reviewed_columns(repo) do
    case Samen.NonPii.entries(repo: repo) do
      [] ->
        []

      entries ->
        [
          %{
            kind: :reviewed_columns,
            columns: Enum.map(entries, &"#{&1.table_name}.#{&1.column_name}"),
            note: "Columns about people that a review cleared to be stored in clear."
          }
        ]
    end
  end

  defp transcripts(%{transcript: []}), do: []

  defp transcripts(%{transcript: transcripts}) do
    [
      %{
        kind: :agent_transcripts,
        resources: names(transcripts),
        note: "What an AI agent read and wrote is kept per run, under the run's own id, not under the person's."
      }
    ]
  end

  defp names(residues), do: residues |> Enum.map(&inspect(&1.resource)) |> Enum.uniq() |> Enum.sort()

  @doc false
  def source(resource), do: {AshPostgres.DataLayer.Info.table(resource), resource}

  defp attribute(resource, name), do: Ash.Resource.Info.attribute(resource, name)

  @doc false
  @spec cast(module(), atom(), term()) :: {:ok, term()} | :error
  def cast(resource, name, value) do
    attr = attribute(resource, name)

    case Ash.Type.cast_input(attr.type, value, attr.constraints) do
      {:ok, cast} when not is_nil(cast) -> {:ok, cast}
      _ -> :error
    end
  end
end
