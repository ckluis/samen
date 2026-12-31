defmodule Samen.RowSecurity.Check do
  @moduledoc """
  Whether the second lock (ADR-066) holds in a database: a switch that is on, over tables without the policy or for a user
  Postgres does not bind, would be a lock only on paper.

  `problems/1` is about the build and the tables: `mix samen.verify.row_security` prints it, and an app with one does not
  start. `unbound/1` is about the user the app connects with. A superuser, a role with BYPASSRLS and the owner of the tables
  pass by every policy, so a production build does not start with one; in development, where that is the usual user, it is said
  in the log. With the switch off nothing is asked.
  """

  require Logger

  alias Samen.RowSecurity
  alias Samen.RowSecurity.Migration

  @guide "docs/guides/row-security.md"

  @doc "What is missing in the build or in the tables: a sentence for each, none when the lock is off."
  @spec problems(module()) :: [String.t()]
  def problems(repo) do
    if RowSecurity.enabled?(), do: repo_problems(repo) ++ table_problems(repo), else: []
  end

  @doc "The covered tables whose policy does not bind the user `repo` connects with."
  @spec unbound(module()) :: [String.t()]
  def unbound(repo) do
    if RowSecurity.enabled?(), do: for(%{on: true, active: false, name: name} <- covered(repo), do: name), else: []
  end

  @doc "Refuse a start on which the lock would not hold (`Samen.Schema.Status` runs it). `:env_reader` stands in for `Mix.env/0` in a test."
  @spec boot_check!(module(), keyword()) :: :ok
  def boot_check!(repo, opts \\ []) do
    case problems(repo) do
      [] -> bound!(repo, Keyword.get(opts, :env_reader, &Mix.env/0))
      problems -> refuse!(Enum.join(problems, " "))
    end
  end

  @doc "One line about the lock, for `mix samen.doctor --db`."
  @spec describe(module()) :: String.t()
  def describe(repo) do
    case {problems(repo), unbound(repo)} do
      {[], []} -> "ready (#{length(covered(repo))} tables)"
      {[], unbound} -> "NOT READY: " <> user_text(repo, unbound)
      {problems, _} -> "NOT READY: " <> Enum.join(problems, " ")
    end
  end

  defp bound!(repo, env_reader) do
    case unbound(repo) do
      [] -> :ok
      unbound -> if Samen.Kms.prod?(env_reader), do: refuse!(user_text(repo, unbound)), else: Logger.info("[Samen.RowSecurity] " <> user_text(repo, unbound))
    end

    :ok
  end

  defp repo_problems(repo) do
    if function_exported?(repo, :__row_security__, 0),
      do: [],
      else: ["#{inspect(repo)} does not name whose rows a statement works on: add `use Samen.RowSecurity.Repo` to it."]
  end

  defp table_problems(repo) do
    known = for table <- Migration.tables(repo), do: table.name
    bare = for %{on: false, name: name} <- covered(repo), do: name
    unknown = RowSecurity.excepted() -- known

    said(known == [], "This database has no table with an organization column.") ++
      said(bare != [], "These tables have no policy: #{Enum.join(bare, ", ")}. Run `Samen.RowSecurity.Migration.up(repo())` in a migration, or name them in `except:`.") ++
      said(unknown != [], "`except:` names tables that are not there: #{Enum.join(unknown, ", ")}.")
  end

  defp said(true, text), do: [text]
  defp said(false, _text), do: []

  defp covered(repo), do: for(table <- Migration.tables(repo), table.name not in RowSecurity.excepted(), do: table)

  defp user_text(repo, unbound) do
    [[user]] = repo.query!("SELECT current_user::text").rows

    # text: for whoever runs the app: the log and the refused start
    "The database user #{user} is not bound by the policies of #{length(unbound)} tables: it is a superuser, has BYPASSRLS or owns them. Serve with a user of its own (`DATABASE_URL`) and migrate with the owner (`DATABASE_OWNER_URL`)."
  end

  defp refuse!(text) do
    # text: for whoever runs the app: the log and the refused start
    message = "Row-level security is on (`config :samen_core, Samen.RowSecurity`), and this database does not hold it. #{text} See #{@guide}."
    Logger.error(message)
    raise Samen.Schema.NotReady, message: message
  end
end
