defmodule Samen.RowSecurity.Proof do
  @moduledoc """
  A proof of the second lock (ADR-066) for each covered table of a database, for a test:

      test "the database gives one organization no row of another" do
        assert Samen.RowSecurity.Proof.failures(MyApp.Repo) == []
      end

  For each table it writes a row of one organization and a row of another, and then asks for them as the user an app serves
  with, by plain SQL, so nothing of the app's own limits is in between. The organization that is named gets its own row and
  no other, one that is not named gets none, `across` gets both, and a row of another organization is refused.

  All of it is one transaction that is rolled back: the rows, the user and, with `install: true`, the policies themselves, for
  an app whose database does not have them. It needs a user that may make a role and set `session_replication_role` (the
  superuser of a test database), and it locks the tables, so the test is not `async`.
  """

  alias Ecto.Adapters.SQL
  alias Samen.RowSecurity
  alias Samen.RowSecurity.Migration

  @role "samen_rows_proof"

  @doc "What does not hold, a sentence for each: none when the lock does. No covered table at all is a failure too."
  @spec failures(module(), keyword()) :: [String.t()]
  def failures(repo, opts \\ []) do
    {:error, {:proved, failures}} =
      repo.transaction(
        fn ->
          if opts[:install], do: Migration.up(repo)
          repo.rollback({:proved, prove(repo)})
        end,
        timeout: :infinity
      )

    failures
  end

  @doc "The tables the proof is about."
  @spec tables(module()) :: [String.t()]
  def tables(repo), do: for(table <- Migration.tables(repo), table.name not in RowSecurity.excepted(), do: table.name)

  defp prove(repo) do
    case Enum.filter(Migration.tables(repo), &(&1.name not in RowSecurity.excepted())) do
      [] ->
        ["there is no table with an organization column"]

      tables ->
        role = role(repo, tables)
        # the row is there for its organization only: what it refers to, and what it must look like, is not the question
        sql!(repo, "SET LOCAL session_replication_role = replica")
        [[schema]] = sql!(repo, "SELECT quote_ident(current_schema())").rows
        sql!(repo, "GRANT USAGE ON SCHEMA #{schema} TO #{role}")
        Enum.flat_map(tables, &prove_table(repo, &1, role))
    end
  end

  # a user the policies bind: a new one, or the one connected with when they bind it already
  defp role(repo, tables) do
    if Enum.all?(tables, & &1.active) do
      repo |> sql!("SELECT quote_ident(current_user)") |> Map.fetch!(:rows) |> hd() |> hd()
    else
      sql!(repo, "CREATE ROLE #{@role} NOSUPERUSER NOBYPASSRLS")
      @role
    end
  end

  defp prove_table(repo, table, role) do
    name = quoted(table.name)
    sql!(repo, "GRANT SELECT, INSERT ON #{name} TO #{role}")
    for [check] <- checks(repo, table.name), do: sql!(repo, "ALTER TABLE #{name} DROP CONSTRAINT #{quoted(check)}")

    columns = needed_columns(repo, table)
    [own, other, third] = for _ <- 1..3, do: Ecto.UUID.generate()
    name_rows(repo, own, "on")
    for org <- [own, other], do: sql!(repo, insert(table, columns, org))

    [[before]] = sql!(repo, "SELECT current_setting('role')").rows
    sql!(repo, "SET LOCAL ROLE #{role}")

    told =
      [
        said(seen(repo, table, own, "", [own, other]) != [own], "the organization that is named does not get exactly its own row"),
        said(seen(repo, table, third, "", [own, other]) != [], "an organization gets a row of another"),
        said(seen(repo, table, "", "", [own, other]) != [], "a statement that names nobody gets a row"),
        said(seen(repo, table, "", "on", [own, other]) != Enum.sort([own, other]), "work across organizations does not get the rows"),
        said(takes?(repo, table, columns, own, third), "an organization writes a row of another"),
        said(not takes?(repo, table, columns, third, third), "an organization cannot write a row of its own")
      ]

    sql!(repo, "SET LOCAL ROLE #{before}")
    for text when is_binary(text) <- told, do: "#{table.name}: #{text}"
  end

  defp said(true, text), do: text
  defp said(false, _text), do: nil

  # the organizations of the rows a statement finds that leaves the app's own limit out
  defp seen(repo, table, org, across, of) do
    name_rows(repo, org, across)
    column = quoted(table.key || table.column)
    rows = sql!(repo, "SELECT #{column}::text FROM #{quoted(table.name)} WHERE #{column}::text = ANY($1)", [of]).rows
    rows |> List.flatten() |> Enum.sort()
  end

  defp takes?(repo, table, columns, named, org) do
    name_rows(repo, named, "")
    sql!(repo, "SAVEPOINT samen_rows_proof")
    result = SQL.query(repo, insert(table, columns, org), [], mode: :savepoint)
    sql!(repo, "ROLLBACK TO SAVEPOINT samen_rows_proof")

    case result do
      {:ok, _} -> true
      # refused by the policy, and by nothing else
      # text: Postgres's own message
      {:error, %{postgres: %{code: :insufficient_privilege, message: "new row violates row-level security policy" <> _}}} -> false
      {:error, error} -> raise error
    end
  end

  defp insert(table, columns, org) do
    own = quoted(table.key || table.column)
    names = [own | Enum.map(columns, &quoted(&1.name))]
    values = ["'#{org}'" | Enum.map(columns, &value/1)]
    "INSERT INTO #{quoted(table.name)} (#{Enum.join(names, ", ")}) VALUES (#{Enum.join(values, ", ")})"
  end

  # a value of the type of the column, new each time
  defp value(%{enum: label}) when is_binary(label), do: "'#{String.replace(label, "'", "''")}'"
  defp value(%{category: "A"}), do: "'{}'"
  # a type of several parts, each of them empty
  defp value(%{category: "C", parts: parts}), do: "'(#{String.duplicate(",", parts - 1)})'"
  defp value(%{category: "B"}), do: "true"
  defp value(%{category: "D", type: "time" <> _}), do: "'now'"
  defp value(%{category: "D", type: type}), do: "('2001-01-01'::date + #{Enum.random(1..100_000)})::#{type}"
  defp value(%{category: "N", type: type}), do: "#{Enum.random(1..30_000)}::#{type}"
  defp value(%{category: "R"}), do: "'empty'"
  defp value(%{type: "uuid"}), do: "gen_random_uuid()"
  defp value(%{type: type}) when type in ["json", "jsonb"], do: "'{}'"
  defp value(%{type: "bytea"}), do: "decode(md5(random()::text), 'hex')"
  defp value(%{type: type}), do: "md5(random()::text)::#{type}"

  # what has to be given: not null, and neither a default nor a value of the database's own
  defp needed_columns(repo, table) do
    sql!(
      repo,
      """
      SELECT a.attname, format_type(a.atttypid, a.atttypmod), t.typcategory::text,
             (SELECT e.enumlabel::text FROM pg_enum e WHERE e.enumtypid = t.oid ORDER BY e.enumsortorder LIMIT 1),
             (SELECT c.relnatts::int FROM pg_class c WHERE c.oid = t.typrelid)
      FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
      WHERE a.attrelid = to_regclass($1) AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull AND NOT a.atthasdef
        AND a.attidentity = '' AND a.attname <> ALL($2)
      ORDER BY a.attnum
      """,
      [quoted(table.name), [table.key || table.column]]
    ).rows
    |> Enum.map(fn [name, type, category, enum, parts] -> %{name: name, type: type, category: category, enum: enum, parts: parts} end)
  end

  defp checks(repo, name),
    do: sql!(repo, "SELECT conname FROM pg_constraint WHERE conrelid = to_regclass($1) AND contype IN ('c', 'x')", [quoted(name)]).rows

  defp name_rows(repo, org, across),
    do: sql!(repo, "SELECT set_config('samen.org_id', $1, true), set_config('samen.across', $2, true)", [org, across])

  # not through the repo's own functions, which name the rows of the process
  defp sql!(repo, sql, params \\ []), do: SQL.query!(repo, sql, params)

  defp quoted(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")
end
