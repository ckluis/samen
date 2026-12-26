defmodule Samen.OperatorFields.Required do
  @moduledoc false
  # Refuses a write that leaves a required operator field empty, when a person or an API key makes it. The framework's own writes
  # do not know the field and are not asked.
  #
  #   * A person's write says so (`Samen.OperatorFields.person_context/0`): the forms that show the field and the CSV import. The
  #     record has the field filled in afterwards, or the write is refused.
  #   * An API key's create must fill it in. Its update may leave it alone, and may not empty it: a record can be older than the field.
  #
  # Added to the resource by `Samen.Transformers.OperatorFieldsRules`.
  use Ash.Resource.Change

  alias Ash.Error.Changes.Required
  alias Samen.OperatorFields
  alias Samen.Pii.Plaintext
  alias Samen.Type.Address

  @impl true
  def change(changeset, _opts, context), do: Enum.reduce(missing(changeset, context), changeset, &Ash.Changeset.add_error(&2, error(changeset, &1)))

  @impl true
  def atomic(changeset, _opts, context) do
    case missing(changeset, context) do
      [] -> :ok
      [name | _] -> {:error, error(changeset, name)}
    end
  end

  @impl true
  def batch_change(changesets, opts, context), do: Enum.map(changesets, &change(&1, opts, context))

  defp error(changeset, name), do: Required.exception(field: name, type: :attribute, resource: changeset.resource)

  defp missing(changeset, context) do
    person? = match?(%{samen_person_write: true}, changeset.context)
    key? = match?(%{api_key: %{}}, actor(context, changeset))

    if person? or key?,
      do: for(name <- OperatorFields.required(changeset.resource), empty?(changeset, name, person?), not refused?(changeset, name), do: name),
      else: []
  end

  # a value that did not fit the type has its own error
  defp refused?(changeset, name), do: Enum.any?(changeset.errors, &(Map.get(&1, :field) == name))

  defp empty?(changeset, name, person?) do
    case OperatorFields.written(changeset, name) do
      {:ok, value} -> blank?(value)
      :error -> changeset.action_type == :create or (person? and is_nil(Map.get(changeset.data, name)))
    end
  end

  # a vaulted value is in its wrapper until the vault has it; an address is empty when each of its parts is
  defp blank?(%Plaintext{value: value}), do: blank?(value)
  defp blank?(%Address{} = address), do: address |> Map.from_struct() |> blank?()
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(value) when is_map(value) and not is_struct(value), do: value |> Map.values() |> Enum.all?(&blank?/1)
  defp blank?(value), do: is_nil(value)

  defp actor(%{actor: actor}, _changeset) when is_map(actor), do: actor
  defp actor(_context, changeset), do: get_in(changeset.context, [:private, :actor])
end
