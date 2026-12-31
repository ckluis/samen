defmodule Samen.RowSecurity.Report do
  @moduledoc """
  Says which code reads or writes a covered table without naming whose rows (ADR-066). Postgres answers such a read with
  no rows, which looks like an empty page; this names the table and the line, once per line, as a warning in the log:

      config :samen_core, Samen.RowSecurity, enabled: true, report: true

  It is for development and test. It logs the name of a table and a place in the code, never a value.
  """

  require Logger

  alias Samen.RowSecurity
  alias Samen.RowSecurity.Migration

  @seen {__MODULE__, :seen}
  @tables {__MODULE__, :tables}
  # what lies between the app's code and the statement
  @below [:ash, :ash_sql, :ash_postgres, :ecto, :ecto_sql, :db_connection, :postgrex, :telemetry, :elixir, :stdlib, :spark, :kernel]

  @doc false
  def on?, do: :samen_core |> Application.get_env(RowSecurity, []) |> Keyword.get(:report, false) == true

  @doc false
  def unnamed(repo, queryable) do
    case Enum.find(tables(repo), fn {name, _gives} -> reads?(queryable, name) end) do
      nil -> :ok
      {table, gives} -> once(table, gives, place())
    end
  end

  defp once(table, gives, place) do
    seen = :persistent_term.get(@seen, MapSet.new())

    unless MapSet.member?(seen, {table, place}) do
      :persistent_term.put(@seen, MapSet.put(seen, {table, place}))
      Logger.warning("row security: #{table} is read or written without naming whose rows, so Postgres gives #{gives}: #{place}")
    end

    :ok
  end

  defp tables(repo) do
    case :persistent_term.get({@tables, repo}, nil) do
      nil ->
        covered = RowSecurity.with_rows({:across, "the names of the covered tables"}, fn -> Migration.tables(repo) end)
        names = for %{on: true} = table <- covered, do: {table.name, if(table.required or table.key, do: "none", else: "only those without an organization")}
        :persistent_term.put({@tables, repo}, names)
        names

      names ->
        names
    end
  end

  defp reads?(sql, table) when is_binary(sql), do: sql =~ ~r/\b#{table}\b/
  defp reads?(%Ecto.Query{from: %{source: {name, _}}}, table), do: name == table
  defp reads?(%Ecto.Query{from: %{source: %Ecto.SubQuery{query: query}}}, table), do: reads?(query, table)
  defp reads?({name, _schema}, table), do: name == table
  defp reads?(%Ecto.Changeset{data: data}, table), do: reads?(data, table)
  defp reads?(%{__meta__: %{source: name}}, table), do: name == table
  defp reads?(module, table) when is_atom(module) and not is_nil(module), do: function_exported?(module, :__schema__, 1) and module.__schema__(:source) == table
  defp reads?(_, _table), do: false

  defp place do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    stack
    |> Enum.reject(&below?/1)
    |> Enum.take(4)
    |> Enum.map_join(" < ", fn {module, name, arity, at} -> "#{inspect(module)}.#{name}/#{arity} (#{at[:file]}:#{at[:line]})" end)
  end

  defp below?({module, _name, _arity, _at}) do
    String.starts_with?(inspect(module), "Samen.RowSecurity") or
      case :application.get_application(module) do
        {:ok, app} -> app in @below
        :undefined -> true
      end or function_exported?(module, :__adapter__, 0)
  end
end
