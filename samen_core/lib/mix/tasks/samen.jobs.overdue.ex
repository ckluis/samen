defmodule Mix.Tasks.Samen.Jobs.Overdue do
  @shortdoc "Shows what the clock-driven scans will run and what they hold as overdue; releases or drops held rows."

  @moduledoc """
  `mix samen.jobs.overdue` prints, for every scan of the app's mounted resources, how many rows are due and will run at the
  next scan, and how many are held because they are more than a day late (`Samen.Jobs.OverdueHold`). It then lists held rows.
  Without `--release` or `--drop` it changes nothing, and it starts no job, so it can run before the scans ever have.

      mix samen.jobs.overdue
      mix samen.jobs.overdue --limit 500

  Answer held rows by id, or all held rows of one resource:

      mix samen.jobs.overdue --resource MyApp.Automation.Reminder --release --id 0b5e… --id 77aa…
      mix samen.jobs.overdue --resource MyApp.Automation.Reminder --drop --all

  A released row is due now and runs at the next scan. A dropped one ends without doing anything: a schedule skips to its
  next time, a reminder or escalation is cancelled, an enrolment stops, an agent run is cancelled.

  Ids, organisation ids and times are printed; no names and no contents. On a release without Mix, call
  `Samen.Jobs.Overdue.report/0`, `held/2`, `release/2` and `drop/2` in the running app.
  """
  use Mix.Task

  alias Mix.Tasks.Samen.Schema.Status
  alias Samen.Jobs.{Overdue, OverdueHold, Triggers}

  @switches [repo: :string, resource: :string, id: [:string, :keep], all: :boolean, release: :boolean, drop: :boolean, limit: :integer]

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: @switches)
    if rest != [], do: Mix.raise("unexpected argument(s) #{inspect(rest)}")
    request = request(opts)

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    opts |> Status.resolve_repo() |> Status.start_repo!()

    case request do
      :show -> Enum.each(show(Triggers.scans(), Keyword.get(opts, :limit, 100)), fn line -> Mix.shell().info(line) end)
      {action, name, ids} -> answer(action, resource!(name), ids)
    end
  end

  # What the options ask for. An answer names the resource and which rows; anything less is refused before a write.
  @doc false
  @spec request(keyword()) :: :show | {:release | :drop, String.t(), [String.t()] | :all}
  def request(opts) do
    ids = Keyword.get_values(opts, :id)

    case {opts[:release] || false, opts[:drop] || false, opts[:resource], ids, opts[:all] || false} do
      {false, false, nil, [], false} -> :show
      {true, false, name, [_ | _], false} when is_binary(name) -> {:release, name, ids}
      {true, false, name, [], true} when is_binary(name) -> {:release, name, :all}
      {false, true, name, [_ | _], false} when is_binary(name) -> {:drop, name, ids}
      {false, true, name, [], true} when is_binary(name) -> {:drop, name, :all}
      _ -> Mix.raise("pass --release or --drop, with --resource and either --id (repeatable) or --all")
    end
  end

  @doc false
  @spec show([Triggers.scan()], pos_integer()) :: [String.t()]
  def show([], _limit), do: ["no mounted resource declares a scan"]

  def show(scans, limit) do
    resources = scans |> Enum.map(& &1.resource) |> Enum.uniq() |> Enum.filter(&OverdueHold.due_attribute/1)

    counts = for r <- Overdue.report(scans), do: "#{inspect(r.resource)} #{r.trigger}: #{r.due} due, #{r.held} held"

    held =
      for resource <- resources, row <- Overdue.held(resource, limit) do
        "held #{inspect(resource)} #{row.id} org #{row.org_id} due #{DateTime.to_iso8601(row.due_at)}"
      end

    counts ++ held
  end

  defp answer(action, resource, ids) do
    case apply(Overdue, action, [resource, ids]) do
      {:ok, count} -> Mix.shell().info("#{action}: #{count} row(s)")
      {:error, {count, refused}} -> Mix.raise("#{action}: #{count} row(s); not held or not changed: #{Enum.join(refused, ", ")}")
    end
  end

  defp resource!(name) do
    known = for scan <- Triggers.scans(), OverdueHold.due_attribute(scan.resource), uniq: true, do: scan.resource

    Enum.find(known, &(inspect(&1) == name)) ||
      Mix.raise("#{name} holds nothing; the resources that do: #{Enum.map_join(known, ", ", &inspect/1)}")
  end
end
