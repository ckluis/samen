defmodule Samen.Schema.V14 do
  @moduledoc false
  # The step of the `samen` schema that stores a time zone: the nullable column `time_zone` on the user and the organisation of the suite
  # Identity, and `schedule_time_zone` on the workflow of the suite Automation, on tables another step made or took over. An app that lists
  # neither suite does not need it, and a suite an app lists later gets its columns from a new delegate migration of the same version.
  #
  # No workflow gets a zone from the step: an empty one is UTC, so every schedule keeps its times.
  #
  # A column that is there already is taken when it is a text that may be empty, and refused otherwise. The way back drops only a column this
  # step made; the zones people chose go with it.
  #
  # Adding a column rewrites no table. The step waits 5 seconds for each lock and then fails, changing nothing.
  #
  # Every name is written by role: the app's abbrevs come from its map. The step is frozen once it is released.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{Adopt, AdoptionError, Ctx, Introspect, SuiteMove, Version}
  alias Samen.Suite.Names

  @suites [identity: Samen.Scopes.Identity, automation: Samen.Scopes.Automation]
  # group (as the database records it), and its suite, role and attribute
  @groups [
    time_zone_of_organization: {:identity, :org, :time_zone},
    time_zone_of_person: {:identity, :user, :time_zone},
    time_zone_of_schedule: {:automation, :workflow, :schedule_time_zone}
  ]

  # the tables belong to the steps that made them
  @impl true
  def tables, do: []

  @impl true
  def meta do
    %{
      phase: :expand,
      reversible: true,
      notes: ["adds the time zone of a person, an organization and a workflow's schedule; a workflow without one stays in UTC; the way back drops the zones that were chosen"]
    }
  end

  @impl true
  def needed?, do: SuiteMove.listed(@suites) != []

  @impl true
  def pending_groups(repo, component) do
    recorded = Version.groups(repo, component)
    listed = SuiteMove.listed(@suites)
    # a suite's tables are there once the step before this one moved them
    ready = Keyword.keys(listed -- SuiteMove.unrecorded(listed, repo, component))
    for {group, {suite, _role, _attribute} = place} <- @groups, suite in ready, not Map.has_key?(recorded, Atom.to_string(group)), do: {group, [table(place)]}
  end

  @impl true
  @spec plan(Ctx.t(), atom()) :: Adopt.plan()
  def plan(ctx, group) do
    place = Keyword.fetch!(@groups, group)
    {table, column} = {table(place), column(place)}
    difference = &%{table: table, kind: :column, name: column, expected: %{"type" => "text", "null" => true}, actual: &1}

    case Introspect.table(ctx.repo, table)["columns"][column] do
      nil -> {:converge, %{name: "without_the_time_zone", fingerprint: &is_list/1, converge: fn _ctx -> [add_sql(place)] end}, [difference.(:absent)], []}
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
      {_suite, _role, attribute} = place = @groups[group]
      for sql <- sql(plan, ctx), do: Ecto.Migration.execute(sql)
      Samen.Migration.__catalog_sync__(ctx.caller, resource(place), only: [attribute])
    end

    made = for {group, plan} <- plans, into: %{}, do: {Atom.to_string(group), origin(plan)}
    if made != %{}, do: Ecto.Migration.execute(Version.record_groups_sql(ctx.component, made, to_string(Application.spec(:samen_core, :vsn))))
    :ok
  end

  @impl true
  def down(%Ctx{} = ctx) do
    for {group, {_suite, _role, attribute} = place} <- @groups, ctx.groups[Atom.to_string(group)] == "created", MapSet.member?(ctx.existing, table(place)) do
      Samen.Migration.__catalog_sync_down__(resource(place), only: [attribute])
      Ecto.Migration.execute("ALTER TABLE #{table(place)} DROP COLUMN #{column(place)}")
    end

    Ecto.Migration.execute(Version.forget_groups_sql(ctx.component, for({group, _place} <- @groups, do: Atom.to_string(group))))
    :ok
  end

  defp sql({:converge, variant, _differences, _notes}, ctx), do: variant.converge.(ctx)
  defp sql({:adopt, _notes}, _ctx), do: []

  defp origin({:converge, _, _, _}), do: "created"
  defp origin({:adopt, _}), do: "adopted"

  defp add_sql(place), do: "ALTER TABLE #{table(place)} ADD COLUMN #{column(place)} TEXT"
  defp resource({suite, role, _attribute}), do: Names.resource_module(@suites[suite], role)
  defp table(place), do: place |> resource() |> Samen.Catalog.table_name()
  defp column({suite, role, attribute}), do: Names.prefixes(@suites[suite])[role] <> "_" <> Atom.to_string(attribute)
end
