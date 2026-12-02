defmodule Samen.VaultDerived do
  @moduledoc """
  The one walk that finds a public aggregate or expression calculation derived from a vault-routed field.

  Lists sort and filter by fields stored in clear; vault-routed fields appear in responses but are never sort or filter keys.
  A vault-routed attribute is `sortable?: false, filterable?: false` (`Samen.Transformers.MaterializePii`). A public aggregate
  or expression calculation is a sort and filter key of its own, so one that derives its value from a vault-routed field must
  declare both flags too. What it derives from is found in four places:

    * a calculation's expression references an attribute (`label`, `owner.dob`; `Ash.Filter.list_refs/1`);
    * a resource aggregate (`first`, `list`, `max`, `min`, `sum`, `avg`, `custom`) names a `field` of its destination;
    * an aggregate written inline in an expression (`first(contacts, field: :dob)`), whose `field:` option is not a reference
      and is read from the call (`%Ash.Query.Call{}`);
    * the same through a path of relationships, resolved from each destination's compiled module.

  An aggregate with no field (`count`, `exists`) derives from no field: its field is `nil`, which no attribute is named, so
  nothing is found. A derived value that already declares
  `sortable? false` and `filterable? false`, or is not public, is not a finding.

  The walk takes a resource module or the DSL state of one being compiled, so one definition serves every place that asks:

    * `own_violations/1` — references to the resource's OWN attributes. They need no other resource, so
      `Samen.Transformers.VaultDerivedUnsortable` checks them while the resource compiles, and a finding stops the build.
    * `related_violations/1` — references through relationships. They need the destination resources, which only exist once
      everything has compiled, so `Samen.Verifiers.VaultDerivedUnsortable` (a warning, which `--warnings-as-errors` turns into
      a failed build) and `mix samen.verify.vault_declared_parity` (a failed gate, for a build that does not use that flag)
      check them after compilation. Resources that point at each other are no obstacle there.

  A finding is `{kind, name, field}` with `kind` `:aggregate` or `:calculation`.
  """

  @type finding :: {:aggregate | :calculation, atom(), atom()}

  alias Spark.Dsl.Extension

  @doc "Findings through references to the resource's own attributes (a calculation's expression)."
  @spec own_violations(module() | map()) :: [finding()]
  def own_violations(source) do
    for {kind, name, [], field} <- references(source), vault_routed?(source, field), do: {kind, name, field}
  end

  @doc "Findings through relationship paths: resource aggregates, references through a path and inline aggregates."
  @spec related_violations(module() | map()) :: [finding()]
  def related_violations(source) do
    for {kind, name, [_ | _] = path, field} <- references(source),
        {:ok, destination} <- [destination(source, path)],
        Samen.Pii.Info.vault_routed?(destination, field),
        do: {kind, name, field}
  end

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

  # Every reference of every open public aggregate and expression calculation: {kind, name, relationship path, field}.
  defp references(source) do
    aggregate_references(source) ++ calculation_references(source)
  end

  defp aggregate_references(source) do
    for %Ash.Resource.Aggregate{} = aggregate <- Extension.get_entities(source, [:aggregates]),
        open?(aggregate),
        is_atom(aggregate.field),
        do: {:aggregate, aggregate.name, List.wrap(aggregate.relationship_path), aggregate.field}
  end

  defp calculation_references(source) do
    for %Ash.Resource.Calculation{calculation: {Ash.Resource.Calculation.Expression, opts}} = calculation <-
          Extension.get_entities(source, [:calculations]),
        open?(calculation),
        expr = Keyword.get(opts, :expr),
        {path, field} <- expression_references(expr),
        do: {:calculation, calculation.name, path, field}
  end

  # {relationship path, field} of every attribute the expression reads, an inline aggregate's `field:` included.
  defp expression_references(expr) do
    refs =
      for %Ash.Query.Ref{attribute: attribute} = ref <- Ash.Filter.list_refs(expr), is_atom(attribute) do
        {List.wrap(ref.relationship_path), attribute}
      end

    refs ++ inline_aggregates(expr)
  end

  # `first(contacts, field: :dob)` is `%Ash.Query.Call{args: [%Ref{attribute: :contacts}, [field: :dob]]}`: the relationship is
  # a reference, the field is an option. Walk the whole expression tree for calls that name a field.
  defp inline_aggregates(%Ash.Query.Call{args: args}) do
    own =
      case args do
        [%Ash.Query.Ref{} = ref | rest] ->
          field = rest |> Enum.find_value(&field_option/1)
          if is_atom(field), do: [{List.wrap(ref.relationship_path) ++ [ref.attribute], field}], else: []

        _ ->
          []
      end

    own ++ inline_aggregates(args)
  end

  defp inline_aggregates(%Ash.Query.Ref{}), do: []
  defp inline_aggregates(list) when is_list(list), do: Enum.flat_map(list, &inline_aggregates/1)
  defp inline_aggregates(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> inline_aggregates()
  defp inline_aggregates(%{__struct__: _} = struct), do: struct |> Map.from_struct() |> Map.values() |> inline_aggregates()
  defp inline_aggregates(map) when is_map(map), do: map |> Map.values() |> inline_aggregates()
  defp inline_aggregates(_other), do: []

  defp field_option(options) when is_list(options), do: if(Keyword.keyword?(options), do: Keyword.get(options, :field))
  defp field_option(_other), do: nil

  # The vault-routed names are read from the DECLARATION (the `pii` section), never from a storage-column heuristic.
  defp vault_routed?(source, field), do: Samen.Pii.Info.vault_routed?(source, field)

  # The resource a relationship path ends at, starting from `source` (a module, or the DSL state of the resource being
  # compiled); each later hop is read from its destination's compiled module. A destination the compiler cannot provide is not
  # judged here (the compiler reports a module that does not exist).
  defp destination(source, [first | rest]) do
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
