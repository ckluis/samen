defmodule Samen.Jobs.TriggersTest do
  @moduledoc """
  `Samen.Jobs.install_defaults/1` installs what the clock drives: the scans of the resources an app mounts, once each, and
  the recovery of jobs whose node died (`Samen.Jobs.Triggers`).
  """
  use ExUnit.Case, async: true

  alias Samen.AI.Agent.Run
  alias Samen.Jobs
  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{AutomationFixture, OutreachFixture}

  @domains [AutomationFixture, Samen.AI.Domain, OutreachFixture]
  @schedulers [
    AutomationFixture.Workflow.ScheduleScanScheduler,
    AutomationFixture.Reminder.ReminderDueScheduler,
    AutomationFixture.Escalation.EscalationDueScheduler,
    OutreachFixture.Enrollment.SequenceStepDueScheduler,
    Run.AgentTurnDueScheduler,
    Run.AgentProposalExpiryScheduler
  ]

  defp crontab(opts) do
    for {Oban.Plugins.Cron, cron} <- opts[:plugins], entry <- cron[:crontab] || [], do: entry
  end

  defp workers(opts), do: opts |> crontab() |> Enum.map(&elem(&1, 1))

  test "every scan a mounted resource declares is installed, each minute; an app that mounts none gets none" do
    opts = Triggers.install([plugins: [{Oban.Plugins.Cron, crontab: Jobs.default_crontab()}]], @domains)

    for scheduler <- @schedulers, do: assert({"* * * * *", scheduler} in crontab(opts))
    assert Enum.all?(Jobs.default_crontab(), &(&1 in crontab(opts)))
    assert Samen.Jobs.OverdueReportWorker in workers(opts)

    bare = Triggers.install([plugins: [{Oban.Plugins.Cron, crontab: Jobs.default_crontab()}]], [])
    assert crontab(bare) == Jobs.default_crontab()
  end

  test "an app that schedules a scan itself keeps its own entry and gets no second one; the scans it does not list are added" do
    [mine | rest] = @schedulers
    host = [plugins: [{Oban.Plugins.Cron, crontab: [{"*/5 * * * *", mine}, {"0 0 * * *", mine, queue: :default}]}]]
    opts = Triggers.install(host, @domains)

    assert Enum.count(workers(opts), &(&1 == mine)) == 2
    assert {"*/5 * * * *", mine} in crontab(opts)
    for scheduler <- rest, do: assert(Enum.count(workers(opts), &(&1 == scheduler)) == 1)

    assert Triggers.install(opts, @domains) == opts
  end

  test "`plugins: false` and options without a cron plugin are unchanged; a cron plugin named without options is filled" do
    for opts <- [[plugins: false], [plugins: [Oban.Plugins.Pruner]], [repo: SamenCore.TestRepo]] do
      assert Triggers.install(opts, @domains) == opts
    end

    assert hd(@schedulers) in workers(Triggers.install([plugins: [Oban.Plugins.Cron]], @domains))
  end

  test "install_defaults/1 installs the scans of the app's registered domains" do
    registered = Triggers.crontab()
    installed = crontab(Jobs.install_defaults(repo: SamenCore.TestRepo, plugins: []))
    assert installed == Jobs.default_crontab() ++ registered

    previous = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, @domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, previous) end)

    opts = Jobs.install_defaults(repo: SamenCore.TestRepo, plugins: [])
    for scheduler <- @schedulers, do: assert(scheduler in workers(opts))
    # What an application hands to Oban is a configuration Oban accepts.
    assert %Oban.Config{} = Oban.Config.new(opts)
  end

  test "install_defaults/1 installs the recovery of jobs whose node died, once, and not with `plugins: false`" do
    lifelines = fn opts -> for {Oban.Plugins.Lifeline, o} <- Jobs.install_defaults(opts)[:plugins], do: o end

    assert lifelines.(repo: SamenCore.TestRepo) == [[rescue_after: :timer.hours(1)]]
    assert lifelines.(plugins: [{Oban.Plugins.Lifeline, rescue_after: 5}]) == [[rescue_after: 5]]
    assert Jobs.install_default_recovery(plugins: [Oban.Plugins.Lifeline]) == [plugins: [Oban.Plugins.Lifeline]]
    assert Jobs.install_defaults(plugins: false)[:plugins] == false
  end

  test "the application a new app is generated with starts Oban with everything install_defaults/1 installs" do
    for template <- ["application_ex.eex", "application_ex_web.eex"] do
      source = File.read!(Path.expand("../priv/templates/#{template}", __DIR__))
      assert source =~ "{Oban, Samen.Jobs.install_defaults(Application.fetch_env!(:samen_core, Oban))}", template
    end
  end
end
