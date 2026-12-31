defmodule Samen.Schema.Introspect do
  @moduledoc false
  # Reads a table's shape out of Postgres so two databases (or a database and a committed snapshot) can be compared
  # (ADR-055). Everything is plain data (string keys, strings, booleans, integers, `nil`, sorted lists), so a snapshot
  # survives a JSON round trip unchanged.
  #
  # Sources: `information_schema.columns` (type, precision, nullability, default), `pg_indexes` (the index definition),
  # `pg_constraint` (primary key, unique, check, foreign key, exclusion; the NOT NULL rows Postgres 18 adds are skipped,
  # the columns already carry nullability), `pg_trigger` (definition, enabled state, and the trigger function: name, language, result type and its body as
  # normalised lines, independent of the schema the function lives in and of whitespace), `relpersistence`, row-level security, and
  # the table's ACL (the app role's privileges; everyone else is only reported, `grant_report/3`).
  #
  # Normalization, so a snapshot taken in one database matches another's: the current schema's qualifier is removed
  # from index, constraint and trigger definitions, and a shape's `grants` are the privileges the app's Postgres role (`:app_role`) holds on the table.
  # Reads use the repo's CURRENT connection, so inside a migration they see the migration's own transaction.

  @type table :: %{String.t() => term()}

  @fixed_privileges ~w(SELECT INSERT UPDATE DELETE TRUNCATE REFERENCES TRIGGER)

  @doc "Names of the base tables (including partitioned parents, not partitions) in the current schema."
  @spec table_names(module()) :: MapSet.t(String.t())
  def table_names(repo) do
    %{rows: rows} =
      repo.query!("""
      SELECT c.relname
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p') AND NOT c.relispartition
      """)

    rows |> Enum.map(&hd/1) |> MapSet.new()
  end

  @doc "`%{table => shape}` for each of `names` that exists (an absent table is simply not a key)."
  @spec snapshot(module(), [String.t()], keyword()) :: %{String.t() => table()}
  def snapshot(repo, names, opts \\ []) do
    present = table_names(repo)

    names
    |> Enum.filter(&MapSet.member?(present, &1))
    |> Map.new(&{&1, table(repo, &1, opts)})
  end

  @doc "The shape of one table: `columns`, `indexes`, `constraints`, `triggers`, `persistence`, `rls`, `grants`."
  @spec table(module(), String.t(), keyword()) :: table()
  def table(repo, name, opts \\ []) when is_binary(name) do
    role = Keyword.get(opts, :app_role)

    %{
      "columns" => columns(repo, name),
      "indexes" => indexes(repo, name),
      "constraints" => constraints(repo, name),
      "triggers" => triggers(repo, name),
      "persistence" => persistence(repo, name),
      "rls" => rls(repo, name),
      "grants" => grants(repo, name, role)
    }
  end

  defp columns(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT column_name, data_type, is_nullable, column_default, datetime_precision, character_maximum_length
        FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = $1
        ORDER BY column_name
        """,
        [name]
      )

    Map.new(rows, fn [col, type, nullable, default, precision, max_length] ->
      {col,
       %{"type" => type, "null" => nullable == "YES", "default" => default, "precision" => precision, "max_length" => max_length}}
    end)
  end

  defp indexes(repo, name) do
    %{rows: rows} =
      repo.query!(
        "SELECT indexname, indexdef FROM pg_indexes WHERE schemaname = current_schema() AND tablename = $1 ORDER BY indexname",
        [name]
      )

    Map.new(rows, fn [index, definition] -> {index, strip_schema(repo, definition)} end)
  end

  defp constraints(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT con.conname, con.contype::text, pg_get_constraintdef(con.oid)
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = $1 AND con.contype <> 'n'
        ORDER BY con.conname
        """,
        [name]
      )

    Map.new(rows, fn [constraint, type, definition] ->
      {constraint, %{"type" => type, "definition" => strip_schema(repo, definition)}}
    end)
  end

  defp triggers(repo, name) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT t.tgname, pg_get_triggerdef(t.oid), t.tgenabled::text,
               p.proname, l.lanname, pg_get_function_result(p.oid), p.prosrc, pn.nspname
        FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_proc p ON p.oid = t.tgfoid
        JOIN pg_namespace pn ON pn.oid = p.pronamespace
        JOIN pg_language l ON l.oid = p.prolang
        WHERE n.nspname = current_schema() AND c.relname = $1 AND NOT t.tgisinternal
        ORDER BY t.tgname
        """,
        [name]
      )

    %{rows: [[schema]]} = repo.query!("SELECT current_schema()")

    Map.new(rows, fn [trigger, definition, enabled, function, language, returns, source, function_schema] ->
      {trigger,
       %{
         "definition" => strip_function_schema(strip_schema(repo, definition)),
         "enabled" => enabled(enabled),
         "function" => %{
           "name" => function,
           "language" => language,
           "returns" => returns,
           "body" => normalize_body(source, [schema, function_schema])
         }
       }}
    end)
  end

  # The function's body as comparable lines: trimmed, runs of whitespace collapsed, blank lines gone, and the qualifier
  # of the schema it lives in (and of the current schema) removed. Where the function lives and how it is indented are
  # the deployment's business; what it DOES is not.
  defp normalize_body(source, schemas) do
    source
    |> String.split("\n")
    |> Enum.map(fn line -> line |> String.replace(~r/\s+/, " ") |> String.trim() end)
    |> Enum.map(fn line -> Enum.reduce(schemas, line, &String.replace(&2, &1 <> ".", "")) end)
    |> Enum.reject(&(&1 == ""))
  end

  defp strip_function_schema(definition),
    do: Regex.replace(~r/(EXECUTE (?:FUNCTION|PROCEDURE) )"?\w+"?\./, definition, "\\1")

  # a disabled trigger enforces nothing: the state is part of the shape
  defp enabled("O"), do: "enabled"
  defp enabled("D"), do: "disabled"
  defp enabled("R"), do: "replica only"
  defp enabled("A"), do: "always"

  defp persistence(repo, name) do
    %{rows: [[persistence]]} =
      repo.query!(
        "SELECT c.relpersistence::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = current_schema() AND c.relname = $1",
        [name]
      )

    case persistence do
      "p" -> "permanent"
      "u" -> "unlogged"
      "t" -> "temporary"
    end
  end

  # row-level security can hide or deny rows to the app role: whether it is on, forced, and the policies
  defp rls(repo, name) do
    %{rows: [[enabled, forced]]} =
      repo.query!(
        "SELECT c.relrowsecurity, c.relforcerowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = current_schema() AND c.relname = $1",
        [name]
      )

    %{rows: policies} =
      repo.query!(
        "SELECT policyname, cmd, permissive, qual, with_check FROM pg_policies WHERE schemaname = current_schema() AND tablename = $1 ORDER BY policyname",
        [name]
      )

    # the second lock is the app's own switch (`Samen.RowSecurity.Migration`), on in one app and off in the next, so it is no
    # part of the shape. Any other policy is.
    case Enum.split_with(policies, &(hd(&1) == Samen.RowSecurity.Migration.policy())) do
      {[_], []} -> %{"enabled" => false, "forced" => false, "policies" => %{}}
      {_, others} -> %{"enabled" => enabled, "forced" => forced, "policies" => Map.new(others, fn [policy | rest] -> {policy, rest} end)}
    end
  end

  # The app role's own privileges on the table, from the ACL itself (the owner's implicit rights included when the ACL is
  # unset). Only the APP ROLE is part of a shape: the owner and every other grantee are reported (`grant_report/3`), never
  # compared, because who built the table is the deployment's business and the rule is about what the app role can do.
  defp grants(_repo, _name, nil), do: []

  defp grants(repo, name, role) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT DISTINCT a.privilege_type
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
        JOIN pg_roles r ON r.oid = a.grantee
        WHERE n.nspname = current_schema() AND c.relname = $1 AND r.rolname = $2
        ORDER BY 1
        """,
        [name, role]
      )

    rows |> Enum.map(&hd/1) |> privileges()
  end

  @doc """
  The rewrite rules defined on `name` (`%{rule name => definition}`, from `pg_rules`). A kernel table has none: a rule can
  turn a write into nothing or into another statement without any trigger or privilege seeing it.
  """
  @spec rules(module(), String.t()) :: %{String.t() => String.t()}
  def rules(repo, name) do
    %{rows: rows} =
      repo.query!("SELECT rulename, definition FROM pg_rules WHERE schemaname = current_schema() AND tablename = $1 ORDER BY rulename", [name])

    Map.new(rows, fn [rule, definition] -> {rule, strip_schema(repo, definition)} end)
  end

  @doc """
  The privileges of an ACL as the shape records them: the fixed set (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`,
  `REFERENCES`, `TRIGGER`), sorted, without duplicates. A privilege a newer Postgres adds to the owner's defaults (`MAINTAIN`,
  Postgres 17) is not part of a shape, so a snapshot reads the same on every supported server.
  """
  @spec privileges([String.t()]) :: [String.t()]
  def privileges(acl) when is_list(acl), do: acl |> Enum.filter(&(&1 in @fixed_privileges)) |> Enum.uniq() |> Enum.sort()

  @doc """
  Who else holds privileges on `name`, for the adoption report: `%{owner:, grantees: [{label, [privilege]}], app_role_owner?:,
  app_role_superuser?:}`. A grantee is `"PUBLIC"` or a role name; the app role is left out (it is compared, not reported).
  """
  @spec grant_report(module(), String.t(), String.t() | nil) :: map()
  def grant_report(repo, name, role) do
    # an app role that is a MEMBER of the owning role holds the owner's rights too (it inherits the ownership)
    %{rows: rows} =
      repo.query!(
        """
        SELECT o.rolname, COALESCE(r.rolname, 'PUBLIC'), a.privilege_type
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_roles o ON o.oid = c.relowner
        CROSS JOIN LATERAL aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
        LEFT JOIN pg_roles r ON r.oid = a.grantee
        WHERE n.nspname = current_schema() AND c.relname = $1
        GROUP BY 1, 2, 3
        ORDER BY 2, 3
        """,
        [name]
      )

    %{rows: [[owner, member?]]} =
      repo.query!(
        """
        SELECT o.rolname,
               CASE WHEN EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $2::text) THEN pg_has_role($2::text, c.relowner, 'MEMBER') ELSE false END
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_roles o ON o.oid = c.relowner
        WHERE n.nspname = current_schema() AND c.relname = $1
        """,
        [name, role]
      )

    grantees =
      rows
      |> Enum.reject(fn [_, grantee, _] -> grantee == role end)
      |> Enum.group_by(fn [_, grantee, _] -> grantee end, fn [_, _, privilege] -> privilege end)
      |> Enum.sort()

    %{owner: owner, grantees: grantees, app_role_owner?: owner == role or member?, app_role_superuser?: superuser?(repo, role)}
  end

  @doc "Whether `role` is a Postgres superuser (a superuser is bound by no REVOKE)."
  @spec superuser?(module(), String.t() | nil) :: boolean()
  def superuser?(_repo, nil), do: false
  def superuser?(repo, role), do: match?(%{rows: [[true]]}, repo.query!("SELECT rolsuper FROM pg_roles WHERE rolname = $1", [role]))

  @doc "The privileges among `privileges` that `role` effectively holds on `name` (through the ACL, PUBLIC and role membership; a superuser holds all)."
  @spec effective_privileges(module(), String.t(), String.t(), [String.t()]) :: [String.t()]
  def effective_privileges(repo, name, role, privileges) do
    for privilege <- privileges,
        match?(
          %{rows: [[true]]},
          repo.query!("SELECT has_table_privilege($1, format('%I.%I', current_schema(), $2::text), $3)", [role, name, privilege])
        ),
        do: privilege
  end

  defp strip_schema(repo, definition) do
    %{rows: [[schema]]} = repo.query!("SELECT current_schema()")
    String.replace(definition, schema <> ".", "")
  end
end
