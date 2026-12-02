defmodule Samen.Transformers.VaultDerivedUnsortable do
  @moduledoc """
  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter
  keys.

  A vault-routed attribute is `sortable?: false, filterable?: false` (`Samen.Transformers.MaterializePii`). A public
  aggregate or expression calculation is a sort and filter key of its own, so one that derives its value from a
  vault-routed field would reopen what the attribute closes. This transformer makes the resource fail to compile (a
  `Spark.Error.DslError`, which aborts the build; a Spark verifier only warns) unless that aggregate or calculation
  declares `sortable?: false` and `filterable?: false` too:

    * a public aggregate whose `field` is a vault-routed attribute of the aggregate's destination resource;
    * a public expression calculation that references a vault-routed attribute, on the resource itself or through a
      relationship path (`Ash.Filter.list_refs/1`).

  It is inert for a resource that has neither, and for an aggregate or calculation that already declares both flags.

  ## A destination that is not compiled yet

  The destination of a relationship path is read from its compiled module. When the compiler cannot provide it
  (`Code.ensure_compiled/1` answers an error: two resources whose relationships point at each other and are compiled
  together, a destination defined later in the same file, a module that does not exist), the check is not guessed: the
  resource fails to compile with a message that names the aggregate or calculation and says to declare both flags on it.
  Declaring them removes the need to look at the destination, so the cycle compiles.
  """
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def before?(_), do: false

  @impl true
  def after?(Samen.Transformers.MaterializePii), do: true
  def after?(_), do: false

  @impl true
  def transform(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)

    case find_offender(dsl_state) do
      nil ->
        {:ok, dsl_state}

      {:offender, kind, name, field} ->
        {:error, Spark.Error.DslError.exception(dsl_error_opts(module, kind, name, field))}

      {:unverifiable, kind, name, destination} ->
        {:error, Spark.Error.DslError.exception(unverifiable_error_opts(module, kind, name, destination))}
    end
  end

  @doc """
  The pure detection. `derived` is the aggregate or calculation (anything with `public?`, `sortable?` and `filterable?`);
  `vault_routed?` says whether what it derives from is vault-routed. True when it is public, derives from a vault-routed
  field and leaves either flag on.
  """
  @spec offending?(map(), boolean()) :: boolean()
  def offending?(derived, vault_routed?) do
    vault_routed? and needs_flags?(derived)
  end

  # Public, and not already closed as a sort and filter key.
  defp needs_flags?(derived), do: derived.public? and not (derived.sortable? == false and derived.filterable? == false)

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

  @doc "The `Spark.Error.DslError` opts for a `kind` `name` whose destination resource cannot be compiled yet."
  @spec unverifiable_error_opts(module(), :aggregate | :calculation, atom(), module()) :: keyword()
  def unverifiable_error_opts(module, kind, name, destination) do
    [
      module: module,
      path: [:"#{kind}s", name],
      message:
        "resource #{inspect(module)} declares public #{kind} #{inspect(name)} over #{inspect(destination)}, which cannot be " <>
          "compiled before #{inspect(module)} (its relationships lead back here, or it is not defined), so whether the #{kind} derives from a " <>
          "vault-routed field cannot be checked. Declare `sortable? false` and `filterable? false` on #{inspect(name)}, " <>
          "or make it not public."
    ]
  end

  defp find_offender(dsl_state) do
    find_aggregate_offender(dsl_state) || find_calculation_offender(dsl_state)
  end

  defp find_aggregate_offender(dsl_state) do
    dsl_state
    |> Transformer.get_entities([:aggregates])
    |> Enum.filter(&match?(%Ash.Resource.Aggregate{}, &1))
    |> Enum.filter(&needs_flags?/1)
    |> Enum.find_value(fn aggregate ->
      with field when is_atom(field) <- aggregate.field do
        judge(dsl_state, :aggregate, aggregate.name, aggregate.relationship_path, field)
      else
        _ -> nil
      end
    end)
  end

  defp find_calculation_offender(dsl_state) do
    dsl_state
    |> Transformer.get_entities([:calculations])
    |> Enum.filter(&match?(%Ash.Resource.Calculation{calculation: {Ash.Resource.Calculation.Expression, _}}, &1))
    |> Enum.filter(&needs_flags?/1)
    |> Enum.find_value(fn %Ash.Resource.Calculation{calculation: {_, opts}} = calculation ->
      opts
      |> Keyword.get(:expr)
      |> Ash.Filter.list_refs()
      |> Enum.filter(&is_atom(&1.attribute))
      |> Enum.find_value(fn ref ->
        judge(dsl_state, :calculation, calculation.name, ref.relationship_path || [], ref.attribute)
      end)
    end)
  end

  # nil when `field` reached through `path` is not vault-routed (or the destination is not a module at all).
  defp judge(dsl_state, kind, name, path, field) do
    case destination(dsl_state, path) do
      {:ok, destination} ->
        if vault_routed?(dsl_state, destination, field), do: {:offender, kind, name, field}

      {:unavailable, destination} ->
        {:unverifiable, kind, name, destination}

      :error ->
        nil
    end
  end

  # The resource a relationship path ends at, starting from the resource being compiled (whose relationships are read from
  # its DSL state). `:self` stands for the resource being compiled.
  defp destination(_dsl_state, []), do: {:ok, :self}

  defp destination(dsl_state, [first | rest]) do
    relationships = Transformer.get_entities(dsl_state, [:relationships])

    case Enum.find(relationships, &(&1.name == first)) do
      %{destination: destination} -> walk(destination, rest)
      _ -> :error
    end
  end

  defp walk(resource, rest) do
    case Code.ensure_compiled(resource) do
      {:module, ^resource} -> walk_compiled(resource, rest)
      {:error, _reason} -> {:unavailable, resource}
    end
  end

  defp walk_compiled(resource, []), do: {:ok, resource}

  defp walk_compiled(resource, [name | rest]) do
    case Ash.Resource.Info.relationship(resource, name) do
      %{destination: next} -> walk(next, rest)
      _ -> :error
    end
  end

  # The vault-routed names are read from the DECLARATION (the `pii` section), never from a storage-column heuristic.
  defp vault_routed?(dsl_state, :self, field) do
    dsl_state
    |> Transformer.get_entities([:pii])
    |> Enum.any?(&(match?(%Samen.Pii.Attribute{}, &1) and &1.name == field))
  end

  defp vault_routed?(_dsl_state, resource, field), do: Samen.Pii.Info.vault_routed?(resource, field)
end
