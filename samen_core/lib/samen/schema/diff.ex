defmodule Samen.Schema.Diff do
  @moduledoc """
  Compares two `Samen.Schema.Introspect` snapshots (`%{table => shape}`) and lists every difference (ADR-055).
  `compare(expected, actual)` returns `[]` when they match. Each difference is
  `%{table:, kind:, name:, expected:, actual:}` where `kind` is one of `:table`, `:column`, `:index`, `:constraint`,
  `:trigger`, `:persistence`, `:rls`, `:grants`, `:rule` (a rewrite rule on a kernel table, found by adoption),
  `:invalid_index`, `:duplicates` and `:too_large` (why an index cannot be used or built, found by `Samen.Schema.SuiteMove`), and a missing side is `:absent`. Tables are compared only when they are keys of `expected`:
  a table the snapshot does not know is not this module's business.

  A nullable column of the operator (`<abbrev>_x_…`, `pii_<abbrev>_x_…`: `Samen.OperatorFields`) that the snapshot does not list is
  not a difference: an insert that does not know it works.
  """

  @type difference :: %{table: String.t(), kind: atom(), name: String.t() | nil, expected: term(), actual: term()}

  @sections [{"columns", :column}, {"indexes", :index}, {"constraints", :constraint}, {"triggers", :trigger}]

  @spec compare(map(), map()) :: [difference()]
  def compare(expected, actual) when is_map(expected) and is_map(actual) do
    expected
    |> Enum.sort()
    |> Enum.flat_map(fn {table, shape} ->
      case Map.fetch(actual, table) do
        :error -> [%{table: table, kind: :table, name: nil, expected: :present, actual: :absent}]
        {:ok, found} -> table_differences(table, shape, found)
      end
    end)
  end

  defp table_differences(table, expected, actual) do
    sections =
      for {key, kind} <- @sections,
          {name, difference} <- entries(Map.fetch!(expected, key), Map.get(actual, key, %{})),
          not operator_column?(kind, name, difference) do
        %{table: table, kind: kind, name: name, expected: elem(difference, 0), actual: elem(difference, 1)}
      end

    scalars =
      for {key, kind} <- [{"persistence", :persistence}, {"rls", :rls}],
          Map.get(expected, key) != Map.get(actual, key),
          do: %{table: table, kind: kind, name: nil, expected: Map.get(expected, key), actual: Map.get(actual, key)}

    # the app role may hold FEWER privileges than the snapshot (the deployment grants what it needs); holding one the
    # snapshot does not list is a weaker table
    extra = Map.get(actual, "grants", []) -- Map.fetch!(expected, "grants")

    grants =
      if extra == [],
        do: [],
        else: [%{table: table, kind: :grants, name: nil, expected: expected["grants"], actual: Map.get(actual, "grants")}]

    sections ++ scalars ++ grants
  end

  defp operator_column?(:column, name, {:absent, %{"null" => true}}), do: Regex.match?(~r/\A(pii_)?[a-z]{3}_x_/, name)
  defp operator_column?(_kind, _name, _difference), do: false

  defp entries(expected, actual) do
    expected
    |> Map.keys()
    |> Kernel.++(Map.keys(actual))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      e = Map.get(expected, name, :absent)
      a = Map.get(actual, name, :absent)
      if e == a, do: [], else: [{name, {e, a}}]
    end)
  end

  @doc "One line for a difference."
  @spec format(difference()) :: String.t()
  def format(%{table: table, kind: :table}), do: "table #{table}: expected it present, found it absent"
  def format(%{table: table, kind: :grants, expected: e, actual: a}),
    do: "#{table} grants: the app role may hold #{inspect(e)}, but holds #{inspect(a)} (extra: #{inspect(a -- e)})"

  def format(%{table: table, kind: :duplicates, name: name, expected: columns, actual: %{sets: sets, rows: rows}}) do
    lines = Enum.map_join(rows, fn {values, count} -> "\n      #{count} rows with #{Enum.join(values, ", ")}" end)
    more = if sets > length(rows), do: "\n      and #{sets - length(rows)} more", else: ""

    "#{table}: the unique index #{name} cannot be built, because rows share (#{Enum.join(columns, ", ")}). Keep one of each, then run " <>
      "the migration again; no row is deleted here:" <> lines <> more
  end

  def format(%{table: table, kind: :invalid_index, name: name}),
    do: "#{table}: the index #{name} is INVALID (a `CREATE INDEX CONCURRENTLY` that did not finish). Drop it, build it again, then run the migration again"

  def format(%{table: table, kind: :too_large, expected: limit, actual: sql}) do
    "#{table} has more than #{limit} rows, and building an index inside the migration would block its writes. Run this first, outside " <>
      "a transaction, then the migration again:\n      #{sql};"
  end

  # a trigger that differs: say WHAT differs (its definition, its enabled state, the function's header) and, for the
  # function's body, show the changed lines ("-" the framework's, "+" the one found)
  def format(%{table: table, kind: :trigger, name: name, expected: %{"function" => ef} = e, actual: %{"function" => af} = a}) do
    scalars =
      for key <- ["definition", "enabled"],
          e[key] != a[key],
          do: "\n    #{key}: expected #{inspect(e[key])}, found #{inspect(a[key])}"

    header =
      for key <- ["name", "language", "returns"],
          ef[key] != af[key],
          do: "\n    function #{key}: expected #{inspect(ef[key])}, found #{inspect(af[key])}"

    body =
      if ef["body"] == af["body"],
        do: [],
        else: ["\n    function body differs:" <> line_diff(ef["body"], af["body"])]

    "#{table} trigger #{name} differs:" <> Enum.join(scalars ++ header ++ body)
  end

  def format(%{table: table, kind: kind, name: name, expected: e, actual: a}),
    do: "#{table} #{kind} #{name}: expected #{inspect(e)}, found #{inspect(a)}"

  defp line_diff(expected, actual) do
    expected
    |> List.myers_difference(actual)
    |> Enum.flat_map(fn
      {:eq, _} -> []
      {:del, lines} -> Enum.map(lines, &("\n      - " <> &1))
      {:ins, lines} -> Enum.map(lines, &("\n      + " <> &1))
    end)
    |> Enum.join()
  end
end
