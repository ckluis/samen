defmodule Samen.Schema.V15 do
  @moduledoc false
  # The step of the `samen` schema for what a person and an operator do with an account:
  #
  #   * in the suite Identity two nullable columns: the address a person asked to sign in with (`new_email` on the user, vault-routed) and since
  #     when an organisation is suspended (`suspended_at`), on tables another step made or took over;
  #   * in the suite Billing the items of a subscription (`subscription_items`) and a table for the invoices that could not be collected;
  #   * in the suite Support two tables more (`added:` of `Samen.Suite`): what the operator organisation writes down about an account, and what
  #     people of an organisation say about the app. The tables of the suite are step 5's, which made or took them over before this one; no app
  #     has the new ones.
  #
  # An app that lists neither does not need the step, and a suite an app lists later gets its part from a new delegate migration of the same version.
  #
  # A column that is there already is taken when it has the type and may be empty, and refused otherwise. The way back drops only what this step
  # made: an open change of an address ends, a suspended organisation is no longer suspended, and the tables go; it refuses while
  # one of them holds a row.
  #
  # Adding a column rewrites no table. The step waits 5 seconds for each lock and then fails, changing nothing.
  #
  # Every name is written by role: the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, AdoptionError, Ctx, Introspect, Rollback, SuiteMove, Version}
  alias Samen.Suite.Names

  @identity [identity: Samen.Scopes.Identity]
  @support [support: Samen.Scopes.Support]
  @billing [billing: Samen.Scopes.Billing]

  # group (as the database records it): its suite, role, attribute, column by role, and type (as the database says it, as SQL)
  @columns [
    new_address_of_person: {Samen.Scopes.Identity, :user, :new_email, "{user}_new_email", {"text", "TEXT"}},
    suspension_of_organization: {Samen.Scopes.Identity, :org, :suspended_at, "{org}_suspended_at", {"timestamp without time zone", "TIMESTAMP(0)"}},
    items_of_subscription: {Samen.Scopes.Billing, :subscription, :subscription_items, "{subscription}_subscription_items", {"jsonb", "JSONB"}}
  ]
  @column_groups Keyword.keys(@columns)

  # group: the suite and the role it gets
  @added [account_note_of_operator: {Samen.Scopes.Support, :account_note}, feedback_to_operator: {Samen.Scopes.Support, :feedback}, dunning_case_of_provider: {Samen.Scopes.Billing, :dunning_case}]
  @added_groups Keyword.keys(@added)

  @tables [
    account_note_of_operator: [
      """
      CREATE TABLE {account_note}_account_note (
        {account_note}_account_org_id UUID NOT NULL,
        {account_note}_author_id      UUID NOT NULL,
        pii_{account_note}_body       TEXT,
        {account_note}_id             UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {account_note}_org_id         UUID NOT NULL,
        {account_note}_inserted_at    TIMESTAMP(0) NOT NULL,
        {account_note}_updated_at     TIMESTAMP(0) NOT NULL
      )
      """
    ],
    feedback_to_operator: [
      """
      CREATE TABLE {feedback}_feedback (
        {feedback}_author_id   UUID NOT NULL,
        {feedback}_source      TEXT NOT NULL,
        {feedback}_kind        TEXT NOT NULL,
        {feedback}_surface     TEXT,
        {feedback}_status      TEXT NOT NULL DEFAULT 'new',
        pii_{feedback}_body    TEXT,
        {feedback}_id          UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {feedback}_org_id      UUID NOT NULL,
        {feedback}_inserted_at TIMESTAMP(0) NOT NULL,
        {feedback}_updated_at  TIMESTAMP(0) NOT NULL
      )
      """
    ],
    dunning_case_of_provider: [
      """
      CREATE TABLE {dunning_case}_dunning_case (
        {dunning_case}_provider_invoice_ref      TEXT NOT NULL,
        {dunning_case}_provider_subscription_ref TEXT,
        {dunning_case}_status                    TEXT NOT NULL DEFAULT 'open',
        {dunning_case}_attempt_count             BIGINT,
        {dunning_case}_next_payment_attempt      TIMESTAMP(0),
        {dunning_case}_grace_until               TIMESTAMP(0),
        {dunning_case}_last_event_ref            TEXT,
        {dunning_case}_last_event_at             TIMESTAMP,
        {dunning_case}_id                        UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
        {dunning_case}_org_id                    UUID NOT NULL,
        {dunning_case}_inserted_at               TIMESTAMP(0) NOT NULL,
        {dunning_case}_updated_at                TIMESTAMP(0) NOT NULL
      )
      """
    ]
  ]

  @indexes [
    account_note_of_operator: [
      {:account_note, ~w(org_id id), "org_id_idx", []},
      {:account_note, ~w(org_id account_org_id inserted_at id), "account_idx", []}
    ],
    feedback_to_operator: [
      {:feedback, ~w(org_id inserted_at id), "org_inserted_at_id_idx", []},
      {:feedback, ~w(org_id author_id inserted_at id), "author_idx", []},
      {:feedback, ~w(status inserted_at id), "status_idx", []}
    ],
    dunning_case_of_provider: [
      {:dunning_case, ~w(org_id id), "org_id_idx", []},
      {:dunning_case, ~w(org_id provider_invoice_ref), "unique_invoice_index", [unique: true]}
    ]
  ]

  @doc "The `CREATE TABLE` statements of a group, by role."
  @spec create_sql(atom()) :: [String.t()]
  def create_sql(group), do: Keyword.fetch!(@tables, group)

  @doc "The indexes of a group, by role."
  @spec indexes(atom()) :: [SuiteMove.index()]
  def indexes(group), do: @indexes |> Keyword.fetch!(group) |> SuiteMove.index_list()

  @doc "The committed shape of a group's tables, by role."
  @spec shape(atom()) :: %{String.t() => map()}
  def shape(group), do: Map.fetch!(Samen.Schema.Snapshot.load!(15), Atom.to_string(group))

  # the columns belong to the steps that made their tables
  @impl true
  def tables, do: for({_group, {suite, _role} = added} <- @added, SuiteMove.listed([{:suite, suite}]) != [], do: added_table(added))

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: [
        "adds the address a person asked to change to, the suspension of an organization and the items of a subscription; the way back drops them",
        "makes the tables of Support for the notes about an account and for feedback, and the one of Billing for invoices that could not be collected, in an app that lists the suite; the way back drops them, and refuses while one holds a row"
      ]
    }
  end

  @impl true
  def needed?, do: SuiteMove.listed(@identity ++ @support ++ @billing) != []

  @impl true
  def pending_groups(repo, component) do
    recorded = Version.groups(repo, component)
    open = fn groups, suite -> if moved?(suite, repo, component), do: Enum.reject(groups, fn {group, _} -> Map.has_key?(recorded, Atom.to_string(group)) end), else: [] end

    for({group, column} <- @columns, open.([{group, column}], [{:suite, elem(column, 0)}]) != [], do: {group, [table(column)]}) ++
      for {group, {suite, _role} = added} <- @added, open.([{group, added}], [{:suite, suite}]) != [], do: {group, [added_table(added)]}
  end

  # the tables of a suite are there once the step before this one moved them
  defp moved?(suite, repo, component), do: SuiteMove.listed(suite) != [] and SuiteMove.unrecorded(suite, repo, component) == []

  @impl true
  @spec plan(Ctx.t(), atom()) :: Adopt.plan()
  def plan(ctx, group) when group in @column_groups do
    {_suite, _role, _attribute, _name, {type, _sql}} = column = @columns[group]
    {table, name} = {table(column), name(column)}
    difference = &%{table: table, kind: :column, name: name, expected: %{"type" => type, "null" => true}, actual: &1}

    case Introspect.table(ctx.repo, table)["columns"][name] do
      nil -> {:converge, %{name: "without_the_column", fingerprint: &is_list/1, converge: fn _ctx -> [add_sql(column)] end}, [difference.(:absent)], []}
      %{"type" => ^type, "null" => true} -> {:adopt, []}
      other -> {:refuse, table, [difference.(other)]}
    end
  end

  def plan(ctx, group) when group in @added_groups, do: Adopt.plan(with_shape(ctx, group), [added_table(@added[group])], [])

  @impl true
  def up(%Ctx{} = ctx) do
    plans = for {group, _tables} <- pending_groups(ctx.repo, ctx.component), do: {group, plan(ctx, group)}

    case for({_group, {:refuse, table, differences}} <- plans, do: {table, differences}) do
      [] -> :ok
      refused -> raise AdoptionError, context: Enum.map_join(refused, ", ", &elem(&1, 0)), differences: Enum.flat_map(refused, &elem(&1, 1))
    end

    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")

    for {group, plan} <- plans, group in @column_groups do
      {suite, role, attribute, _name, _type} = @columns[group]
      for sql <- sql(plan, ctx), do: Ecto.Migration.execute(sql)
      Samen.Migration.__catalog_sync__(ctx.caller, Names.resource_module(suite, role), only: [attribute])
    end

    columns = for {group, plan} <- plans, group in @column_groups, do: {group, origin(plan)}
    made = for {group, plan} <- plans, group in @added_groups, do: {group, make(ctx, group, plan)}
    origins = for {group, origin} <- columns ++ Enum.map(made, fn {group, {origin, _}} -> {group, origin} end), into: %{}, do: {Atom.to_string(group), to_string(origin)}

    if origins != %{}, do: Ecto.Migration.execute(Version.record_groups_sql(ctx.component, origins, to_string(Application.spec(:samen_core, :vsn))))
    for {suite, roles} <- by_suite(Keyword.keys(made)), sql <- Names.record_added_sql(ctx.component, suite, roles), do: Ecto.Migration.execute(sql)
    {:ok, Enum.flat_map(made, fn {_group, {_origin, notes}} -> notes end)}
  end

  defp by_suite(groups), do: Enum.group_by(groups, &elem(@added[&1], 0), &elem(@added[&1], 1))

  defp make(ctx, group, plan) do
    Adopt.apply_plan(with_shape(ctx, group), [added_table(@added[group])], plan, fn ->
      prefixes = Names.prefixes(elem(@added[group], 0))
      for sql <- create_sql(group), do: Ecto.Migration.execute(SuiteMove.render(sql, prefixes))
      for index <- indexes(group), do: Ecto.Migration.execute(index |> SuiteMove.render_index(prefixes) |> SuiteMove.index_sql(""))
      Samen.Migration.__catalog_sync__(ctx.caller, [added_module(@added[group])], [])
    end)
  end

  defp with_shape(ctx, group) do
    %{ctx | snapshot: group |> shape() |> SuiteMove.render(Names.prefixes(elem(@added[group], 0))), extras: Application.get_env(:samen_core, :schema_extras, %{})}
  end

  @impl true
  def down(%Ctx{} = ctx) do
    recorded = for {group, added} <- @added, ctx.groups[Atom.to_string(group)] != nil, do: {group, added}

    # first, since it refuses before anything is changed
    for {group, [table]} <- Rollback.created!(ctx, for({group, added} <- recorded, do: {group, [added_table(added)]})) do
      Samen.Migration.__catalog_sync_down__([added_module(@added[group])], [])
      Ecto.Migration.execute("DROP TABLE #{table}")
    end

    for {group, {suite, role, attribute, _name, _type} = column} <- @columns, ctx.groups[Atom.to_string(group)] == "created", MapSet.member?(ctx.existing, table(column)) do
      Samen.Migration.__catalog_sync_down__(Names.resource_module(suite, role), only: [attribute])
      Ecto.Migration.execute("ALTER TABLE #{table(column)} DROP COLUMN #{name(column)}")
    end

    for {suite, roles} <- by_suite(Keyword.keys(recorded)), sql <- Names.forget_added_sql(ctx.component, suite, roles), do: Ecto.Migration.execute(sql)
    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, Enum.map(@column_groups ++ @added_groups, &Atom.to_string/1)))
    :ok
  end

  defp sql({:converge, variant, _differences, _notes}, ctx), do: variant.converge.(ctx)
  defp sql({:adopt, _notes}, _ctx), do: []

  defp origin({:converge, _, _, _}), do: "created"
  defp origin({:adopt, _}), do: "adopted"

  defp add_sql({_suite, _role, _attribute, _name, {_type, sql}} = column), do: "ALTER TABLE #{table(column)} ADD COLUMN #{name(column)} #{sql}"
  defp added_module({suite, role}), do: Names.resource_module(suite, role)
  defp added_table(added), do: added |> added_module() |> Samen.Catalog.table_name()
  defp table({suite, role, _attribute, _name, _type}), do: suite |> Names.resource_module(role) |> Samen.Catalog.table_name()
  defp name({suite, _role, _attribute, name, _type}), do: SuiteMove.render(name, Names.prefixes(suite))
end
