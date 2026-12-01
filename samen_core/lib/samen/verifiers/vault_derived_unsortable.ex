defmodule Samen.Verifiers.VaultDerivedUnsortable do
  @moduledoc """
  Compile-time Spark verifier: lists sort and filter by fields stored in clear; vault-routed fields appear in responses
  but are never sort or filter keys.

  A vault-routed attribute is `sortable?: false, filterable?: false` (`Samen.Transformers.MaterializePii`). A public
  aggregate or expression calculation is a sort and filter key of its own, so one that derives its value from a
  vault-routed field would reopen what the attribute closes. This verifier makes the resource fail to compile unless that
  aggregate or calculation declares `sortable?: false` and `filterable?: false` too:

    * a public aggregate whose `field` is a vault-routed attribute of the aggregate's destination resource;
    * a public expression calculation that references a vault-routed attribute, on the resource itself or through a
      relationship path (`Ash.Filter.list_refs/1`).

  It is inert for a resource that has neither.
  """
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    offenders =
      aggregate_offenders(dsl_state) ++ calculation_offenders(dsl_state)

    case offenders do
      [] -> :ok
      [{kind, name, field} | _] -> {:error, Spark.Error.DslError.exception(dsl_error_opts(module, kind, name, field))}
    end
  end

  @doc """
  The pure detection. `derived` is the aggregate or calculation (anything with `public?`, `sortable?` and `filterable?`);
  `vault_routed?` says whether what it derives from is vault-routed. True when it is public, derives from a vault-routed
  field and leaves either flag on.
  """
  @spec offending?(map(), boolean()) :: boolean()
  def offending?(derived, vault_routed?) do
    vault_routed? and derived.public? and not (derived.sortable? == false and derived.filterable? == false)
  end

  @doc "The `Spark.Error.DslError` opts for a derived `kind` (`:aggregate` or `:calculation`) `name` over vault-routed `field`."
  @spec dsl_error_opts(module(), :aggregate | :calculation, atom(), atom()) :: keyword()
  def dsl_error_opts(module, kind, name, field) do
    [
      module: module,
      path: [:"#{kind}s", name],
      message:
        "resource #{inspect(module)} declares public #{kind} #{inspect(name)} over vault-routed field " <>
          "#{inspect(field)} without `sortable? false` and `filterable? false`. Lists sort and filter by fields " <>
          "stored in clear; a vault-routed field appears in responses but is never a sort or filter key, and a " <>
          "#{kind} derived from one is a key of its own. Declare both flags on #{inspect(name)}, or make it not public."
    ]
  end

  defp aggregate_offenders(dsl_state) do
    dsl_state
    |> Verifier.get_entities([:aggregates])
    |> Enum.filter(&match?(%Ash.Resource.Aggregate{}, &1))
    |> Enum.flat_map(fn aggregate ->
      with field when is_atom(field) <- aggregate.field,
           {:ok, destination} <- destination(dsl_state, aggregate.relationship_path),
           true <- offending?(aggregate, vault_routed?(dsl_state, destination, field)) do
        [{:aggregate, aggregate.name, field}]
      else
        _ -> []
      end
    end)
  end

  defp calculation_offenders(dsl_state) do
    dsl_state
    |> Verifier.get_entities([:calculations])
    |> Enum.filter(&match?(%Ash.Resource.Calculation{calculation: {Ash.Resource.Calculation.Expression, _}}, &1))
    |> Enum.flat_map(fn %Ash.Resource.Calculation{calculation: {_, opts}} = calculation ->
      vault_ref =
        opts
        |> Keyword.get(:expr)
        |> Ash.Filter.list_refs()
        |> Enum.filter(&is_atom(&1.attribute))
        |> Enum.find_value(fn ref ->
          with {:ok, destination} <- destination(dsl_state, ref.relationship_path || []),
               true <- vault_routed?(dsl_state, destination, ref.attribute) do
            ref.attribute
          else
            _ -> nil
          end
        end)

      if vault_ref && offending?(calculation, true), do: [{:calculation, calculation.name, vault_ref}], else: []
    end)
  end

  # The resource a relationship path ends at, starting from the resource being verified (whose relationships are read
  # from its DSL state: the module is not compiled yet). `:self` stands for the resource being verified.
  defp destination(_dsl_state, []), do: {:ok, :self}

  defp destination(dsl_state, [first | rest]) do
    relationships = Verifier.get_entities(dsl_state, [:relationships])

    case Enum.find(relationships, &(&1.name == first)) do
      %{destination: destination} -> walk(destination, rest)
      _ -> :error
    end
  end

  defp walk(resource, []), do: {:ok, resource}

  defp walk(resource, [name | rest]) do
    with {:module, ^resource} <- Code.ensure_compiled(resource),
         %{destination: next} <- Ash.Resource.Info.relationship(resource, name) do
      walk(next, rest)
    else
      _ -> :error
    end
  end

  # The vault-routed names are read from the DECLARATION (the `pii` section), never from a storage-column heuristic.
  defp vault_routed?(dsl_state, :self, field) do
    dsl_state
    |> Verifier.get_entities([:pii])
    |> Enum.any?(&(match?(%Samen.Pii.Attribute{}, &1) and &1.name == field))
  end

  defp vault_routed?(_dsl_state, resource, field) do
    case Code.ensure_compiled(resource) do
      {:module, ^resource} -> Samen.Pii.Info.vault_routed?(resource, field)
      _ -> false
    end
  end
end
