defmodule Samen.Transformers.OperatorFields do
  @moduledoc """
  Adds the operator's fields (`Samen.OperatorFields`) to a resource: a clear one as an attribute, a vaulted one as a
  `pii_attribute`, so that masking, export and erasure treat it as any other. Both are optional and not public.

  It runs before `Samen.Transformers.MaterializePii` and `Samen.Transformers.AbbrevStorage`, which give each its column.

  An attribute of the resource itself may not start with `x_`: that prefix keeps the framework's names and the operator's apart.
  """
  use Spark.Dsl.Transformer

  alias Samen.OperatorFields
  alias Spark.Dsl.Transformer

  @impl true
  # so that the attribute of a `belongs_to` is checked too
  def after?(other), do: other == Ash.Resource.Transformers.BelongsToAttribute

  @impl true
  def before?(other), do: other in [Samen.Transformers.MaterializePii, Samen.Transformers.AbbrevStorage]

  @impl true
  def transform(dsl_state) do
    pii = Enum.filter(Transformer.get_entities(dsl_state, [:pii]), &match?(%Samen.Pii.Attribute{}, &1))
    names = Enum.map(Transformer.get_entities(dsl_state, [:attributes]) ++ pii, & &1.name)
    fields = Samen.Info.operator_fields(dsl_state)

    cond do
      own = Enum.find(names, &OperatorFields.name?/1) ->
        refuse(dsl_state, own, "names that start with `x_` belong to the operator's fields (`config :samen_core, :operator_fields`). Name this attribute without the prefix.")

      fields == [] ->
        {:ok, dsl_state}

      OperatorFields.sign_in?(names) ->
        refuse(dsl_state, hd(fields).name, "this resource holds sign-in data and takes no operator field. Declare it on the person or the organisation instead.")

      Transformer.get_option(dsl_state, [:postgres], :table) == nil ->
        refuse(dsl_state, hd(fields).name, "this resource has no table, so an operator field would have no column.")

      true ->
        {:ok, Enum.reduce(fields, dsl_state, &add/2)}
    end
  end

  defp refuse(dsl_state, name, message) do
    {:error, Spark.Error.DslError.exception(module: Transformer.get_persisted(dsl_state, :module), path: [:attributes, name], message: message)}
  end

  defp add(%{vault: nil} = field, dsl_state) do
    type = OperatorFields.ash_type(field.type)
    {:ok, constraints} = Ash.Type.init(type, if(field.values, do: [one_of: field.values], else: []))

    attribute = %Ash.Resource.Attribute{
      name: field.name,
      type: type,
      constraints: constraints,
      description: field.label,
      allow_nil?: true,
      public?: false,
      # a read answers it with the public attributes; without this it would have to be asked for by name
      select_by_default?: true,
      writable?: true
    }

    Transformer.add_entity(dsl_state, [:attributes], attribute, type: :append)
  end

  defp add(field, dsl_state) do
    declared = for %Samen.Pii.Vault{name: name} <- Transformer.get_entities(dsl_state, [:pii]), do: name
    dsl_state = if field.vault in declared, do: dsl_state, else: Transformer.add_entity(dsl_state, [:pii], %Samen.Pii.Vault{name: field.vault})
    attribute = %Samen.Pii.Attribute{name: field.name, type: OperatorFields.ash_type(field.type), vault: field.vault, description: field.label}
    Transformer.add_entity(dsl_state, [:pii], attribute, type: :append)
  end
end
