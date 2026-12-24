defmodule Samen.ClearNames do
  @moduledoc """
  Finds the contacts whose `display_name`, a plain text, repeats the full name the vault holds, and gives them a neutral one
  (`mix samen.names.clear_copies`; `docs/upgrade/from-v0.1.0.md` step D47).

  A full name is stored in the vault: it is masked where a plane may not read it, and an erasure takes it away. A plain field has neither
  property, so a label that repeats the name is replaced by `"Contact"`. It repeats the name when it holds every word of it, or when it
  consists of words of it only; capitals and punctuation do not count. The name of an erased person cannot be compared any more, so
  their label becomes `"Erased contact"` whatever it says.

  The resources are those of the framework with a plain `display_name` beside a vault-routed `full_name`, in every organisation, archived
  rows included. The report is counts and nothing else. The update writes that one column, only where it still holds the text that was
  compared: no action, workflow or webhook runs.
  """

  require Ash.Query
  import Ecto.Query, only: [from: 2]

  alias Samen.{Info, Masked, Vault}

  @neutral "Contact"
  @erased "Erased contact"
  @page 200

  @type counts :: %{
          checked: non_neg_integer(),
          copies: non_neg_integer(),
          erased: non_neg_integer(),
          unreadable: non_neg_integer(),
          changed: non_neg_integer()
        }

  @doc """
  One `{resource, counts}` for each resource looked at. Nothing is changed without `apply: true`. `:resources` or `:domains` says where to
  look; the app's own domains otherwise.

    * `copies`: the label repeats the name;
    * `erased`: the person was erased and the label is not neutral yet;
    * `unreadable`: the vault gave no answer (a lost key, an outage), so the row is left as it is;
    * `changed`: the rows that were given a neutral label.
  """
  @spec run(keyword()) :: [{module(), counts()}]
  def run(opts \\ []) do
    for resource <- resources(opts), do: {resource, sweep(resource, Keyword.get(opts, :apply, false))}
  end

  @doc "The resources `run/1` looks at."
  @spec resources(keyword()) :: [module()]
  def resources(opts \\ []), do: opts |> Samen.Erasure.Completeness.resources() |> Enum.filter(&names_a_person?/1) |> Enum.sort()

  defp names_a_person?(resource) do
    Info.framework?(resource) and match?(%{type: Ash.Type.String}, Ash.Resource.Info.attribute(resource, :display_name)) and
      Enum.any?(Samen.Pii.Info.pii_attributes(resource), &(&1.name == :full_name))
  end

  defp sweep(resource, apply?) do
    repo = AshPostgres.DataLayer.Info.repo(resource, :mutate)

    for action <- [:read, :archived], Ash.Resource.Info.action(resource, action), row <- rows(resource, action), reduce: empty() do
      counts ->
        verdict = verdict(row, repo)
        counts = counts |> bump(:checked) |> bump(verdict)
        if apply? and label(verdict), do: Map.update!(counts, :changed, &(&1 + write(resource, repo, row, label(verdict)))), else: counts
    end
  end

  defp empty, do: %{checked: 0, copies: 0, erased: 0, unreadable: 0, changed: 0}

  defp bump(counts, :fine), do: counts
  defp bump(counts, key), do: Map.update!(counts, key, &(&1 + 1))

  defp label(:copies), do: @neutral
  defp label(:erased), do: @erased
  defp label(_verdict), do: nil

  defp rows(resource, action) do
    Stream.resource(
      fn -> nil end,
      fn last ->
        case page(resource, action, last) do
          [] -> {:halt, last}
          rows -> {rows, List.last(rows).id}
        end
      end,
      fn _last -> :ok end
    )
  end

  defp page(resource, action, last) do
    query = resource |> Ash.Query.for_read(action) |> Ash.Query.select([:id, :display_name, :full_name]) |> Ash.Query.sort(:id) |> Ash.Query.limit(@page)
    query = if last, do: Ash.Query.filter(query, id > ^last), else: query
    # authz-scope: an operator's step over every organisation; it reports counts and writes a fixed text
    Ash.read!(query, authorize?: false)
  end

  defp verdict(%{display_name: label}, _repo) when label in [nil, "", @neutral, @erased], do: :fine

  defp verdict(%{full_name: %Masked{} = name} = row, repo) do
    case Vault.reveal(name, repo, subject_id: row.id) do
      {:ok, stored} -> if repeats?(row.display_name, stored), do: :copies, else: :fine
      {:error, :shredded} -> :erased
      {:error, _reason} -> :unreadable
    end
  end

  defp verdict(_row, _repo), do: :fine

  defp repeats?(label, stored) do
    name = stored |> Jason.decode!() |> Map.values() |> Enum.map_join(" ", &to_string/1) |> words()
    label = words(label)
    name != [] and label != [] and (name -- label == [] or Enum.all?(label, &(&1 in name)))
  end

  defp words(text), do: text |> String.downcase() |> String.split(~r/[^\p{L}\p{M}\p{N}]+/u, trim: true)

  defp write(resource, repo, row, text) do
    {changed, _} = repo.update_all(from(r in resource, where: r.id == ^row.id and r.display_name == ^row.display_name), set: [display_name: text])
    changed
  end
end
