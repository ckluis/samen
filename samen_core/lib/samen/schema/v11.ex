defmodule Samen.Schema.V11 do
  @moduledoc false
  # The step of the `samen` schema that ends what release 0.9.0 was the last to run (ADR-061, ADR-062): the workflow as a list of actions, and
  # the sequence that sends its own emails.
  #
  # For an app that lists Automation it removes three columns, `{workflow}_actions`, `{workflow}_steps_from_digest` and `{run}_parked_state`,
  # with their catalog rows. For an app that lists Outreach it changes nothing. In both it first looks for work only 0.9.0 can finish
  # (`Samen.Schema.EarlierEngines`), and refuses, changing nothing, while there is some.
  #
  # A suite an app lists later is created by `Samen.Schema.V08` with these columns, or brings its tables with them: the step is then pending
  # again at the same version. For an app that lists either suite there is no way back but a restore.
  @behaviour Samen.Schema.Step

  alias Samen.Schema.{EarlierEngines, OpenWork, SuiteMove}
  alias Samen.Suite.Names

  @suites [automation: Samen.Scopes.Automation, outreach: Samen.Scopes.Outreach]

  @doc "The suites this step looks at, by group."
  @spec suites() :: SuiteMove.suites()
  def suites, do: @suites

  # the tables belong to the steps that made them
  @impl true
  def tables, do: []

  @impl true
  def meta do
    %{
      phase: :contract,
      # in an app without these suites the step does nothing, so there is nothing to bring back
      reversible: not needed?(),
      notes: ["removes the columns only 0.9.0 reads", "refuses while the database holds work only 0.9.0 can finish"]
    }
  end

  @impl true
  def needed?, do: @suites |> SuiteMove.listed() |> Enum.any?()

  @impl true
  def pending_groups(repo, component) do
    ctx = %{repo: repo, component: component}
    for {group, suite} <- there(ctx), plan(ctx, group) != {:contract, []}, do: {group, touched(group, suite)}
  end

  @impl true
  def plan(ctx, group) do
    prefixes = Names.prefixes(@suites[group])

    case EarlierEngines.work(ctx.repo, group, prefixes) do
      [] -> {:contract, for({table, column} <- removed(ctx.repo, group, prefixes), do: "removes #{table}.#{column}")}
      open -> {:open_work, open}
    end
  end

  @impl true
  def up(ctx) do
    groups = there(ctx)

    case for({group, _suite} <- groups, {:open_work, open} <- [plan(ctx, group)], line <- open, do: line) do
      [] -> :ok
      open -> raise OpenWork, work: open
    end

    Ecto.Migration.execute("SET LOCAL lock_timeout = '5s'")
    if groups[:automation], do: for(sql <- EarlierEngines.drop_sql(Names.prefixes(groups[:automation])), do: Ecto.Migration.execute(sql))
    :ok
  end

  @impl true
  def down(_ctx), do: :ok

  # the suites whose tables this database has: a step before this one moves them
  defp there(ctx) do
    listed = SuiteMove.listed(@suites)
    listed -- SuiteMove.unrecorded(listed, ctx.repo, ctx.component)
  end

  defp removed(repo, :automation, prefixes), do: EarlierEngines.present(repo, prefixes)
  defp removed(_repo, :outreach, _prefixes), do: []

  defp touched(:automation, suite), do: suite |> Names.prefixes() |> EarlierEngines.columns() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
  defp touched(:outreach, suite), do: for(role <- [:enrollment, :sequence], do: Samen.Catalog.table_name(Names.resource_module(suite, role)))
end
