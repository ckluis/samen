defmodule Samen.Schema.V11 do
  @moduledoc false
  # The step of the `samen` schema that adds the indexes an app with much data needs: each is one that a page, a scan or a job of the framework
  # reads by, and that keeps it from reading a whole table.
  #
  # It adds them to the suites an app lists, on tables another step made or took over. An app that lists none of them does not need it. A
  # suite an app lists later gets them from a new delegate migration of the same version: the step asks the database what is missing.
  #
  # An index is built in the migration's transaction, and writes to its table wait until the step ends. The step waits 5 seconds for each
  # lock and then fails, changing nothing. It refuses a table with more rows than `config :samen_core, :schema_index_row_limit` (one
  # million) and prints the `CREATE INDEX CONCURRENTLY` to run first; the next run finds the index (`Samen.Schema.SuiteMove`).
  # `mix samen.schema.status` prints the same statement for every index that is missing, for an app whose writes must not wait.
  #
  # Every name is written by role: the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, AdoptionError, SuiteMove}
  alias Samen.Suite.Names

  @suites [
    crm: Samen.Scopes.Crm,
    billing: Samen.Scopes.Billing,
    support: Samen.Scopes.Support,
    marketing: Samen.Scopes.Marketing,
    analytics: Samen.Scopes.Analytics,
    automation: Samen.Scopes.Automation
  ]

  # {role, columns, the end of the index name, options}, as in V02
  @indexes [
    crm: [
      # the contacts and the deals of a company
      {:person, ~w(company_id), "company_idx", where: "{person}_company_id IS NOT NULL"},
      {:opportunity, ~w(company_id), "company_idx", where: "{opportunity}_company_id IS NOT NULL"},
      # a stage of the pipeline, and what closes in a month
      {:opportunity, ~w(pipeline_id id), "pipeline_id_idx", []},
      {:opportunity, ~w(org_id close_date), "org_close_date_idx", []},
      # the leads, in the order of their page
      {:person, ~w(org_id display_name id), "leads_idx", where: "jsonb_extract_path_text({person}_custom, 'lifecycle_stage') IN ('lead', 'mql', 'sql')"}
    ],
    billing: [
      # what is open and past due, and what one customer owes
      {:invoice, ~w(org_id status due_date), "org_status_due_date_idx", []},
      {:invoice, ~w(customer_id), "customer_idx", []},
      {:subscription, ~w(customer_id), "customer_idx", []}
    ],
    support: [
      # the conversations of a ticket and the newest messages of a conversation
      {:conversation, ~w(ticket_id), "ticket_idx", []},
      {:message, ~w(conversation_id inserted_at id), "conversation_inserted_at_id_idx", []}
    ],
    # what happened to an email
    marketing: [{:email_event, ~w(send_id), "send_idx", []}],
    # when an organisation was last active
    analytics: [{:product_event, ~w(org_id occurred_at), "org_occurred_at_idx", []}],
    # the runs that may have been lost
    automation: [{:run, ~w(started_at), "running_idx", where: "{run}_state = 'running'"}]
  ]

  @doc "The suites this step adds to, by group."
  @spec adds_to() :: SuiteMove.suites()
  def adds_to, do: @suites

  @doc "The indexes of a group, by role."
  @spec indexes(atom()) :: [SuiteMove.index()]
  def indexes(group), do: @indexes |> Keyword.fetch!(group) |> SuiteMove.index_list()

  @doc "The committed definitions of a group's indexes, by role: table to index to definition."
  @spec shape(atom()) :: %{String.t() => %{String.t() => String.t()}}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(11), Atom.to_string(group))

  # the tables belong to the steps that made them
  @impl true
  def tables, do: []

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: ["adds the indexes the pages and jobs read by: writes to a table wait while its indexes are built"]
    }
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    for {group, suite} <- there(repo, component), found = found(repo, group, suite), Enum.any?(wanted(group, suite), &(not Map.has_key?(found, &1.name))) do
      {group, touched(group, suite)}
    end
  end

  @impl true
  @spec plan(Samen.Schema.Ctx.t(), atom()) :: Adopt.plan()
  def plan(ctx, group) do
    suite = Keyword.fetch!(@suites, group)
    found = found(ctx.repo, group, suite)
    {present, missing} = Enum.split_with(wanted(group, suite), &Map.has_key?(found, &1.name))
    differences = SuiteMove.invalid(ctx, touched(group, suite)) ++ other_definitions(present, found, group, suite) ++ Enum.flat_map(missing, &SuiteMove.blockers(ctx, &1))

    cond do
      differences != [] -> {:refuse, Enum.join(touched(group, suite), ", "), differences}
      missing == [] -> {:adopt, []}
      true -> {:converge, variant(missing), Enum.map(missing, &missing/1), []}
    end
  end

  @impl true
  def up(ctx) do
    plans = for {group, _suite} <- there(ctx.repo, ctx.component), do: plan(ctx, group)

    case for({:refuse, tables, differences} <- plans, do: {tables, differences}) do
      [] -> :ok
      refused -> raise AdoptionError, context: Enum.map_join(refused, ", ", &elem(&1, 0)), differences: Enum.flat_map(refused, &elem(&1, 1))
    end

    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")
    for {:converge, variant, _, _} <- plans, sql <- variant.converge.(ctx), do: Ecto.Migration.execute(sql)
    {:ok, for({:converge, _, missing, _} <- plans, %{table: table, name: name} <- missing, do: "#{table}: built the index #{name}")}
  end

  @impl true
  def down(ctx) do
    for {group, suite} <- there(ctx.repo, ctx.component), index <- wanted(group, suite), do: Ecto.Migration.execute("DROP INDEX IF EXISTS #{index.name}")
    :ok
  end

  # the suites whose tables this database has: a step before this one moves them
  defp there(repo, component) do
    listed = SuiteMove.listed(@suites)
    listed -- SuiteMove.unrecorded(listed, repo, component)
  end

  defp wanted(group, suite), do: for(index <- indexes(group), do: SuiteMove.render_index(index, Names.prefixes(suite)))
  defp touched(group, suite), do: group |> wanted(suite) |> Enum.map(& &1.table) |> Enum.uniq()

  # the indexes on the group's tables, by name
  defp found(repo, group, suite) do
    %{rows: rows} =
      repo.query!("SELECT indexname::text, replace(indexdef, ' ON ' || schemaname || '.', ' ON ') FROM pg_indexes WHERE schemaname = current_schema() AND tablename = ANY($1)", [touched(group, suite)])

    Map.new(rows, &List.to_tuple/1)
  end

  # an index that has the name and is another one
  defp other_definitions([], _found, _group, _suite), do: []

  defp other_definitions(present, found, group, suite) do
    shape = group |> shape() |> SuiteMove.render(Names.prefixes(suite))

    for %{table: table, name: name} <- present, shape[table][name] != found[name],
      do: %{table: table, kind: :index, name: name, expected: shape[table][name], actual: found[name]}
  end

  defp missing(index),
    do: %{table: index.table, kind: :missing_index, name: index.name, expected: SuiteMove.index_sql(index, "CONCURRENTLY IF NOT EXISTS "), actual: :absent}

  defp variant(missing) do
    %{
      name: "without_the_indexes_for_much_data",
      fingerprint: fn differences -> Enum.all?(differences, &(&1.kind == :missing_index)) end,
      converge: fn _ctx -> Enum.map(missing, &SuiteMove.index_sql(&1, "IF NOT EXISTS ")) end
    }
  end
end
