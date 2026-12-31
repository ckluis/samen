defmodule Samen.RowSecurity.Migration do
  @moduledoc """
  The policies of the second lock (ADR-066), for a migration of the app:

      def up, do: Samen.RowSecurity.Migration.up(repo())
      def down, do: Samen.RowSecurity.Migration.down(repo())

  `up/2` covers each table that has an organization column (`<abbrev>_org_id`), and can run again: a table that has the
  policy gets it anew. `only:` and `except:` take table names, for an app that turns it on table by table; the tables named
  in `except:` of `config :samen_core, Samen.RowSecurity` go without in any case. A migration that makes a table with an
  organization column runs it again (`mix samen.verify.row_security` finds the one that does not).

  A policy on its own changes nothing for the owner of a table, which is the user that migrates and makes backups. It
  binds the user the app serves with; `grant/2` gives that user what it needs.
  """

  alias Samen.Policy.OrgIsSelf
  alias Samen.RowSecurity

  @policy "samen_rows"

  # The audit trail: one chain per organization and one for the app itself, written from every plane and before anybody is
  # signed in. It is append-only, holds no personal data, and its hashes show a change.
  @audit_trail ~w(aud_chain brc_break_glass_anchor)

  # append-only tables of the audit trail: the app adds rows and reads them
  @append_only ~w(aud_event aud_chain)

  @doc "The name of the policy, the same on every table."
  @spec policy() :: String.t()
  def policy, do: @policy

  @doc "Put the policy on the tables that have an organization column."
  @spec up(module(), keyword()) :: :ok
  def up(repo, opts \\ []) do
    for table <- repo |> tables() |> chosen(opts), sql <- on(table), do: repo.query!(sql)
    :ok
  end

  @doc "Take the policy off again."
  @spec down(module(), keyword()) :: :ok
  def down(repo, opts \\ []) do
    for table <- repo |> tables() |> chosen(opts), sql <- off(table), do: repo.query!(sql)
    :ok
  end

  @doc """
  Give `role`, the user the app serves with, the rights it needs on what is there and on what the owner makes later.

  The app itself makes the monthly parts of the audit trail (`Samen.AuditEvent.PartitionManager`), and Postgres lets only
  the owner of `aud_event` do that, so that one table goes to `role`, without the right to change or delete a row. The user
  that migrates becomes a member of `role`, and so keeps its rights on it.
  """
  @spec grant(module(), String.t()) :: :ok
  def grant(repo, role) do
    role = role!(role)
    schema = schema(repo)

    for sql <- [
          "GRANT USAGE ON SCHEMA #{schema} TO #{role}",
          "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA #{schema} TO #{role}",
          "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA #{schema} TO #{role}",
          "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA #{schema} TO #{role}",
          "ALTER DEFAULT PRIVILEGES IN SCHEMA #{schema} GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO #{role}",
          "ALTER DEFAULT PRIVILEGES IN SCHEMA #{schema} GRANT USAGE, SELECT ON SEQUENCES TO #{role}"
        ],
        do: repo.query!(sql)

    if exists?(repo, "aud_event"), do: hand_over_audit(repo, schema, role)
    for table <- @append_only, exists?(repo, table), do: repo.query!("REVOKE UPDATE, DELETE, TRUNCATE ON #{table} FROM #{role}")
    :ok
  end

  defp hand_over_audit(repo, schema, role) do
    if repo.query!("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").rows == [[false]],
      do: repo.query!("GRANT #{role} TO CURRENT_USER")

    repo.query!("GRANT CREATE ON SCHEMA #{schema} TO #{role}")

    for [table] <- repo.query!("SELECT relid::text FROM pg_partition_tree('aud_event')").rows,
        sql <- ["ALTER TABLE #{table} OWNER TO #{role}", "REVOKE UPDATE, DELETE, TRUNCATE ON #{table} FROM #{role}"],
        do: repo.query!(sql)
  end

  @doc "The tables with an organization column: name, that column, its type, the key when the row is an organization, and whether the policy is on."
  @spec tables(module()) :: [map()]
  def tables(repo) do
    anchors = anchors()

    %{rows: rows} =
      repo.query!("""
      SELECT c.relname, a.attname, format_type(a.atttypid, NULL), a.attnotnull, c.relrowsecurity,
             EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid AND p.polname = '#{@policy}'),
             row_security_active(c.oid)
      FROM pg_class c
      JOIN pg_attribute a ON a.attrelid = c.oid AND NOT a.attisdropped AND a.attname ~ '^[a-z]{3}_org_id$'
      WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition
      ORDER BY c.relname, a.attnum
      """)

    rows
    |> Enum.uniq_by(&hd/1)
    |> Enum.reject(&(hd(&1) in @audit_trail))
    |> Enum.map(fn [name, column, type, required, enabled, policy, active] ->
      %{name: name, column: column, type: type, required: required, key: anchors[name], on: enabled and policy, active: active}
    end)
  end

  defp chosen(tables, opts) do
    tables = Enum.reject(tables, &(&1.name in RowSecurity.excepted()))
    except = Keyword.get(opts, :except, [])
    only = Keyword.get(opts, :only)
    names = Enum.map(tables, & &1.name)

    case Enum.reject(except ++ (only || []), &(&1 in names)) do
      [] -> Enum.filter(tables, &((is_nil(only) or &1.name in only) and &1.name not in except))
      unknown -> raise ArgumentError, "no table with an organization column is named #{Enum.join(unknown, ", ")}"
    end
  end

  defp on(table) do
    name = quoted(table.name)
    rule = rule(table)

    [
      "DROP POLICY IF EXISTS #{@policy} ON #{name}",
      "CREATE POLICY #{@policy} ON #{name} USING (#{rule}) WITH CHECK (#{rule})",
      "ALTER TABLE #{name} ENABLE ROW LEVEL SECURITY"
    ]
  end

  defp off(table) do
    name = quoted(table.name)
    ["ALTER TABLE #{name} DISABLE ROW LEVEL SECURITY", "DROP POLICY IF EXISTS #{@policy} ON #{name}"]
  end

  # A row without an organization (a person's account and its sessions, what the operator keeps) belongs to none, so this
  # lock has nothing to say about it. The table of the organizations is the exception: there the row is one.
  #
  # The rule is a CASE because of the planner. It takes a comparison here as one more filter next to the query's own
  # `org_id = …`, thinks that almost no row is left, and sorts where it should walk the index. A CASE it does not estimate.
  # What was named is asked in a sub-select, which Postgres runs once for a statement and not again for each row.
  defp rule(%{type: type, column: column, key: key, required: required}) do
    named = "(SELECT NULLIF(current_setting('samen.org_id', true), '')" <> if(type == "uuid", do: "::uuid)", else: ")")
    own = Enum.map_join(Enum.reject([column, key], &is_nil/1), " ", &"WHEN #{quoted(&1)} = #{named} THEN true")
    of_none = if required or key, do: "", else: " WHEN #{quoted(column)} IS NULL THEN true"
    "CASE #{own}#{of_none} ELSE (SELECT COALESCE(current_setting('samen.across', true), '') = 'on') END"
  end

  # the table of the organizations themselves: a row belongs to the organization it is
  defp anchors do
    for resource <- Samen.Erasure.Completeness.resources(domains: Samen.HostDomains.registry()),
        Ash.DataLayer.data_layer(resource) == AshPostgres.DataLayer,
        anchor?(resource),
        into: %{} do
      [key] = Ash.Resource.Info.primary_key(resource)
      {AshPostgres.DataLayer.Info.table(resource), to_string(Ash.Resource.Info.attribute(resource, key).source)}
    end
  end

  defp anchor?(resource) do
    resource
    |> Ash.Policy.Info.policies()
    |> Enum.any?(fn policy -> Enum.any?(policy.policies, &match?(%{check_module: OrgIsSelf}, &1)) end)
  end

  defp exists?(repo, table), do: repo.query!("SELECT to_regclass($1) IS NOT NULL", [table]).rows == [[true]]
  defp schema(repo), do: repo.query!("SELECT quote_ident(current_schema())").rows |> hd() |> hd()
  defp quoted(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  defp role!(role) do
    if is_binary(role) and role =~ ~r/\A[a-z_][a-z0-9_]*\z/,
      do: role,
      else: raise(ArgumentError, "the role is an unquoted lowercase name (a-z, 0-9, _), got: #{inspect(role)}")
  end
end
