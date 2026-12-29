defmodule Samen.Web.Reads.Grouped do
  @moduledoc """
  Grouped reads in ONE SQL statement: `GROUP BY` over a resource with the policies of the reader applied.

  A screen that needs a number per customer, per plan or per day asks here. It never reads rows and adds them up in
  Elixir (a bounded read followed by a fold answers about the rows that happened to be read, not about the data), and it
  does not run one aggregate per group.

      Mount.resource(mount, Invoice)
      |> Ash.Query.filter(status == :open and due_date < ^now)
      |> Grouped.rows!([:customer_id], [count: :count, cents: {:sum, :amount_due_cents}, oldest: {:min, :due_date}],
        scope: scope, sort: [oldest: :asc, cents: :desc], limit: 200)
      #=> [%{customer_id: "…", count: 3, cents: 12_000, oldest: ~U[…]}, …]

  ## Policies

  The query is built by `Ash.data_layer_query/2` with the caller's `:scope` and with authorization on; there is no option
  to turn it off. The rows a group is made of are the rows `Ash.read!/2` would return to the same reader.

  ## Bounds

  `rows!/4` returns at most `:limit` groups (default and maximum `max_groups/0`). `limit: :all` is for a set of groups
  that the filter bounds already, such as the ids of one page.

  ## Masking

  A field that lives in a vault is refused, as a key (`MaskedGroupKeyError`) and as a measure (`MaskedMeasureError`):
  what is stored is a token, which has no order, no sum and no meaning as a label.
  """

  import Ecto.Query

  alias Samen.Web.Reads.{MaskedGroupKeyError, MaskedMeasureError}

  @max_groups 500

  @type key :: atom() | {atom(), atom() | {:month, atom()} | {:text_in, atom(), String.t()}}
  @type measure :: :count | {:sum | :money | :min | :max, atom()} | {:since, atom(), DateTime.t() | Date.t()}

  @doc "The most groups one `rows!/4` returns."
  def max_groups, do: @max_groups

  @doc """
  One map per group: the `keys`, and one value per named measure. `keys: []` gives exactly one map, the totals. A key is
  a field, `{name, field}`: the field under another name, `{name, {:month, field}}`: the first day of the month (UTC) that the time in `field` falls in, or `{name, {:text_in, field,
  key}}`: the text a map field has under `key`.

  A sum of nothing is `0`; a sum of money is in minor units (cents), whatever the currency. `{:money, field}` is the sum as a `%Money{}`, or `nil`, and
  raises when a group has more than one currency; it has no order. `{:since, field, at}` counts the rows whose `field` is `at` or later. `:sort` is a list of `{key or measure name, :asc |
  :desc}`; an empty value sorts last. Options: `:scope` (required), `:sort`, `:limit`.
  """
  @spec rows!(Ash.Query.t() | module(), [key()], [{atom(), measure()}], keyword()) :: [map()]
  def rows!(query, keys, measures, opts) when is_list(keys) and is_list(measures) do
    query = Ash.Query.new(query)
    resource = query.resource
    keys = Enum.map(keys, &if(is_atom(&1), do: {&1, &1}, else: &1))
    Enum.each(keys, &refuse_key!(resource, source(&1)))
    fields = for {_name, measure} <- measures, is_tuple(measure), do: elem(measure, 1)
    Enum.each(fields, &refuse_measure!(resource, &1))

    {repo, rows} = authorized(query, Enum.map(keys, &source/1) ++ fields, opts)
    cents = for {name, {:sum, field}} <- measures, money?(resource, field), do: {name, &cents/1}
    money = for {name, {:money, field}} <- measures, do: {name, &money!(resource, field, &1)}

    select =
      Map.new(
        Enum.map(keys, fn {name, key} -> {name, key(name, key)} end) ++
          Enum.map(measures, fn {name, measure} -> {name, measure(resource, name, measure)} end)
      )

    from(r in subquery(rows))
    |> group(keys)
    |> select(^select)
    |> sort(Keyword.get(opts, :sort, []))
    |> bound(Keyword.get(opts, :limit))
    |> repo.all()
    |> Enum.map(fn row -> Enum.reduce(cents ++ money, row, fn {name, value}, row -> Map.update!(row, name, value) end) end)
  end

  @doc """
  One measure per value of `field`, and the measure over ALL rows of the query, in one statement: `{total, [%{group: value, measure: value}]}`.

  `only: values` answers for the groups of these values and no other (a value without rows has no group); without it the first `:limit`
  groups come, in the order of the field, an empty value last. The total takes in the groups that are left out too. A `:sum` is of a
  field with whole numbers; money is `:money`.
  """
  @spec shares!(Ash.Query.t() | module(), atom(), :count | {:sum | :money, atom()}, keyword()) :: {term(), [%{group: term(), measure: term()}]}
  def shares!(query, field, measure, opts) when is_atom(field) do
    %{resource: resource} = query = Ash.Query.new(query)
    refuse_key!(resource, field)
    measured = if is_tuple(measure), do: [elem(measure, 1)], else: []
    Enum.each(measured, &refuse_measure!(resource, &1))
    {repo, rows} = authorized(query, [field | measured], opts)
    only = opts[:only]
    select = %{group: key(:group, field), measure: measure(resource, :measure, measure), total: total(resource, measure)}

    found =
      from(r in subquery(rows))
      |> group([{:group, field}])
      |> select(^select)
      |> asked_first(field, only)
      |> sort(group: :asc)
      |> limit(^if(only, do: max(length(only), 1), else: min(opts[:limit] || @max_groups, @max_groups)))
      |> repo.all()

    value = if match?({:money, _}, measure), do: &money!(resource, field, &1), else: & &1
    total = with [%{total: total} | _] <- found, do: value.(total), else: (_ -> 0)
    {total, for(%{group: group} = row <- found, is_nil(only) or group in only, do: %{group: group, measure: value.(row.measure)})}
  end

  defp asked_first(query, _field, nil), do: query

  defp asked_first(query, field, only) do
    named = Enum.reject(only, &is_nil/1)
    asked = if nil in only, do: dynamic([r], is_nil(field(r, ^field)) or field(r, ^field) in ^named), else: dynamic([r], not is_nil(field(r, ^field)) and field(r, ^field) in ^named)
    order_by(query, ^[desc: asked])
  end

  # the measure over every group, also those a limit leaves out: a window is computed after the groups and before the limit
  defp total(_resource, :count), do: dynamic([r], type(over(sum(count())), :integer))
  defp total(_resource, {:money, field}) do
    dynamic([r], type(fragment("ARRAY[(sum(sum((?).amount)) OVER ())::text, min(min((?).currency_code)) OVER (), max(max((?).currency_code)) OVER ()]", field(r, ^field), field(r, ^field), field(r, ^field)), {:array, :string}))
  end

  defp total(_resource, {:sum, field}), do: dynamic([r], type(coalesce(over(sum(sum(field(r, ^field)))), 0), :integer))

  @doc """
  How many different values `field` has over all `queries` together (`[{query, field}]`, one repo). An empty value counts as one.
  """
  @spec distinct_count!([{Ash.Query.t() | module(), atom()}], keyword()) :: non_neg_integer()
  def distinct_count!([_ | _] = queries, opts) do
    parts =
      Enum.map(queries, fn {query, field} ->
        query = Ash.Query.new(query)
        refuse_key!(query.resource, field)
        {repo, rows} = authorized(query, [field], opts)
        {repo, from(r in subquery(rows), select: %{value: field(r, ^field)})}
      end)

    [{repo, first} | rest] = parts
    all = Enum.reduce(rest, first, fn {_repo, part}, acc -> union(acc, ^part) end)
    distinct = from(r in subquery(all), distinct: true, select: %{value: r.value})
    repo.one!(from(r in subquery(distinct), select: count()))
  end

  @doc false
  # The rows the reader may see, as an Ecto query that selects only `fields`, and the repo it runs on.
  def authorized(query, fields, opts) do
    scope = Keyword.fetch!(opts, :scope)

    query
    |> Ash.Query.unset([:sort, :limit, :offset, :distinct, :load])
    |> Ash.Query.select(Enum.uniq(fields))
    |> ecto!(scope: scope, authorize?: true)
  end

  @doc false
  # The repo of a query and the query as Ecto, without an order. `Ash.data_layer_query!/2` is called by its name because its own code gives
  # it the type of `Ash.read/2`, a list, and Dialyzer then finds that no caller of it returns.
  def ecto!(query, opts) do
    %{query: rows} = Function.capture(Ash, :data_layer_query!, 2).(query, opts)
    {AshPostgres.DataLayer.Info.repo(query.resource, :read), exclude(rows, :order_by)}
  end

  defp source({_name, {:month, field}}), do: field
  defp source({_name, {:text_in, field, _key}}), do: field
  defp source({_name, field}), do: field

  defp key(name, {:month, field}) when name != field,
    do: dynamic([r], selected_as(type(fragment("date_trunc('month', ?::timestamp)::date", field(r, ^field)), :date), ^name))

  defp key(name, {:text_in, field, key}) when name != field,
    do: dynamic([r], selected_as(fragment("?->>?", field(r, ^field), type(^key, :string)), ^name))

  defp key(name, field) when is_atom(field), do: dynamic([r], selected_as(field(r, ^field), ^name))

  defp group(query, keys), do: Enum.reduce(keys, query, fn {name, _key}, q -> group_by(q, [r], selected_as(^name)) end)

  defp sort(query, sort) do
    Enum.reduce(sort, query, fn
      {name, :asc}, q -> order_by(q, [r], asc_nulls_last: selected_as(^name))
      {name, :desc}, q -> order_by(q, [r], desc_nulls_last: selected_as(^name))
    end)
  end

  defp bound(query, :all), do: query
  defp bound(query, n) when is_integer(n) and n >= 1, do: limit(query, ^min(n, @max_groups))
  defp bound(query, nil), do: limit(query, ^@max_groups)

  defp measure(_resource, name, :count), do: dynamic([r], selected_as(count(), ^name))
  defp measure(_resource, name, {:min, field}), do: dynamic([r], selected_as(min(field(r, ^field)), ^name))
  defp measure(_resource, name, {:max, field}), do: dynamic([r], selected_as(max(field(r, ^field)), ^name))

  defp measure(_resource, name, {:since, field, at}), do: dynamic([r], selected_as(filter(count(), field(r, ^field) >= ^at), ^name))

  # The amount and the first and last currency, as text (`money!/3`). Postgres adds the amounts much faster than whole money values.
  defp measure(_resource, name, {:money, field}) do
    dynamic([r], selected_as(type(fragment("ARRAY[sum((?).amount)::text, min((?).currency_code), max((?).currency_code)]", field(r, ^field), field(r, ^field), field(r, ^field)), {:array, :string}), ^name))
  end

  defp measure(resource, name, {:sum, field}) do
    if money?(resource, field),
      do: dynamic([r], selected_as(sum(fragment("((?).amount)::numeric", field(r, ^field))), ^name)),
      else: dynamic([r], selected_as(type(coalesce(sum(field(r, ^field)), 0), :integer), ^name))
  end

  # `field` is an attribute: `authorized/3` has selected it
  defp money?(resource, field), do: Ash.Resource.Info.attribute(resource, field).type in [Samen.Type.Money, AshMoney.Types.Money]

  defp money!(_resource, _field, [nil, _, _]), do: nil
  defp money!(_resource, _field, [amount, currency, currency]), do: Money.new!(currency, Decimal.new(amount))
  defp money!(resource, field, [_amount, first, last]), do: raise(ArgumentError, "#{inspect(field)} of #{inspect(resource)} has amounts in #{first} and #{last}: they have no sum")

  @doc false
  # a sum of money amounts in minor units
  def cents(nil), do: 0
  def cents(%Decimal{} = amount), do: amount |> Decimal.mult(100) |> Decimal.round(0) |> Decimal.to_integer()

  defp refuse_key!(resource, field) do
    if Samen.Pii.Info.vault_routed?(resource, field),
      do: raise(MaskedGroupKeyError, message: "REFUSED: #{inspect(resource)} cannot be grouped by #{inspect(field)}, a field kept in a vault.")
  end

  defp refuse_measure!(resource, field) do
    if Samen.Pii.Info.vault_routed?(resource, field),
      do: raise(MaskedMeasureError, message: "REFUSED: #{inspect(field)} of #{inspect(resource)} is kept in a vault: it has no sum, minimum or maximum.")
  end
end
