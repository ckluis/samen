defmodule Samen.Suites.PlanTest do
  @moduledoc "`mix samen.suites`: what the app has, and what would stop if a suite were switched off (`Samen.Suites.Plan`). It changes nothing."
  use ExUnit.Case, async: false

  import SamenCore.Support.SuiteSwitch, only: [off!: 1]

  alias Mix.Tasks.Samen.Suites, as: Task
  alias Samen.Scopes
  alias Samen.Suites.Plan
  alias SamenCore.Support.{AutomationFixture, OutreachFixture}
  alias SamenCore.TestRepo, as: Repo

  # Billing's tables are not in this database: only what is read from the modules is asked of it
  setup do
    Samen.TestSandbox.shared!(Repo)
    before = Application.fetch_env!(:samen_core, :host_domains)
    on_exit(fn -> Application.put_env(:samen_core, :host_domains, before) end)
    Application.put_env(:samen_core, :host_domains, [Scopes.Billing, Scopes.Identity, OutreachFixture, AutomationFixture])
  end

  defp job!(worker, state), do: Repo.insert!(%Oban.Job{worker: worker, queue: "default", args: %{}, state: state, max_attempts: 1})

  test "names the scans with the rows that are due, the jobs that wait and the API types; nothing is changed" do
    Application.put_env(:samen_core, :host_domains, [OutreachFixture, AutomationFixture])
    org = Ash.UUID.generate()

    AutomationFixture.Reminder
    |> Ash.Changeset.for_create(:schedule, %{org_id: org, recipient_id: org, subject_ref: "samen:x:1", remind_at: DateTime.add(DateTime.utc_now(), -60, :second), note: "n"}, authorize?: false)
    |> Ash.create!(authorize?: false)

    for state <- ~w(available scheduled completed cancelled), do: job!("Samen.Automation.StepWorker", state)
    job!("Samen.Notifications.EmailDispatchWorker", "available")
    [%{worker: scan} | _] = AshOban.Info.oban_triggers(AutomationFixture.Reminder)
    job!(Oban.Worker.to_string(scan), "retryable")
    before = Repo.aggregate(Oban.Job, :count)

    plan = Plan.off(:automation, Repo)
    assert plan.jobs == %{"Samen.Automation.StepWorker" => 2, Oban.Worker.to_string(scan) => 1}
    assert %{due: 1, held: 0} = Enum.find(plan.scans, &(&1.resource == AutomationFixture.Reminder))
    assert Enum.count(plan.resources) == length(Ash.Domain.Info.resources(AutomationFixture))
    lines = Plan.lines(plan)
    assert Enum.any?(lines, &(&1 =~ "off: [:automation]"))
    assert Enum.any?(lines, &(&1 =~ "waiting jobs that will do nothing: 2 of Samen.Automation.StepWorker"))
    assert Enum.any?(lines, &(&1 =~ ~r/no longer scanned: .*Reminder .*, 1 due now, 0 held/))

    assert Samen.Suites.off() == []
    assert Repo.aggregate(Oban.Job, :count) == before
  end

  test "names what has to go with it, and the operator's side; a suite the app has not is said to be none of it" do
    Application.put_env(:samen_core, :host_domains, [Scopes.Billing, OutreachFixture])
    crm = Plan.off(:crm, Repo)
    assert crm.with == [:outreach]
    assert [_] = Plan.lines(crm)
    assert hd(Plan.lines(crm)) =~ ":crm: this app does not list it"
    assert Enum.any?(Plan.lines(%{crm | present: true, on: true}), &(&1 =~ "off with it, because they need it: :outreach"))

    # feedback to whoever runs the app stays on, so it is not among what is refused
    Application.put_env(:samen_core, :host_domains, [Scopes.Billing, Scopes.Support])
    assert Ash.Domain.Info.resources(Scopes.Support) -- Plan.off(:support, Repo).resources == [Scopes.Support.Feedback]

    billing = Plan.off(:billing, Repo)
    assert billing.operator_goes_on
    assert length(billing.resources) == 11
    assert Enum.any?(Plan.lines(billing), &(&1 == "refused to everybody else: 11 resources"))
    assert "its pages answer 404 and leave the menus" in Plan.lines(billing)
    refute Enum.any?(Plan.lines(billing), &(&1 =~ "API types"))
    assert "API types refused: invoice, plan" in Plan.lines(%{billing | api_types: ["invoice", "plan"]})
    assert Enum.any?(Plan.lines(billing), &(&1 =~ "operator organisation goes on"))
    refute Enum.any?(Plan.lines(billing), &(&1 =~ "workflows and agents" or &1 =~ "held, also after"))
    Application.put_env(:samen_core, :host_domains, [Scopes.Billing, SamenCore.Support.AutomationFixture])
    automation = Plan.lines(Plan.off(:automation, Repo))
    assert "no longer offered to workflows and agents: enqueue_reminder, escalate" in automation
    assert Enum.any?(automation, &(&1 =~ "runs that are under way are held" and &1 =~ "nobody is told"))
    off!([:billing])
    assert hd(Plan.lines(Plan.off(:billing, Repo))) =~ ":billing is off already"
    assert_raise ArgumentError, ~r/no suite :identity can be off/, fn -> Plan.off(:identity, Repo) end
  end

  test "the command: every suite in one line, and what it accepts" do
    off!([:billing])
    lines = Task.show()
    assert length(lines) == 20
    assert Enum.any?(lines, &(&1 =~ ~r/^billing +off$/))
    assert Enum.any?(lines, &(&1 =~ ~r/^identity +always on$/))
    assert for(line <- lines, line =~ ~r/, experimental$/, do: line |> String.split() |> hd()) == ~w(docs locations sales_ops)
    assert Enum.any?(lines, &(&1 =~ ~r/^outreach +on, needs crm$/))
    Application.put_env(:samen_core, :host_domains, [SamenCore.Support.CrmScopeFixture])
    assert Enum.any?(Task.show(), &(&1 =~ ~r/^crm +on in SamenCore.Support.CrmScopeFixture, which has no switch/))
    assert Enum.any?(lines, &(&1 =~ ~r/^crm +not in this app, needed by sales_ops, outreach$/))

    assert Task.request(nil, []) == :show
    assert Task.request("off", ["chat"]) == {:off, :chat}
    assert Task.request("off", [":chat"]) == {:off, :chat}
    assert_raise Mix.Error, ~r/no suite identity can be off/, fn -> Task.request("off", ["identity"]) end
    for {plan, rest} <- [{"on", ["chat"]}, {"off", []}, {nil, ["chat"]}], do: assert_raise(Mix.Error, ~r/pass nothing/, fn -> Task.request(plan, rest) end)
  end
end
