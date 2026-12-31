defmodule Samen.RowSecurity.Repo do
  @moduledoc """
  The part of the second lock that sits in the app's repo (ADR-066): `use Samen.RowSecurity.Repo` after
  `use AshPostgres.Repo`. With `Samen.RowSecurity` off, each function is the one it was.

  With it on, a statement runs in a transaction whose first statement names the rows (`set_config(…, true)`, which ends
  with the transaction, so nothing stays on a connection of the pool or of a pooler). A statement of a process that names
  no rows runs as it is: Postgres then gives none.

  `Ecto.Adapters.SQL.query/4` does not pass through here. Inside a transaction it works on the rows the transaction
  named; outside one it finds no row of a covered table.
  """

  alias Samen.RowSecurity
  alias Samen.RowSecurity.Report

  @applied {__MODULE__, :applied}
  @name_rows "SELECT set_config('samen.org_id', $1, true), set_config('samen.across', $2, true)"

  # these statements are not the app's: they are in no log and in no count of its queries
  @unseen [log: false, telemetry_event: nil]
  # said instead, once for a transaction of our own: whoever watches for a statement sees one whose BEGIN failed too
  @event [:samen, :row_security, :transaction]

  # name and highest arity: the lower ones call it with their defaults
  @reads [all: 2, all_by: 3, get: 3, get!: 3, get_by: 3, get_by!: 3, one: 2, one!: 2, exists?: 2] ++
           [aggregate: 3, aggregate: 4, preload: 3, reload: 2, reload!: 2, stream: 2, explain: 3]
  @writes [insert: 2, insert!: 2, update: 2, update!: 2, delete: 2, delete!: 2, insert_or_update: 2, insert_or_update!: 2] ++
            [insert_all: 3, update_all: 3, delete_all: 2, query: 3, query!: 3, query_many: 3, query_many!: 3]
  @transactions [transaction: 2, transact: 2]

  defmacro __using__(_opts) do
    quote do
      @before_compile Samen.RowSecurity.Repo
      def on_transaction_begin(reason), do: Samen.RowSecurity.action_begins(reason)
      defoverridable on_transaction_begin: 1

      @doc false
      def __row_security__, do: true
    end
  end

  defmacro __before_compile__(env) do
    for {name, arity} <- @reads ++ @writes ++ @transactions, Module.defines?(env.module, {name, arity}, :def) do
      args = Macro.generate_arguments(arity, __MODULE__)

      body =
        cond do
          name in [:transaction, :transact] ->
            [work, opts] = args
            quote do: Samen.RowSecurity.Repo.transaction(__MODULE__, unquote(work), fn work -> super(work, unquote(opts)) end)

          name in [:query, :query_many] ->
            quote do: Samen.RowSecurity.Repo.answer(__MODULE__, unquote(hd(args)), fn -> super(unquote_splicing(args)) end)

          true ->
            quote do: Samen.RowSecurity.Repo.run(__MODULE__, unquote(hd(args)), fn -> super(unquote_splicing(args)) end)
        end

      quote do
        defoverridable [{unquote(name), unquote(arity)}]
        def unquote(name)(unquote_splicing(args)), do: unquote(body)
      end
    end
  end

  @doc false
  def run(repo, queryable, fun) do
    cond do
      not RowSecurity.enabled?() or Process.get(@applied) == :naming -> fun.()
      repo.in_transaction?() -> in_transaction(repo, whose(repo, queryable), fun)
      true -> own_transaction(repo, queryable, whose(repo, queryable), fun)
    end
  end

  @doc false
  # `query/3` answers with the error where a transaction raises it: no connection, or a statement that was refused
  def answer(repo, sql, fun) do
    run(repo, sql, fun)
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] -> {:error, error}
  end

  defp whose(repo, queryable) do
    rows = RowSecurity.rows_for(queryable)
    if rows == :none and Report.on?(), do: Report.unnamed(repo, queryable)
    rows
  end

  @doc false
  def transaction(repo, work, super) do
    if RowSecurity.enabled?() and Process.get(@applied) != :naming do
      nested(repo, work, super)
    else
      super.(work)
    end
  end

  defp nested(repo, work, super) do
    outermost? = not repo.in_transaction?()
    action = RowSecurity.action()
    applied = Process.get(@applied)
    if outermost?, do: Process.delete(@applied)

    try do
      super.(named_first(repo, work))
    after
      RowSecurity.action_ends(action)
      if outermost?, do: ended(repo, applied)
    end
  end

  # raw SQL in the function finds the rows named, before the first statement that passes through the repo
  defp named_first(repo, work) when is_function(work, 0) do
    fn ->
      name(repo, RowSecurity.rows())
      work.()
    end
  end

  defp named_first(repo, work) when is_function(work, 1) do
    fn repo_arg ->
      name(repo, RowSecurity.rows())
      work.(repo_arg)
    end
  end

  defp named_first(_repo, multi), do: multi

  defp ended(repo, applied) do
    if applied, do: Process.put(@applied, applied), else: Process.delete(@applied)
    # the sandbox of a test goes on in one real transaction, where the setting would stay
    if sandbox?(repo), do: name_now(repo, :none)
  end

  defp in_transaction(repo, rows, fun) do
    name(repo, rows)
    result = fun.()
    # a refused statement may be rolled back to a savepoint, and the setting goes back with it
    if match?({:error, _}, result), do: Process.delete(@applied)
    result
  rescue
    error ->
      Process.delete(@applied)
      reraise error, __STACKTRACE__
  end

  # No rows were named, so there is nothing to tell Postgres: it gives none.
  defp own_transaction(_repo, _queryable, :none, fun), do: fun.()

  # Postgres refuses these in a transaction. They read no rows for the app: the owner of the table runs them.
  defp own_transaction(repo, sql, rows, fun) when is_binary(sql) do
    if sql =~ ~r/\A\s*(vacuum|(create|drop|reindex)\b.*\bconcurrently|(create|drop)\s+(database|tablespace)|alter\s+system)\b/is,
      do: fun.(),
      else: own_transaction(repo, nil, rows, fun)
  end

  defp own_transaction(repo, _queryable, rows, fun) do
    :telemetry.execute(@event, %{}, %{repo: repo, query: "begin"})

    RowSecurity.with_rows(rows, fn ->
      # a refused write has aborted the transaction, so it ends as a rollback and the answer stays the refusal
      work = fn -> with {:error, _} = refused <- fun.(), do: repo.rollback({__MODULE__, refused}) end

      case repo.transaction(work, @unseen) do
        {:ok, result} -> result
        {:error, {__MODULE__, refused}} -> refused
      end
    end)
  end

  defp name(repo, rows) do
    unless Process.get(@applied) == rows do
      name_now(repo, rows)
      Process.put(@applied, rows)
    end
  end

  defp name_now(repo, rows) do
    before = Process.put(@applied, :naming)

    try do
      repo.query!(@name_rows, settings(rows), [cache_statement: "samen_name_rows"] ++ @unseen)
    after
      if before, do: Process.put(@applied, before), else: Process.delete(@applied)
    end
  end

  defp settings({:org, org_id}), do: [org_id, ""]
  defp settings({:across, _why}), do: ["", "on"]
  defp settings(:none), do: ["", ""]

  defp sandbox?(repo), do: Keyword.get(repo.config(), :pool) == Ecto.Adapters.SQL.Sandbox
end
