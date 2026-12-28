defmodule Samen.Schema.V12 do
  @moduledoc false
  # The step of the `samen` schema that gives a person and an organisation a language: the nullable column `language` on the user and
  # the organisation of the suite Identity, on tables another step made or took over. An app that does not list the suite does not need it.
  #
  # A column that is there already is taken when it is a text that may be empty, and refused otherwise. The way back drops only a column this
  # step made; the languages people chose go with it.
  #
  # Adding the column rewrites no table. The step waits 5 seconds for each lock and then fails, changing nothing.
  #
  # Every name is written by role: the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, AdoptionError, Ctx, Introspect, SuiteMove, Version}
  alias Samen.Suite.Names

  @identity Samen.Scopes.Identity
  @suites [identity: @identity]
  # group (as the database records it) and role
  @groups [language_of_organization: :org, language_of_person: :user]

  # the tables belong to the step that made them
  @impl true
  def tables, do: []

  @impl true
  def meta, do: %{phase: :expand, reversible: true, notes: ["adds the language of a person and of an organization; the way back drops the languages that were chosen"]}

  @impl true
  def needed?, do: SuiteMove.listed(@suites) != []

  @impl true
  def pending_groups(repo, component) do
    recorded = Version.groups(repo, component)
    # the suite's tables are there once the step before this one moved them
    if needed?() and SuiteMove.unrecorded(@suites, repo, component) == [],
      do: for({group, role} <- @groups, not Map.has_key?(recorded, Atom.to_string(group)), do: {group, [table(role)]}),
      else: []
  end

  @impl true
  @spec plan(Ctx.t(), atom()) :: Adopt.plan()
  def plan(ctx, group) do
    role = Keyword.fetch!(@groups, group)
    {table, column} = {table(role), column(role)}
    difference = &%{table: table, kind: :column, name: column, expected: %{"type" => "text", "null" => true}, actual: &1}

    case Introspect.table(ctx.repo, table)["columns"][column] do
      nil -> {:converge, %{name: "without_the_language", fingerprint: &is_list/1, converge: fn _ctx -> [add_sql(role)] end}, [difference.(:absent)], []}
      %{"type" => "text", "null" => true} -> {:adopt, []}
      other -> {:refuse, table, [difference.(other)]}
    end
  end

  @impl true
  def up(%Ctx{} = ctx) do
    plans = for {group, _tables} <- pending_groups(ctx.repo, ctx.component), do: {group, plan(ctx, group)}

    case for({_group, {:refuse, table, differences}} <- plans, do: {table, differences}) do
      [] -> :ok
      refused -> raise AdoptionError, context: Enum.map_join(refused, ", ", &elem(&1, 0)), differences: Enum.flat_map(refused, &elem(&1, 1))
    end

    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")

    for {group, plan} <- plans do
      for sql <- sql(plan, ctx), do: Ecto.Migration.execute(sql)
      Samen.Migration.__catalog_sync__(ctx.caller, resource(@groups[group]), only: [:language])
    end

    made = for {group, plan} <- plans, into: %{}, do: {Atom.to_string(group), origin(plan)}
    if made != %{}, do: Ecto.Migration.execute(Version.record_groups_sql(ctx.component, made, to_string(Application.spec(:samen_core, :vsn))))
    :ok
  end

  @impl true
  def down(%Ctx{} = ctx) do
    for {group, role} <- @groups, ctx.groups[Atom.to_string(group)] == "created", MapSet.member?(ctx.existing, table(role)) do
      Samen.Migration.__catalog_sync_down__(resource(role), only: [:language])
      Ecto.Migration.execute("ALTER TABLE #{table(role)} DROP COLUMN #{column(role)}")
    end

    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, for({group, _role} <- @groups, do: Atom.to_string(group))))
    :ok
  end

  defp sql({:converge, variant, _differences, _notes}, ctx), do: variant.converge.(ctx)
  defp sql({:adopt, _notes}, _ctx), do: []

  defp origin({:converge, _, _, _}), do: "created"
  defp origin({:adopt, _}), do: "adopted"

  defp add_sql(role), do: "ALTER TABLE #{table(role)} ADD COLUMN #{column(role)} TEXT"
  defp resource(role), do: Names.resource_module(@identity, role)
  defp table(role), do: role |> resource() |> Samen.Catalog.table_name()
  defp column(role), do: Names.prefixes(@identity)[role] <> "_language"
end
