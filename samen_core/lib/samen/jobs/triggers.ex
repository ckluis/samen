defmodule Samen.Jobs.Triggers do
  @moduledoc """
  The clock-driven scans of the resources an app mounts, installed with one call.

  A resource declares its scan next to its data: `trigger :reminder_due do … scheduler_cron("* * * * *")`. The scan runs
  only when its scheduler is in the crontab of the Oban instance. `Samen.Jobs.install_defaults/1` puts it there, for every
  resource of the app's `config :samen_core, :host_domains` whose suite is on (`Samen.Suites.on_domains/0`), so an app that mounts Automation, Outreach
  or the AI domain has working schedules, reminders, escalations, sequences and agent watchdogs with no list of its own.

  An app that already has a scheduler in its own crontab keeps its entry and gets no second one. `plugins: false` installs
  nothing.

  What a scan does with something that is long overdue is `Samen.Jobs.OverdueHold`'s decision.
  """

  alias Samen.Jobs.OverdueHold

  @type scan :: %{resource: module(), trigger: atom(), cron: String.t(), scheduler: module(), where: term()}

  @doc "Every scan with a schedule that the resources of `domains` declare, in a stable order."
  @spec scans([module()]) :: [scan()]
  def scans(domains \\ Samen.Suites.on_domains()) do
    for resource <- resources(domains),
        %{scheduler_cron: cron, scheduler: scheduler} = trigger when is_binary(cron) and not is_nil(scheduler) <-
          AshOban.Info.oban_triggers(resource) do
      %{resource: resource, trigger: trigger.name, cron: cron, scheduler: scheduler, where: trigger.where}
    end
  end

  @doc "The crontab entries of `scans/1`, plus the hourly report on held work when a scan holds any."
  @spec crontab([module()]) :: [{String.t(), module()}]
  def crontab(domains \\ Samen.Suites.on_domains()) do
    scans = scans(domains)
    entries = Enum.map(scans, &{&1.cron, &1.scheduler})

    if Enum.any?(scans, &OverdueHold.due_attribute(&1.resource)),
      do: entries ++ [{"7 * * * *", Samen.Jobs.OverdueReportWorker}],
      else: entries
  end

  @doc """
  Add the entries of `crontab/1` that the options' `Oban.Plugins.Cron` does not list yet. Options without a cron plugin
  (`plugins: false` among them) are returned unchanged.
  """
  @spec install(keyword(), [module()]) :: keyword()
  def install(oban_opts, domains \\ Samen.Suites.on_domains()) when is_list(oban_opts) do
    case oban_opts[:plugins] do
      plugins when is_list(plugins) -> Keyword.put(oban_opts, :plugins, Enum.map(plugins, &extend(&1, domains)))
      _off_or_none -> oban_opts
    end
  end

  defp extend(Oban.Plugins.Cron, domains), do: extend({Oban.Plugins.Cron, []}, domains)

  defp extend({Oban.Plugins.Cron, opts}, domains) do
    present = opts |> Keyword.get(:crontab, []) |> MapSet.new(&elem(&1, 1))
    missing = Enum.reject(crontab(domains), fn {_cron, worker} -> worker in present end)
    {Oban.Plugins.Cron, Keyword.update(opts, :crontab, missing, &(&1 ++ missing))}
  end

  defp extend(plugin, _domains), do: plugin

  defp resources(domains) do
    domains
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(&(AshOban in Spark.extensions(&1)))
    |> Enum.sort()
  end
end
