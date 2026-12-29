defmodule Samen.Web.References do
  @moduledoc """
  What a screen needs for a field that points at another resource (a `ref` field of `mix samen.gen.resource`): the choices of
  its form control, and the entries that a list names. Both are read as the acting scope, so only its own organisation's.
  """
  use Gettext, backend: Samen.Web.Gettext

  require Ash.Query

  @limit 200

  @doc """
  The options of the select for `resource`, each called by its `title` field (`nil`: by its id). `current` is the id the record
  holds now: it stays a choice when it is not among the first #{@limit} or can no longer be read, so saving a form never drops it.
  """
  @spec options(module(), atom() | nil, Samen.Scope.t(), String.t() | nil, pos_integer()) :: [{String.t(), String.t()} | keyword()]
  def options(resource, title, scope, current \\ nil, limit \\ @limit) do
    records = resource |> Ash.Query.sort(title || :id) |> Ash.Query.limit(limit + 1) |> read(scope)
    {listed, more} = Enum.split(records, limit)

    current(resource, title, scope, current, listed) ++
      Enum.map(listed, &option(&1, title)) ++
      if(more == [], do: [], else: [[key: gettext("Only the first %{limit} are listed", limit: limit), value: "", disabled: true]])
  end

  @doc """
  `records` with the entries their `names` relationships point at, as far as `scope` may read them. When they cannot be read
  the records are returned as they are, and a screen shows a dash.
  """
  @spec load([struct()], [atom()], Samen.Scope.t()) :: [struct()]
  def load(records, names, scope) do
    case Ash.load(records, names, scope: scope) do
      {:ok, loaded} ->
        loaded

      {:error, reason} ->
        Samen.Observability.Failure.report(:reference_titles, scope, reason)
        records
    end
  end

  defp current(_resource, _title, _scope, nil, _listed), do: []

  defp current(resource, title, scope, id, listed) do
    if Enum.any?(listed, &(&1.id == id)) do
      []
    else
      case resource |> Ash.Query.filter(id == ^id) |> read(scope) do
        [record] -> [option(record, title)]
        [] -> [{gettext("%{record} (not available)", record: Samen.UI.Value.title(%{id: id}, nil)), id}]
      end
    end
  end

  defp read(query, scope) do
    case Ash.read(query, scope: scope) do
      {:ok, records} ->
        records

      {:error, reason} ->
        Samen.Observability.Failure.report(:reference_options, scope, reason)
        []
    end
  end

  defp option(record, title), do: {Samen.UI.Value.title(record, title), record.id}
end
