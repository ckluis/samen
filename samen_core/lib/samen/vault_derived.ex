defmodule Samen.VaultDerived do
  @moduledoc """
  The one walk that finds a public aggregate or expression calculation derived from a vault-routed field.

  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter keys.
  A vault-routed attribute is `sortable?: false, filterable?: false` (`Samen.Transformers.MaterializePii`). A public aggregate
  or expression calculation is a sort and filter key of its own, so one that derives its value from a vault-routed field must
  declare both flags too. What it derives from is found in these places:

    * a calculation's expression names an attribute (`label`, `owner.dob`);
    * a resource aggregate (`first`, `list`, `max`, `min`, `sum`, `avg`, `custom`) names a `field` of its destination, and its
      `filter:` names attributes of the destination;
    * an aggregate written inline in an expression (`first(contacts, field: :dob, query: [filter: ...])`), whose `field:` and
      filter are options of the call and are read from it (`%Ash.Query.Call{}`), against the destination of its relationship;
    * the same through a path of relationships, resolved from each destination's compiled module;
    * a chain: a name that is itself a calculation or an aggregate (public or not) of the resource it is read from derives from
      whatever that derives from, to any depth. Each derived value is followed once, so calculations that refer to each other
      end the walk.

  An aggregate with no field (`count`, `exists`) derives from no field: its field is `nil`, which no attribute is named, so
  nothing is found (its `filter:` is still read). A derived value that already declares `sortable? false` and `filterable?
  false`, or is not public, is not a finding; a private value in a chain is only followed, never a finding.

  The walk takes a resource module or the DSL state of one being compiled, so one definition serves every place that asks:

    * `own_violations/1` — chains that stay inside the resource's OWN attributes and calculations. They need
      no other resource, so `Samen.Transformers.VaultDerivedUnsortable` checks them while the resource compiles, and a finding
      stops the build.
    * `related_violations/1` — chains that cross a relationship (an aggregate's destination, `owner.dob`, an inline aggregate,
      and anything reached through them). They need the destination resources, which only exist once everything has compiled, so
      `Samen.Verifiers.VaultDerivedUnsortable` (a warning, which `--warnings-as-errors` turns into a failed build) and
      `mix samen.verify.vault_declared_parity` (a failed gate, for a build that does not use that flag) check them after
      compilation. Resources that point at each other are no obstacle there.

  A finding is `{kind, name, field}`: the public derived value (`kind` `:aggregate` or `:calculation`) and the vault-routed field
  it reaches.
  """

  @type finding :: {:aggregate | :calculation, atom(), atom()}

  alias Spark.Dsl.Extension

  @aggregate_calls [:count, :first, :list, :max, :min, :sum, :avg, :custom, :exists]

  @doc "Findings through chains that stay inside the resource itself."
  @spec own_violations(module() | map()) :: [finding()]
  def own_violations(source), do: findings(source, :own)

  @doc "Findings through chains that cross a relationship."
  @spec related_violations(module() | map()) :: [finding()]
  def related_violations(source), do: findings(source, :related)

  @doc "The `Spark.Error.DslError` opts for a finding of resource `module`."
  @spec error_opts(module(), finding()) :: keyword()
  def error_opts(module, {kind, name, _field} = finding) do
    [module: module, path: [:"#{kind}s", name], message: message(module, finding)]
  end

  @doc "The sentence that names a finding."
  @spec message(module(), finding()) :: String.t()
  def message(module, {kind, name, field}) do
    "resource #{inspect(module)} declares public #{kind} #{inspect(name)} over vault-routed field #{inspect(field)} without " <>
      "`sortable? false` and `filterable? false`. Lists sort and filter by fields stored in clear; a vault-routed field " <>
      "appears in responses but is never a sort or filter key, and a #{kind} derived from one is a key of its own. " <>
      "Declare both flags on #{inspect(name)}, or make it not public."
  end

  @doc """
  The pure test of one derived value: public, derived from a vault-routed field (`vault_routed?`), and with either flag on.
  """
  @spec offending?(map(), boolean()) :: boolean()
  def offending?(derived, vault_routed?), do: vault_routed? and open?(derived)

  # Public, and not already closed as a sort and filter key.
  defp open?(derived), do: derived.public? and not (derived.sortable? == false and derived.filterable? == false)

  defp findings(source, mode) do
    for {kind, entity} <- derived_entities(source), open?(entity), field = vault_field(source, entity, mode), field != nil do
      {kind, entity.name, field}
    end
  end

  defp derived_entities(source) do
    for(%Ash.Resource.Aggregate{} = aggregate <- Extension.get_entities(source, [:aggregates]), do: {:aggregate, aggregate}) ++
      for(
        %Ash.Resource.Calculation{calculation: {Ash.Resource.Calculation.Expression, _}} = calculation <-
          Extension.get_entities(source, [:calculations]),
        do: {:calculation, calculation}
      )
  end

  # The first vault-routed field the entity derives from, or nil.
  defp vault_field(source, entity, mode) do
    visited = MapSet.new([{resource_key(source), entity.name}])
    Enum.find_value(references(entity), &resolve(source, &1, mode, [], visited))
  end

  # `{relationship path, name}` of everything one derived entity reads, relative to the resource it is declared on.
  defp references(%Ash.Resource.Aggregate{} = aggregate) do
    path = List.wrap(aggregate.relationship_path)
    field = if is_atom(aggregate.field), do: [{path, aggregate.field}], else: []
    field ++ prefixed(path, expression_references(aggregate.filter))
  end

  defp references(%Ash.Resource.Calculation{calculation: {_module, opts}}), do: expression_references(Keyword.get(opts, :expr))

  # Follow `{path, name}` from `source`. `trail` is the relationship path walked from the resource the derived value is declared
  # on to `source`: `[]` until a relationship is crossed. In `:own` mode nothing is followed across a relationship (no other
  # resource is touched) and a finding is a vault-routed attribute of this resource; in `:related` mode a finding is a
  # vault-routed attribute reached after crossing one.
  defp resolve(_source, {[_ | _], _name}, :own, _trail, _visited), do: nil

  defp resolve(source, {path, name}, mode, trail, visited) do
    trail = trail ++ path

    with {:ok, target} <- target(source, path) do
      case derived_named(target, name) do
        nil ->
          if vault_attribute?(target, name) and (trail != [] or mode == :own), do: name

        {_kind, entity} ->
          key = {resource_key(target), entity.name}

          if MapSet.member?(visited, key) do
            nil
          else
            visited = MapSet.put(visited, key)
            Enum.find_value(references(entity), &resolve(target, &1, mode, trail, visited))
          end
      end
    else
      _ -> nil
    end
  end

  defp derived_named(source, name) do
    Enum.find(derived_entities(source), fn {_kind, entity} -> entity.name == name end)
  end

  # The vault-routed names are read from the DECLARATION (the `pii` section), never from a storage-column heuristic.
  defp vault_attribute?(source, name), do: Samen.Pii.Info.vault_routed?(source, name)

  defp resource_key(source) when is_atom(source), do: source
  defp resource_key(source), do: Extension.get_persisted(source, :module)

  defp prefixed(path, references), do: Enum.map(references, fn {inner, name} -> {path ++ inner, name} end)

  # {relationship path, name} of every attribute an expression reads. An aggregate written inline (`first(contacts, field: :dob,
  # query: [filter: ...])`) reads its `field:` and its filter against the destination of its relationship, which is not a
  # reference of the expression itself.
  defp expression_references(nil), do: []

  defp expression_references(%Ash.Query.Ref{relationship_path: path, attribute: attribute}) when is_atom(attribute),
    do: [{List.wrap(path), attribute}]

  defp expression_references(%Ash.Query.Ref{}), do: []

  defp expression_references(%Ash.Query.Call{name: name, args: [%Ash.Query.Ref{} = relationship | rest]})
       when name in @aggregate_calls do
    path = List.wrap(relationship.relationship_path) ++ [relationship.attribute]
    {options, others} = Enum.split_with(rest, &keyword_list?/1)
    options = List.flatten(options)
    query = Keyword.get(options, :query, [])
    query_filter = if keyword_list?(query), do: Keyword.get(query, :filter)

    field =
      case Keyword.get(options, :field) do
        atom when is_atom(atom) -> [{path, atom}]
        _ -> []
      end

    filters = [Keyword.get(options, :filter), query_filter]
    prefixed(path, Enum.flat_map(others ++ filters, &expression_references/1)) ++ field
  end

  defp expression_references(%Ash.Query.Call{args: args}), do: expression_references(args)
  defp expression_references(list) when is_list(list), do: Enum.flat_map(list, &expression_references/1)
  defp expression_references(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> expression_references()

  defp expression_references(%{__struct__: _} = struct),
    do: struct |> Map.from_struct() |> Map.values() |> expression_references()

  defp expression_references(map) when is_map(map), do: map |> Map.values() |> expression_references()
  defp expression_references(_other), do: []

  defp keyword_list?(value), do: Keyword.keyword?(value)

  # The resource a relationship path ends at, starting from `source` (a module, or the DSL state of the resource being
  # compiled); each hop is read from its destination's compiled module. A path of `[]` is `source` itself and touches no other
  # resource. A destination the compiler cannot provide is not judged here (the compiler reports a module that does not exist).
  defp target(source, []), do: {:ok, source}

  defp target(source, [first | rest]) do
    case Enum.find(Extension.get_entities(source, [:relationships]), &(&1.name == first)) do
      %{destination: destination} -> walk(destination, rest)
      _ -> :error
    end
  end

  defp walk(resource, rest) do
    case Code.ensure_compiled(resource) do
      {:module, ^resource} -> walk_compiled(resource, rest)
      {:error, _reason} -> :error
    end
  end

  defp walk_compiled(resource, []), do: {:ok, resource}

  defp walk_compiled(resource, [name | rest]) do
    case Ash.Resource.Info.relationship(resource, name) do
      %{destination: next} -> walk(next, rest)
      _ -> :error
    end
  end
end
