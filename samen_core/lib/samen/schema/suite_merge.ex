defmodule Samen.Schema.SuiteMerge do
  @moduledoc false
  # How a schema step brings the two table sets of one suite together (ADR-058). An app that mounted a scope for its organisations and
  # again for its operator has the same tables twice. The framework has them once: `org_id` says whose a row is, and the operator's rows
  # belong to the operator organisation (`config <otp_app>, :operator_org_id`).
  #
  # `Samen.Schema.SuiteMove` calls this for a suite whose config names `merged_from:` (`Samen.Suite.Names`), after it took over the
  # tables of `adopted_from:`. Those stay where they are. The rows of the second set are copied into them, and its tables go, all in the
  # migration's transaction. The app is stopped while it runs.
  #
  # ## What is refused, with nothing changed
  #
  #   * no operator organisation is configured;
  #   * a table of the second set differs from the suite's shape, or something else in the database reads it (a view);
  #   * the second set has a row, or a custom field, of another organisation than the operator's;
  #   * the first set has one of the operator organisation: after the merge nobody could tell it from the operator's own;
  #   * a row of each set has the same id, or the same value where an index allows it once;
  #   * a column the app added exists in both sets with two types.
  #
  # ## What moves
  #
  # Rows keep their id. A protected value stays readable, because its token names the row's id, the vault and the field, and no table. A
  # column the app added is copied, and is made on the shared table when it lacks it. The definitions of custom fields and the foreign
  # keys of the app's own tables follow. After each table the copy is compared with the original, row by row.
  #
  # ## The way back
  #
  # `down/2` makes the second set again: tables, indexes, triggers and privileges as they were (`sch_merges` of the version row has
  # them), then every row the operator organisation has now, those written since the merge too.

  alias Samen.Schema.{AdoptionError, Ctx, RollbackRefused, Version}

  @listed 20

  @typep pair :: %{role: atom(), from: String.t(), to: String.t(), from_prefix: String.t(), to_prefix: String.t()}

  # ---------------------------------------------------------------------------
  # The two sets

  @doc "The tables of the second set of a suite with this `entry`, by the step's own order: a table comes after those it refers to."
  @spec tables(module(), atom(), map()) :: [String.t()]
  def tables(step, group, entry), do: for(pair <- pairs(step, group, entry), do: pair.from)

  @spec pairs(module(), atom(), map()) :: [pair()]
  defp pairs(step, group, %{prefixes: to, merged_prefixes: from}) do
    for sql <- step.create_sql(group) do
      [_, role] = Regex.run(~r/CREATE TABLE \{(\w+)\}_/, sql)
      role = String.to_existing_atom(role)
      %{role: role, from: "#{from[role]}_#{role}", to: "#{to[role]}_#{role}", from_prefix: from[role], to_prefix: to[role]}
    end
  end

  # `abc_name`, `pii_abc_name` and `abc_x_name` carry the abbrev of their table; a column the app named otherwise keeps its name
  defp renamed(column, from, to), do: Regex.replace(~r/\A(pii_)?#{from}_/, column, "\\g{1}#{to}_")

  @doc "The operator organisation of the app that `repo` belongs to, as the config names it."
  @spec operator_org(module()) :: {:ok, String.t()} | :error
  def operator_org(repo) do
    with id when is_binary(id) <- Application.get_env(repo.config()[:otp_app], :operator_org_id), do: Ecto.UUID.cast(id), else: (_ -> :error)
  end

  @doc "Lock both sets for the rest of the transaction, so what is checked is what is moved."
  @spec lock(Ctx.t(), module(), atom(), map()) :: :ok
  def lock(ctx, step, group, entry) do
    Ecto.Migration.Runner.flush()
    q(ctx, "SET LOCAL lock_timeout = '5s'")
    q(ctx, "SET LOCAL row_security = off")
    for pair <- pairs(step, group, entry), table <- [pair.to, pair.from], MapSet.member?(ctx.existing, table), do: q(ctx, "LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE")
    :ok
  end

  # ---------------------------------------------------------------------------
  # What stops it

  @doc "What stops the merge, as differences (`Samen.Schema.Diff`); `[]` when nothing does. Both sets are there and match the shape."
  @spec refusals(Ctx.t(), module(), atom(), map()) :: [Samen.Schema.Diff.difference()]
  def refusals(ctx, step, group, entry) do
    pairs = pairs(step, group, entry)

    case operator_org(ctx.repo) do
      :error ->
        [difference(hd(pairs).from, :operator_org, nil, :configured, :absent)]

      {:ok, operator} ->
        Enum.flat_map(pairs, &(rows_of(ctx, :foreign_rows, &1.from, &1.from_prefix, "IS DISTINCT FROM", operator) ++ rows_of(ctx, :operator_rows, &1.to, &1.to_prefix, "=", operator))) ++
          Enum.flat_map(pairs, &(definitions_of(ctx, :foreign_rows, &1.from, "<>", operator) ++ definitions_of(ctx, :operator_rows, &1.to, "=", operator))) ++
          Enum.flat_map(pairs, &(shared_values(ctx, &1) ++ column_types(ctx, &1))) ++ readers(ctx, pairs)
    end
  end

  @doc "What the merge does, one sentence for each table, and what of the app's own goes with a table of the second set."
  @spec notes(Ctx.t(), module(), atom(), map()) :: [String.t()]
  def notes(ctx, step, group, entry) do
    for pair <- pairs(step, group, entry), note <- [moves(ctx, pair) | goes(ctx, pair)], do: note
  end

  defp moves(ctx, pair) do
    [[count]] = q(ctx, "SELECT count(*) FROM #{pair.from}")
    "#{pair.from}: #{count} row(s) move into #{pair.to}, and the table goes"
  end

  defp goes(ctx, pair) do
    columns = for column <- columns(ctx, pair.from), do: column.name
    for name <- Map.get(ctx.extras, pair.from, []), name not in columns, do: "#{pair.from}: the app's own #{name} goes with the table; make it on #{pair.to} if you need it there"
  end

  defp difference(table, kind, name, expected, actual), do: %{table: table, kind: kind, name: name, expected: expected, actual: actual}

  defp rows_of(ctx, kind, table, prefix, operator, org) do
    ctx
    |> q("SELECT #{prefix}_id::text, #{prefix}_org_id::text, count(*) OVER () FROM #{table} WHERE #{prefix}_org_id #{operator} $1::text::uuid ORDER BY 1 LIMIT #{@listed}", [org])
    |> found(table, kind, nil, org)
  end

  defp definitions_of(ctx, kind, table, operator, org) do
    if custom_fields?(ctx) do
      ctx
      |> q("SELECT tnt_field_name, tnt_org_id::text, count(*) OVER () FROM tnt_field WHERE tnt_table_name = $1 AND tnt_org_id #{operator} $2::text::uuid ORDER BY 1, 2 LIMIT #{@listed}", [table, org])
      |> found(table, kind, "custom field", org)
    else
      []
    end
  end

  defp found([], _table, _kind, _name, _org), do: []
  defp found([[_, _, count] | _] = rows, table, kind, name, org), do: [difference(table, kind, name, org, %{count: count, rows: for([id, org, _] <- rows, do: {id, org})})]

  defp custom_fields?(ctx), do: q(ctx, "SELECT to_regclass(current_schema() || '.tnt_field') IS NOT NULL") == [[true]]

  # the values both sets have where the shared table takes them once
  defp shared_values(ctx, pair) do
    for [index, columns, predicate] <- unique_indexes(ctx, pair.to), %{rows: [_ | _]} = shared <- [shared(ctx, pair, columns, predicate)] do
      difference(pair.to, :shared_values, index, columns, Map.put(shared, :other, pair.from))
    end
  end

  # an index on an expression is left to the copy: Postgres refuses the row there
  defp unique_indexes(ctx, table) do
    q(
      ctx,
      """
      SELECT i.relname::text,
             (SELECT array_agg(a.attname::text ORDER BY k.n) FROM unnest(x.indkey) WITH ORDINALITY k(attnum, n) JOIN pg_attribute a ON a.attrelid = x.indrelid AND a.attnum = k.attnum),
             pg_get_expr(x.indpred, x.indrelid)
      FROM pg_index x JOIN pg_class i ON i.oid = x.indexrelid
      WHERE x.indrelid = to_regclass($1) AND x.indisunique AND NOT 0 = ANY(x.indkey) ORDER BY 1
      """,
      [table]
    )
  end

  defp shared(ctx, pair, columns, predicate) do
    former = &renamed(&1, pair.to_prefix, pair.from_prefix)
    same = Enum.map_join(columns, " AND ", &"n.#{&1} = o.#{former.(&1)}")
    kept = if predicate, do: "WHERE #{predicate}", else: ""
    gone = if predicate, do: "WHERE " <> String.replace(predicate, pair.to_prefix <> "_", pair.from_prefix <> "_"), else: ""

    rows =
      q(ctx, """
      SELECT n.#{pair.to_prefix}_id::text, o.#{pair.from_prefix}_id::text, count(*) OVER ()
      FROM (SELECT * FROM #{pair.to} #{kept}) n JOIN (SELECT * FROM #{pair.from} #{gone}) o ON #{same} ORDER BY 1 LIMIT #{@listed}
      """)

    case rows do
      [] -> %{count: 0, rows: []}
      [[_, _, count] | _] -> %{count: count, rows: for([kept, moved, _] <- rows, do: {kept, moved})}
    end
  end

  defp column_types(ctx, pair) do
    kept = Map.new(columns(ctx, pair.to), &{&1.name, &1.type})

    for column <- columns(ctx, pair.from), name = renamed(column.name, pair.from_prefix, pair.to_prefix), type = kept[name], type != column.type and {type, column.type} != {"bigint", "integer"} do
      difference(pair.to, :column_type, name, type, %{type: column.type, column: "#{pair.from}.#{column.name}"})
    end
  end

  # a view on a table of the second set would keep it from going
  defp readers(ctx, pairs) do
    rows =
      q(
        ctx,
        """
        SELECT DISTINCT t.relname::text, v.relname::text
        FROM pg_depend d JOIN pg_rewrite r ON r.oid = d.objid JOIN pg_class v ON v.oid = r.ev_class JOIN pg_class t ON t.oid = d.refobjid
        WHERE d.classid = 'pg_rewrite'::regclass AND d.refclassid = 'pg_class'::regclass AND v.oid <> t.oid
          AND t.relnamespace = current_schema()::regnamespace AND t.relname = ANY($1) ORDER BY 1, 2
        """,
        [Enum.map(pairs, & &1.from)]
      )

    for [table, view] <- rows, do: difference(table, :reader, view, :absent, :present)
  end

  defp columns(ctx, table) do
    rows =
      q(
        ctx,
        """
        SELECT a.attname::text, format_type(a.atttypid, a.atttypmod), a.attnotnull, pg_get_expr(d.adbin, d.adrelid)
        FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        WHERE a.attrelid = to_regclass($1) AND a.attnum > 0 AND NOT a.attisdropped AND a.attgenerated = '' ORDER BY a.attnum
        """,
        [table]
      )

    for [name, type, required?, default] <- rows, do: %{name: name, type: type, required?: required?, default: default}
  end

  # ---------------------------------------------------------------------------
  # Up

  @doc "Move the rows of the second set into the first and drop its tables."
  @spec up(Ctx.t(), module(), atom(), module()) :: :ok
  def up(ctx, step, group, suite) do
    Ecto.Migration.Runner.flush()
    entry = suite.__samen_suite__()
    pairs = pairs(step, group, entry)
    {:ok, operator} = operator_org(ctx.repo)
    shape = Samen.Schema.SuiteMove.render(step.shape(group), entry.merged_prefixes)

    former = for {sql, pair} <- Enum.zip(step.create_sql(group), pairs), do: former(ctx, pair, Samen.Schema.SuiteMove.render(sql, entry.merged_prefixes), shape)
    links = for link <- links(ctx, Enum.map(pairs, & &1.from)), not link["own"], do: Map.delete(link, "own")
    catalog = catalog(ctx, Enum.map(pairs, & &1.from))

    tables =
      for {pair, former} <- Enum.zip(pairs, former) do
        added = add_columns(ctx, pair.from, pair.to, pair.from_prefix, pair.to_prefix)
        copy(ctx, pair.from, pair.to, pair.from_prefix, pair.to_prefix, operator)
        Map.put(former, "added", added)
      end

    for link <- links, do: relink(ctx, link, pairs)
    move_definitions(ctx, operator, for(pair <- pairs, do: {pair.from, pair.to}))
    forget_catalog(ctx, Enum.map(pairs, & &1.from))
    for pair <- Enum.reverse(pairs), do: q(ctx, "DROP TABLE #{pair.from}")

    q(ctx, Version.merges_column_sql())
    release = to_string(Application.spec(:samen_core, :vsn))
    Version.record_merge(ctx.repo, ctx.component, inspect(suite), %{"operator_org_id" => operator, "tables" => tables, "links" => links, "catalog" => catalog}, release)
  end

  # everything of a table of the second set that its shape does not say, so that `down/2` makes the same table
  defp former(ctx, pair, create, shape) do
    own = shape[pair.from]["columns"]

    %{
      "from" => pair.from,
      "to" => pair.to,
      "from_prefix" => pair.from_prefix,
      "to_prefix" => pair.to_prefix,
      "create" => create,
      "columns" => for(column <- columns(ctx, pair.from), not Map.has_key?(own, column.name), do: column_sql(pair.from, column)),
      "after" => indexes(ctx, pair.from) ++ triggers(ctx, pair.from) ++ privileges(ctx, pair.from)
    }
  end

  defp column_sql(table, column) do
    default = if column.default, do: " DEFAULT #{column.default}", else: ""
    "ALTER TABLE #{table} ADD COLUMN #{column.name} #{column.type}#{default}#{if column.required?, do: " NOT NULL", else: ""}"
  end

  # those of a constraint come with the table
  defp indexes(ctx, table) do
    list(ctx, """
    SELECT pg_get_indexdef(x.indexrelid) FROM pg_index x
    WHERE x.indrelid = to_regclass($1) AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = x.indexrelid AND c.conrelid = x.indrelid)
    ORDER BY x.indexrelid::regclass::text
    """, table)
  end

  defp triggers(ctx, table), do: list(ctx, "SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgrelid = to_regclass($1) AND NOT tgisinternal ORDER BY tgname", table)

  defp privileges(ctx, table) do
    list(ctx, """
    SELECT format('GRANT %s ON %I TO %s', string_agg(a.privilege_type, ', ' ORDER BY a.privilege_type), c.relname, coalesce(quote_ident(r.rolname), 'PUBLIC'))
    FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a LEFT JOIN pg_roles r ON r.oid = a.grantee
    WHERE c.oid = to_regclass($1) AND a.grantee <> c.relowner GROUP BY c.relname, r.rolname ORDER BY r.rolname
    """, table) ++
      list(ctx, "SELECT format('ALTER TABLE %I OWNER TO %I', c.relname, o.rolname) FROM pg_class c JOIN pg_roles o ON o.oid = c.relowner WHERE c.oid = to_regclass($1) AND o.rolname <> current_user", table)
  end

  defp list(ctx, sql, table), do: for([text] <- q(ctx, sql, [table]), do: text)

  # ---------------------------------------------------------------------------
  # Rows and columns, in either direction

  # the columns `source` has and `target` lacks: empty on the rows `target` has
  defp add_columns(ctx, source, target, from, to) do
    known = for column <- columns(ctx, target), do: column.name

    for column <- columns(ctx, source), name = renamed(column.name, from, to), name not in known do
      q(ctx, "ALTER TABLE #{target} ADD COLUMN #{name} #{column.type}")
      if column.default, do: q(ctx, "ALTER TABLE #{target} ALTER COLUMN #{name} SET DEFAULT #{column.default}")
      name
    end
  end

  # every row of `source` that is the operator's, with what each column holds; the two are compared afterwards
  defp copy(ctx, source, target, from, to, operator) do
    columns = for column <- columns(ctx, source), do: {column.name, renamed(column.name, from, to)}
    read = Enum.map_join(columns, ", ", &elem(&1, 0))
    write = Enum.map_join(columns, ", ", &elem(&1, 1))
    theirs = " WHERE #{from}_org_id = $1::text::uuid"

    q(ctx, "INSERT INTO #{target} (#{write}) SELECT #{read} FROM #{source}#{theirs}", [operator])
    [[count, _]] = before = fingerprint(ctx, source, read, theirs, operator)

    unless fingerprint(ctx, target, write, " WHERE #{to}_org_id = $1::text::uuid", operator) == before do
      raise AdoptionError, context: "#{source}, copied into #{target}", differences: [difference(target, :copy, nil, count, source)]
    end
  end

  defp fingerprint(ctx, table, columns, where, operator),
    do: q(ctx, "SELECT count(*), coalesce(sum(hashtextextended(ROW(#{columns})::text, 0)::numeric), 0)::text FROM #{table}#{where}", [operator])

  defp move_definitions(ctx, operator, tables) do
    if custom_fields?(ctx) do
      for {from, to} <- tables, do: q(ctx, "UPDATE tnt_field SET tnt_table_name = $2 WHERE tnt_table_name = $1 AND tnt_org_id = $3::text::uuid", [from, to, operator])
    end
  end

  # ---------------------------------------------------------------------------
  # The foreign keys of other tables, and the catalog

  # every foreign key to one of `tables`; `own` for one between them
  defp links(ctx, tables) do
    rows =
      q(
        ctx,
        """
        SELECT c.oid::regclass::text, quote_ident(con.conname), pg_get_constraintdef(con.oid), t.relname::text,
               c.relnamespace = t.relnamespace AND c.relname = ANY($1)
        FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_class t ON t.oid = con.confrelid
        WHERE con.contype = 'f' AND con.conparentid = 0 AND t.relnamespace = current_schema()::regnamespace
          AND t.relname = ANY($1) ORDER BY 1, 2
        """,
        [tables]
      )

    for [table, name, definition, target, own?] <- rows, do: %{"table" => table, "name" => name, "definition" => definition, "target" => target, "own" => own?}
  end

  defp relink(ctx, link, pairs) do
    pair = Enum.find(pairs, &(&1.from == link["target"]))

    definition =
      Regex.replace(~r/REFERENCES \S+?\(([^)]*)\)/, link["definition"], fn _, columns ->
        "REFERENCES #{pair.to}(#{columns |> String.split(", ") |> Enum.map_join(", ", &renamed(&1, pair.from_prefix, pair.to_prefix))})"
      end)

    q(ctx, "ALTER TABLE #{link["table"]} DROP CONSTRAINT #{link["name"]}, ADD CONSTRAINT #{link["name"]} #{definition}")
  end

  defp catalog(ctx, tables) do
    for sql <- [
          "SELECT format('INSERT INTO tam_table (tam_table_name, tam_resource) VALUES (%L, %L)', tam_table_name, tam_resource) FROM tam_table WHERE tam_table_name = ANY($1) ORDER BY 1",
          "SELECT format('INSERT INTO fld_field (fld_table_name, fld_column_name, fld_logical_name, fld_type) VALUES (%L, %L, %L, %L)', fld_table_name, fld_column_name, fld_logical_name, fld_type) FROM fld_field WHERE fld_table_name = ANY($1) ORDER BY 1"
        ],
        [insert] <- q(ctx, sql, [tables]),
        do: insert
  end

  defp forget_catalog(ctx, tables) do
    q(ctx, "DELETE FROM fld_field WHERE fld_table_name = ANY($1)", [tables])
    q(ctx, "DELETE FROM tam_table WHERE tam_table_name = ANY($1)", [tables])
  end

  # ---------------------------------------------------------------------------
  # Down

  @doc "The reverse for `suite`, when this database recorded a merge of it: the second set is there again, with every row the operator organisation has."
  @spec down(Ctx.t(), module()) :: :ok
  def down(ctx, suite) do
    Ecto.Migration.Runner.flush()

    case Version.merges(ctx.repo, ctx.component)[inspect(suite)] do
      nil -> :ok
      record -> undo(ctx, suite, record)
    end
  end

  defp undo(ctx, suite, %{"operator_org_id" => operator, "tables" => tables} = record) do
    q(ctx, "SET LOCAL lock_timeout = '5s'")
    q(ctx, "SET LOCAL row_security = off")
    for table <- tables, do: q(ctx, "LOCK TABLE #{table["to"]} IN ACCESS EXCLUSIVE MODE")
    refuse_mixed!(ctx, tables, record["links"], operator)

    for table <- tables do
      for sql <- [table["create"] | table["columns"]], do: q(ctx, sql)
      add_columns(ctx, table["to"], table["from"], table["to_prefix"], table["from_prefix"])
      copy(ctx, table["to"], table["from"], table["to_prefix"], table["from_prefix"], operator)
      for sql <- table["after"], do: q(ctx, sql)
    end

    for link <- record["links"], do: q(ctx, "ALTER TABLE #{link["table"]} DROP CONSTRAINT IF EXISTS #{link["name"]}, ADD CONSTRAINT #{link["name"]} #{link["definition"]}")

    # A foreign key would look for a referring row once for each row deleted, most of them without an index: checked once, afterwards.
    keys = links(ctx, for(table <- tables, do: table["to"]))
    for key <- keys, do: q(ctx, "ALTER TABLE #{key["table"]} DROP CONSTRAINT #{key["name"]}")

    for table <- tables do
      q(ctx, "DELETE FROM #{table["to"]} WHERE #{table["to_prefix"]}_org_id = $1::text::uuid", [operator])
      for column <- table["added"], q(ctx, "SELECT EXISTS (SELECT 1 FROM #{table["to"]} WHERE #{column} IS NOT NULL)") == [[false]], do: q(ctx, "ALTER TABLE #{table["to"]} DROP COLUMN #{column}")
    end

    for key <- keys, do: q(ctx, "ALTER TABLE #{key["table"]} ADD CONSTRAINT #{key["name"]} #{key["definition"]}")
    move_definitions(ctx, operator, for(table <- tables, do: {table["to"], table["from"]}))
    for sql <- record["catalog"], do: q(ctx, sql)
    for sql <- Version.forget_merge_sql(ctx.component, inspect(suite)), do: q(ctx, sql)
    :ok
  end

  # The operator's rows leave these tables. A row that stays cannot refer to one of them, nor one of them to a row that stays; and a
  # row of the app's own table would be refused, or deleted with it, by its foreign key. The recorded foreign keys go back first.
  defp refuse_mixed!(ctx, tables, links, operator) do
    prefixes = Map.new(tables, &{&1["to"], &1["to_prefix"]})
    operators = fn table, prefix -> "(#{table}.#{prefix}_org_id = $1::text::uuid)" end

    rows =
      q(
        ctx,
        """
        SELECT quote_ident(con.conname), c.relname::text, c.oid::regclass::text, t.relname::text,
               (SELECT string_agg(format('c.%I = t.%I', a.attname, b.attname), ' AND ') FROM unnest(con.conkey, con.confkey) k(own, other)
                JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.own JOIN pg_attribute b ON b.attrelid = t.oid AND b.attnum = k.other)
        FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_class t ON t.oid = con.confrelid
        WHERE con.contype = 'f' AND t.relnamespace = current_schema()::regnamespace AND t.relname = ANY($1) ORDER BY 1, 2
        """,
        [Map.keys(prefixes)]
      )

    returning = for link <- links, do: {link["table"], link["name"]}

    mixed =
      for [name, relation, table, target, same] <- rows,
          {table, name} not in returning,
          apart = if(own = prefixes[relation], do: " <> " <> operators.("c", own), else: ""),
          [[count]] = q(ctx, "SELECT count(*) FROM #{table} c JOIN #{target} t ON #{same} WHERE #{operators.("t", prefixes[target])}#{apart}", [operator]),
          count > 0,
          do: "#{count} of #{table} (#{name})"

    if mixed != [] do
      raise RollbackRefused,
        message:
          "Samen.Schema: the operator's rows cannot go back to tables of their own, because these rows, which stay, and the operator's refer to " <>
            "each other: " <> Enum.join(mixed, ", ") <> ". Give those rows another reference, or none, then roll back again. Nothing was changed."
    end
  end

  # Runs at once, on the migration's own connection and in its transaction: what is counted here has to be true for what follows.
  defp q(ctx, sql, params \\ []), do: ctx.repo.query!(sql, params, timeout: :infinity, log: false).rows
end
