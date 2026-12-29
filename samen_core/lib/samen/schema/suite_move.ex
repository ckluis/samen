defmodule Samen.Schema.SuiteMove do
  @moduledoc false
  # How a schema step moves suites of the framework (`Samen.Suite`, ADR-058) into the `samen` component: it takes over the tables an
  # app already has under its own names, or creates them for an app that has none, and records which names they carry.
  #
  # The step (`Samen.Schema.V02`, `Samen.Schema.V03`) says what the tables are, by ROLE and never by name: `{file}_filename` is the column of the
  # resource `file`, whatever abbrev this app gives it. `render/2` puts the app's abbrevs in. The committed shape
  # (`priv/samen/schema/v<NN>.json`) is written the same way.
  #
  # ## What `up/3` does, for each suite the app lists and the database has not recorded
  #
  #   1. The tables are all there and match the shape: nothing is changed.
  #   2. They match except for lookup indexes the step can build: it builds them, in the migration's transaction.
  #   3. None is there and the app names no former module: it creates them, with their catalog rows.
  #   4. A suite the app had twice (`merged_from:`): the rows of the second set move into the first (`Samen.Schema.SuiteMerge`).
  #   5. Anything else is refused, with the list. So is a map that names a former module whose tables are not there, and a suite whose rows
  #      refer to a suite the app does not list.
  #
  # Then it records the origin of the group and the names of the suite, and `tam_resource` names the framework's module.
  #
  # ## Building an index on a live table
  #
  # A build inside the transaction blocks writes to that one table until it ends. The step waits 5 seconds for each lock and then
  # fails, changing nothing. It refuses a table with more rows than `config :samen_core, :schema_index_row_limit` (one million),
  # and prints the `CREATE INDEX CONCURRENTLY` to run first; the next run finds the index. A unique index is built only when no two
  # rows share its columns: otherwise the step lists them. It deletes no row.
  #
  # ## What the app added to these tables itself
  #
  # An index, a trigger or a column the framework does not know is a difference, and refused. The app declares the ones it wants:
  #
  #     config :samen_core, :schema_extras, %{"mfl_file" => ["mfl_file_search_gin_idx", "mfl_file_search_vector_trg"]}
  #
  # A column that a later step of the framework adds is known (`@later`): an app that had the suite as its own module when that release came
  # added it itself, and moves the suite afterwards. The later step then takes the column.
  #
  # A declared one is listed and left alone. A unique index, and a column the framework's inserts would have to fill, stay refused.
  #
  # ## An index under another name
  #
  # A step can say that deployed apps have one of its indexes under a second name (`also:`). The index is then taken as it is, with that
  # name, when everything else of its definition is what the shape says.

  alias Samen.Schema.{Adopt, Component, Ctx, Rollback, SuiteMerge, Version}
  alias Samen.Suite.Names

  @type suites :: keyword(module())

  @typedoc """
  One index of a step, by role: `late?` says that the step may build it on a table that lacks it, `other_name` is a name under which
  a deployed app may have it too.
  """
  @type index :: %{
          role: atom(),
          table: String.t(),
          name: String.t(),
          other_name: String.t() | nil,
          columns: [String.t()],
          unique?: boolean(),
          where: String.t() | nil,
          late?: boolean()
        }

  # by group: the columns that steps 12, 14 and 15 add
  @later %{
    identity: %{"{org}_org" => ["{org}_language", "{org}_time_zone", "{org}_suspended_at"], "{user}_user" => ["{user}_language", "{user}_time_zone", "{user}_new_email"]},
    automation: %{"{workflow}_workflow" => ["{workflow}_schedule_time_zone"]},
    billing: %{"{subscription}_subscription" => ["{subscription}_subscription_items"]}
  }

  @row_limit 1_000_000
  @listed_duplicates 20

  # ---------------------------------------------------------------------------
  # Names

  @doc "`template` (text, or a shape as nested maps and lists) with each `{role}` replaced by its abbrev."
  @spec render(term(), %{atom() => String.t()}) :: term()
  def render(template, prefixes) when is_binary(template),
    do: Enum.reduce(prefixes, template, fn {role, prefix}, text -> String.replace(text, "{#{role}}", prefix) end)

  def render(template, prefixes) when is_map(template), do: Map.new(template, fn {key, value} -> {render(key, prefixes), render(value, prefixes)} end)
  def render(template, prefixes) when is_list(template), do: Enum.map(template, &render(&1, prefixes))
  def render(template, _prefixes), do: template

  @doc "The tables of `suite` in this app."
  @spec tables(module()) :: [String.t()]
  def tables(suite), do: for(module <- modules(suite), do: Samen.Catalog.table_name(module))

  defp modules(suite), do: for({role, _} <- suite.__samen_suite__().defaults, do: Names.resource_module(suite, role))

  @doc "Those of `suites` that this app lists."
  @spec listed(suites()) :: suites()
  def listed(suites) do
    running = Names.suites()
    Enum.filter(suites, fn {_group, suite} -> suite in running end)
  end

  @doc "Those of `suites` whose names `component` has not recorded in `repo`."
  @spec unrecorded(suites(), module(), String.t()) :: suites()
  def unrecorded(suites, repo, component) do
    recorded = if suites == [], do: %{}, else: Version.names(repo, component)
    Enum.reject(suites, fn {_group, suite} -> Map.has_key?(recorded, inspect(suite)) end)
  end

  # ---------------------------------------------------------------------------
  # Plan

  @doc "What `up/3` would do with `suite`, without changing anything."
  @spec plan(Ctx.t(), {atom(), module()}, module()) :: Adopt.plan()
  def plan(%Ctx{} = ctx, {group, suite}, step) do
    entry = suite.__samen_suite__()

    case {unlisted(suite) || plan_set(ctx, group, suite, entry, step), entry} do
      {{:refuse, _, _} = refused, _} -> refused
      {plan, %{merged_from: from}} -> plan_merge(ctx, group, entry, step, from) || add_notes(plan, SuiteMerge.notes(with_names(ctx, group, entry.merged_prefixes, step), step, group, entry))
      {plan, _} -> plan
    end
  end

  defp unlisted(suite) do
    with [_ | _] = missing <- Names.missing(suite) do
      listed = Enum.map_join(missing, ", ", &inspect/1)
      {:refuse, "#{inspect(suite)} (its rows refer to rows of #{listed}: list that in `:host_domains` too)", absent(Enum.flat_map(missing, &tables/1))}
    else
      [] -> nil
    end
  end

  defp add_notes({:adopt, notes}, more), do: {:adopt, notes ++ more}
  defp add_notes({:converge, variant, differences, notes}, more), do: {:converge, variant, differences, notes ++ more}

  # the second set has the suite's shape too, whether or not it has every lookup index: it goes
  defp plan_merge(ctx, group, entry, step, from) do
    tables = SuiteMerge.tables(step, group, entry)
    late = for index <- step.indexes(group), index.late?, do: render_index(index, entry.merged_prefixes)

    case Adopt.plan(with_names(ctx, group, entry.merged_prefixes, step), tables, [missing_indexes(late)]) do
      :create -> {:refuse, "#{inspect(from)} (the config says it has a second set of these tables, and none is here)", absent(tables)}
      {:refuse, _, _} = refused -> refused
      plan -> with [_ | _] = stops <- twice(ctx, plan, late) ++ SuiteMerge.refusals(ctx, step, group, entry), do: {:refuse, "the tables of #{inspect(from)}", stops}, else: ([] -> nil)
    end
  end

  # a unique index the second set lacks: the shared table has it, and takes two such rows no more than one
  defp twice(ctx, {:converge, _variant, differences, _notes}, late), do: differences |> wanted(late) |> Enum.flat_map(&duplicates(ctx, &1))
  defp twice(_ctx, _plan, _late), do: []

  defp wanted(differences, late), do: for(%{name: name} <- differences, index <- late, index.name == name, do: index)

  defp absent(tables), do: for(table <- tables, do: %{table: table, kind: :table, name: nil, expected: :present, actual: :absent})

  defp plan_set(ctx, group, suite, entry, step) do
    tables = tables(suite)
    late = for index <- step.indexes(group), index.late?, do: render_index(index, entry.prefixes)
    ctx = with_names(ctx, group, Names.prefixes(suite), step)

    case refuse_invalid(ctx, tables) || Adopt.plan(ctx, tables, [missing_indexes(late)]) do
      :create when entry.adopted_from != nil ->
        {:refuse, "#{inspect(suite)} (the config says its tables came from #{inspect(entry.adopted_from)}, and none is here)", absent(tables)}

      {:converge, _variant, differences, _notes} = converge ->
        case differences |> wanted(late) |> Enum.flat_map(&blockers(ctx, &1)) do
          [] -> converge
          blockers -> {:refuse, Enum.join(tables, ", "), blockers}
        end

      plan ->
        plan
    end
  end

  defp refuse_invalid(ctx, tables), do: with([_ | _] = invalid <- invalid(ctx, tables), do: {:refuse, Enum.join(tables, ", "), invalid}, else: ([] -> nil))

  @doc "What a `CREATE INDEX CONCURRENTLY` that failed leaves behind on `tables`: the catalog shows the index, and it enforces and serves nothing."
  @spec invalid(Ctx.t(), [String.t()]) :: [Samen.Schema.Diff.difference()]
  def invalid(ctx, tables) do
    %{rows: rows} =
      ctx.repo.query!(
        """
        SELECT t.relname, i.relname FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid JOIN pg_class t ON t.oid = x.indrelid
        WHERE NOT x.indisvalid AND t.relnamespace = current_schema()::regnamespace AND t.relname = ANY($1) ORDER BY 1, 2
        """,
        [tables]
      )

    for [table, name] <- rows, do: %{table: table, kind: :invalid_index, name: name, expected: :valid, actual: :invalid}
  end

  defp with_names(ctx, group, prefixes, step) do
    shape = step.shape(group) |> render(prefixes) |> without_removed(ctx, render_pairs(step, group, prefixes)) |> with_other_names(ctx, for(index <- step.indexes(group), index.other_name, do: render_index(index, prefixes)))
    later = @later |> Map.get(group, %{}) |> render(prefixes)
    %{ctx | snapshot: shape, extras: Map.merge(later, Application.get_env(:samen_core, :schema_extras, %{}), fn _table, a, b -> a ++ b end)}
  end

  defp render_pairs(step, group, prefixes) do
    if Component.optional?(step, :removed_later, 1), do: for({table, column} <- step.removed_later(group), do: {render(table, prefixes), render(column, prefixes)}), else: []
  end

  # the shape without the columns a later step removes and this database does not have
  defp without_removed(shape, ctx, removed) do
    Enum.reduce(removed, shape, fn {table, column}, shape ->
      sql = "SELECT 1 FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1 AND column_name = $2"
      if ctx.repo.query!(sql, [table, column]).rows == [], do: update_in(shape, [table, "columns"], &Map.delete(&1, column)), else: shape
    end)
  end

  # the shape as this database names it: an index the table has under its other name, and not under its own, is expected there
  defp with_other_names(shape, ctx, indexes) do
    Enum.reduce(indexes, shape, fn %{table: table, name: name, other_name: other}, shape ->
      %{rows: found} = ctx.repo.query!("SELECT indexname::text FROM pg_indexes WHERE schemaname = current_schema() AND tablename = $1 AND indexname IN ($2, $3)", [table, name, other])

      if found == [[other]] do
        update_in(shape, [table, "indexes"], fn indexes ->
          {definition, rest} = Map.pop!(indexes, name)
          Map.put(rest, other, String.replace(definition, name, other))
        end)
      else
        shape
      end
    end)
  end

  # the shape without some of the lookup indexes: what the older migrations of an app built
  defp missing_indexes(late) do
    names = Enum.map(late, & &1.name)

    %{
      name: "without_lookup_indexes",
      fingerprint: fn differences -> Enum.all?(differences, &(&1.kind == :index and &1.actual == :absent and &1.name in names)) end,
      converge: fn _ctx -> Enum.map(late, &index_sql(&1, "IF NOT EXISTS ")) end
    }
  end

  @doc "What stops a step from building `index` (rendered) in its transaction: too many rows, or rows that share the columns of a unique one."
  @spec blockers(Ctx.t(), index()) :: [Samen.Schema.Diff.difference()]
  def blockers(ctx, index) do
    limit = row_limit()

    large =
      if more_rows?(ctx.repo, index.table, limit),
        do: [%{table: index.table, kind: :too_large, name: index.name, expected: limit, actual: index_sql(index, "CONCURRENTLY IF NOT EXISTS ")}],
        else: []

    large ++ duplicates(ctx, index)
  end

  @doc "How many rows a table may have for a step to build an index or to widen a column in its transaction."
  @spec row_limit() :: non_neg_integer()
  def row_limit, do: Application.get_env(:samen_core, :schema_index_row_limit, @row_limit)

  @doc "Whether `table` has more than `limit` rows; it counts no further."
  @spec more_rows?(module(), String.t(), non_neg_integer()) :: boolean()
  def more_rows?(repo, table, limit) do
    %{rows: [[rows]]} = repo.query!("SELECT count(*) FROM (SELECT 1 FROM #{table} LIMIT #{limit + 1}) counted")
    rows > limit
  end

  defp duplicates(_ctx, %{unique?: false}), do: []

  # Postgres counts two NULLs as different, so a row with a NULL in these columns is no duplicate
  defp duplicates(ctx, index) do
    columns = Enum.join(index.columns, ", ")
    filled = Enum.map_join(index.columns, " AND ", &(&1 <> " IS NOT NULL"))
    texts = Enum.map_join(index.columns, ", ", &(&1 <> "::text"))

    %{rows: rows} =
      ctx.repo.query!("""
      SELECT ARRAY[#{texts}], count(*), count(*) OVER ()
      FROM #{index.table} WHERE #{filled}
      GROUP BY #{columns} HAVING count(*) > 1 ORDER BY 1 LIMIT #{@listed_duplicates}
      """)

    case rows do
      [] -> []
      [[_, _, sets] | _] -> [%{table: index.table, kind: :duplicates, name: index.name, expected: index.columns, actual: %{sets: sets, rows: for([v, n, _] <- rows, do: {v, n})}}]
    end
  end

  # ---------------------------------------------------------------------------
  # Up and down

  @doc "Move `suites` (`[group: suite]`) with what `step` defines; the ones already recorded are left alone."
  @spec up(Ctx.t(), suites(), module()) :: {:ok, [String.t()]}
  def up(%Ctx{} = ctx, suites, step) do
    case unrecorded(suites, ctx.repo, ctx.component) do
      [] ->
        {:ok, []}

      suites ->
        Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")
        {:ok, Enum.flat_map(suites, &move(ctx, &1, step))}
    end
  end

  defp move(ctx, {group, suite} = moved, step) do
    entry = suite.__samen_suite__()
    merge? = Map.has_key?(entry, :merged_from)
    if merge?, do: SuiteMerge.lock(ctx, step, group, entry)
    plan = plan(ctx, moved, step)

    {origin, notes} =
      Adopt.apply_plan(with_names(ctx, group, Names.prefixes(suite), step), tables(suite), plan, fn -> create(ctx, group, suite, Names.prefixes(suite), step) end)

    if merge?, do: SuiteMerge.up(ctx, step, group, suite)
    release = to_string(Application.spec(:samen_core, :vsn))
    Ecto.Migration.execute(Version.record_groups_sql(ctx.component, %{Atom.to_string(group) => Atom.to_string(origin)}, release))
    for sql <- Names.record_sql(ctx.component, suite), do: Ecto.Migration.execute(sql)
    notes
  end

  defp create(ctx, group, suite, prefixes, step) do
    for sql <- step.create_sql(group), do: Ecto.Migration.execute(render(sql, prefixes))
    for index <- step.indexes(group), do: Ecto.Migration.execute(index |> render_index(prefixes) |> index_sql(""))
    Samen.Migration.__catalog_sync__(ctx.caller, modules(suite), [])
  end

  @doc """
  The reverse, for the suites `component` has recorded: a created group is dropped under the rules of `Samen.Schema.Rollback`, an
  adopted one keeps its tables and the indexes the step built; `tam_resource` names the app's module again, and the record goes. A
  suite the app had twice gets its second set of tables back, with the operator's rows of now (`Samen.Schema.SuiteMerge`). A `step` with a
  `drop_sql/1` says what else goes with a created group: a function its triggers call.
  """
  @spec down(Ctx.t(), suites(), module() | nil) :: :ok
  def down(%Ctx{} = ctx, suites, step \\ nil) do
    moved = suites -- unrecorded(suites, ctx.repo, ctx.component)
    for {_group, suite} <- moved, do: SuiteMerge.down(ctx, suite)
    created = Rollback.created!(ctx, for({group, suite} <- moved, do: {group, tables(suite)}))

    # in reverse: a later suite of the step may refer to an earlier one
    for {group, tables} <- Enum.reverse(created) do
      Samen.Migration.__catalog_sync_down__(modules(moved[group]), [])
      # in one statement: the tables of a suite refer to each other, in any order
      Ecto.Migration.execute("DROP TABLE #{Enum.join(tables, ", ")}")
      for sql <- if(step, do: step.drop_sql(group), else: []), do: Ecto.Migration.execute(render(sql, Names.prefixes(moved[group])))
    end

    for {_group, suite} <- moved, sql <- Names.forget_sql(ctx.component, suite), do: Ecto.Migration.execute(sql)
    if moved != [], do: Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, Enum.map(Keyword.keys(moved), &Atom.to_string/1)))
    :ok
  end

  # ---------------------------------------------------------------------------
  # Indexes

  @doc """
  The indexes a step declares as `{role, columns, the end of the index name, options}`, by role. A column that holds a `{role}` is an
  expression, taken as it is written. `late: true`, `also: suffix`: see `t:index/0`. `table:` names a table that is not called after its role.
  """
  @spec index_list([{atom(), [String.t()], String.t(), keyword()}]) :: [index()]
  def index_list(declared) do
    for {role, columns, suffix, opts} <- declared do
      table = opts[:table] || "{#{role}}_#{role}"

      %{
        role: role,
        table: table,
        name: "#{table}_#{suffix}",
        other_name: opts[:also] && "#{table}_#{opts[:also]}",
        columns: Enum.map(columns, &if(String.contains?(&1, "{"), do: &1, else: "{#{role}}_#{&1}")),
        unique?: Keyword.get(opts, :unique, false),
        where: opts[:where],
        late?: Keyword.get(opts, :late, false)
      }
    end
  end

  @doc "`index` with this app's abbrevs."
  @spec render_index(index(), %{atom() => String.t()}) :: index()
  def render_index(index, prefixes) do
    index
    |> Map.take([:name, :other_name, :columns, :where, :table])
    |> render(prefixes)
    |> then(&Map.merge(index, &1))
  end

  @doc "The statement that builds `index` (rendered); `option` stands after `INDEX`."
  @spec index_sql(index(), String.t()) :: String.t()
  def index_sql(index, option) do
    unique = if index.unique?, do: "UNIQUE ", else: ""
    where = if index.where, do: " WHERE " <> index.where, else: ""
    "CREATE #{unique}INDEX #{option}#{index.name} ON #{index.table} (#{Enum.join(index.columns, ", ")})#{where}"
  end
end
