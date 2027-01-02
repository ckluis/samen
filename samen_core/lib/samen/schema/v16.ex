defmodule Samen.Schema.V16 do
  @moduledoc false
  # The index of the ticket list, which shows the newest ticket first: `(org_id, inserted_at, id)` on the tickets of the suite Support, on a table another
  # step made or took over. An app that does not list the suite does not need the step. The index of the order by subject stays: the page still offers it.
  #
  # It is built in the migration's transaction, and writes to the tickets wait until the step ends. The step waits 5 seconds for the lock and then fails,
  # changing nothing. It refuses a table with more rows than `config :samen_core, :schema_index_row_limit` and prints the `CREATE INDEX CONCURRENTLY` to run
  # first; the next run finds the index, as it finds the one `mix samen.gen.indexes` wrote (`Samen.Schema.SuiteMove`).
  #
  # The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, AdoptionError, SuiteMove}
  alias Samen.Suite.Names

  @suites [support: Samen.Scopes.Support]
  # {role, columns, the end of the index name, options}, as in V02
  @indexes [{:ticket, ~w(org_id inserted_at id), "org_inserted_at_id_idx", []}]

  @doc "The suite this step adds to, by group."
  @spec adds_to() :: SuiteMove.suites()
  def adds_to, do: @suites

  @doc "The indexes of the step, by role."
  @spec indexes(atom()) :: [SuiteMove.index()]
  def indexes(:support), do: SuiteMove.index_list(@indexes)

  @doc "The committed definitions of the step's indexes, by role: table to index to definition."
  @spec shape(atom()) :: %{String.t() => %{String.t() => String.t()}}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(16), Atom.to_string(group))

  @doc "Whether `definition` is that of the index this step adds, under this app's names: a step before it takes a table that has it already."
  @spec adds?(String.t(), String.t(), String.t()) :: boolean()
  def adds?(table, name, definition), do: definitions()[table][name] == definition

  # the table belongs to the step that made it
  @impl true
  def tables, do: []

  @impl true
  def meta do
    %{phase: :expand, reversible: true, notes: ["adds the index of the ticket list in its order, newest first: writes to the tickets wait while it is built"]}
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    # one of another shape, or whose build did not finish, is not the index either: the report then says that the migration will refuse
    found = found(repo, " AND indexname IN (SELECT indexrelid::regclass::text FROM pg_index WHERE indisvalid)")
    for {group, _suite} <- there(repo, component), Enum.any?(wanted(), &(found[&1.name] != definitions()[&1.table][&1.name])), do: {group, touched()}
  end

  @impl true
  @spec plan(Samen.Schema.Ctx.t(), atom()) :: Adopt.plan()
  def plan(ctx, :support) do
    found = found(ctx.repo)
    {present, missing} = Enum.split_with(wanted(), &Map.has_key?(found, &1.name))

    other =
      for %{table: table, name: name} <- present, definitions()[table][name] != found[name],
        do: %{table: table, kind: :index, name: name, expected: definitions()[table][name], actual: found[name]}

    case SuiteMove.invalid(ctx, touched()) ++ other ++ Enum.flat_map(missing, &SuiteMove.blockers(ctx, &1)) do
      [_ | _] = differences -> {:refuse, Enum.join(touched(), ", "), differences}
      [] when missing == [] -> {:adopt, []}
      [] -> {:converge, variant(missing), Enum.map(missing, &missing/1), []}
    end
  end

  @impl true
  def up(ctx) do
    plans = for {group, _suite} <- there(ctx.repo, ctx.component), do: plan(ctx, group)
    for {:refuse, tables, differences} <- plans, do: raise(AdoptionError, context: tables, differences: differences)
    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")
    for {:converge, variant, _, _} <- plans, sql <- variant.converge.(ctx), do: Ecto.Migration.execute(sql)
    {:ok, for({:converge, _, differences, _} <- plans, %{table: table, name: name} <- differences, do: "#{table}: built the index #{name}")}
  end

  @impl true
  def down(ctx) do
    for _listed <- there(ctx.repo, ctx.component), index <- wanted(), do: Ecto.Migration.execute("DROP INDEX IF EXISTS #{index.name}")
    :ok
  end

  # the suite, when its tables are in this database: a step before this one moves them
  defp there(repo, component) do
    listed = SuiteMove.listed(@suites)
    listed -- SuiteMove.unrecorded(listed, repo, component)
  end

  defp prefixes, do: Names.prefixes(@suites[:support])
  defp wanted, do: Enum.map(indexes(:support), &SuiteMove.render_index(&1, prefixes()))
  defp touched, do: wanted() |> Enum.map(& &1.table) |> Enum.uniq()
  defp definitions, do: SuiteMove.render(shape(:support), prefixes())

  # the indexes on the tickets, by name
  defp found(repo, only \\ "") do
    %{rows: rows} =
      repo.query!("SELECT indexname::text, replace(indexdef, ' ON ' || schemaname || '.', ' ON ') FROM pg_indexes WHERE schemaname = current_schema() AND tablename = ANY($1)#{only}", [touched()])

    Map.new(rows, &List.to_tuple/1)
  end

  defp missing(index),
    do: %{table: index.table, kind: :missing_index, name: index.name, expected: SuiteMove.index_sql(index, "CONCURRENTLY IF NOT EXISTS "), actual: :absent}

  # `plan/2` has compared already: nobody asks the fingerprint of this one
  defp variant(missing),
    do: %{name: "before_newest_first", fingerprint: &is_list/1, converge: fn _ctx -> Enum.map(missing, &SuiteMove.index_sql(&1, "IF NOT EXISTS ")) end}
end
