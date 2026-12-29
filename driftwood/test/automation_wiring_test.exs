defmodule Driftwood.AutomationWiringTest do
  @moduledoc """
  Driftwood's automation is complete (ADR-039 §3.2): a run writes its run log, the reminder action and the escalation engine
  write their rows, a run that moves writes its history, and the scans that make them fall due are in the crontab the application
  starts Oban with.
  """
  use Driftwood.ApiCase, async: false

  require Ash.Query

  alias Samen.Scopes.Automation.{Escalation, Reminder, Run, Transition, Workflow}
  alias Samen.Automation.{Advance, Engine, RunRecord}

  setup do
    org = Ash.UUID.generate()
    {owner, _membership} = mk_minter(org, :admin)
    {:ok, org: org, owner: owner}
  end

  defp run!(org, owner, actions) do
    attrs = %{org_id: org, name: "late loads", status: :active, trigger_kind: :manual, owner_id: owner, actions: actions}
    workflow = Workflow |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create!(authorize?: false)

    args = %{
      "org_id" => org,
      "workflow_id" => workflow.id,
      "event_id" => Ash.UUID.generate(),
      "event" => "manual",
      "trigger_kind" => "manual",
      "subject_ref" => "samen:workflow:#{workflow.id}:manual"
    }

    :ok = Engine.start(args, %Oban.Job{id: System.unique_integer([:positive]), args: args, attempt: 1, max_attempts: 3})
    for queue <- [:automation, :automation_steps], do: Oban.drain_queue(queue: queue, with_recursion: true)
    workflow
  end

  defp rows(resource, org), do: resource |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false)

  test "a run writes its run log and its reminder, and waits for the deadline of its escalation; the escalation engine writes its row", %{org: org, owner: owner} do
    workflow =
      run!(org, owner, [
        %{"kind" => "enqueue_reminder", "offset_minutes" => 60, "note" => "call the carrier"},
        %{"kind" => "escalate", "deadline_minutes" => 30}
      ])

    assert [%{state: :waiting, current_step: "wait_1", workflow_id: workflow_id}] = rows(Run, org)
    assert workflow_id == workflow.id
    assert [%{state: :scheduled}] = rows(Reminder, org)
    assert rows(Escalation, org) == []

    # Support deadlines, dunning and chat open theirs themselves.
    case_of = %{org_id: org, subject_ref: "samen:support.ticket:#{Ash.UUID.generate()}", kind: "sla_breach", dedupe_key: "late", deadline_at: DateTime.utc_now()}
    assert {:ok, _escalation} = Samen.Automation.Escalate.open(case_of)
    assert [%{state: :open}] = rows(Escalation, org)
  end

  test "a run whose action fails is in the run log as failed", %{org: org, owner: owner} do
    run!(org, owner, [%{"kind" => "enqueue_reminder", "recipient" => Ash.UUID.generate(), "offset_minutes" => 5}])
    assert [%{state: :failed, error_kind: :invalid_recipient}] = rows(Run, org)
  end

  test "a run that moves writes its history, which a member of its organisation reads", %{org: org} do
    workflow = Workflow |> Ash.Changeset.for_create(:create, %{org_id: org, name: "late loads"}, authorize?: false) |> Ash.create!()
    run = RunRecord.open!(workflow, %{"org_id" => org, "event_id" => "event-1", "trigger_kind" => "manual", "definition" => %{"actions" => []}})

    assert {:ok, %{state: :running, current_step: "s1"} = run} = Advance.take(run, 0, Advance.start(), :engine, next_job: fn _ -> nil end)
    assert {:ok, %{state: :succeeded}} = Advance.take(run, 1, "ok", :engine, next_job: fn _ -> nil end)

    member = Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: org, role: :member})
    assert Transition |> Ash.Query.sort(:seq) |> Ash.read!(scope: member) |> Enum.map(&{&1.seq, &1.outcome}) == [{1, "start"}, {2, "ok"}]
    stranger = Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: Ash.UUID.generate(), role: :owner})
    assert Ash.read!(Transition, scope: stranger) == []
  end

  test "the scans of the mounted resources are in the crontab, once each" do
    opts = Samen.Jobs.install_defaults(repo: Driftwood.Repo, plugins: [Oban.Plugins.Pruner])
    {_, cron} = List.keyfind(opts[:plugins], Oban.Plugins.Cron, 0)
    workers = Enum.map(cron[:crontab], &elem(&1, 1))

    for scheduler <- [
          # the jobs of the suite keep the names they had in this app's own mount
          Driftwood.Automation.Workflow.ScheduleScanScheduler,
          Driftwood.Automation.Reminder.ReminderDueScheduler,
          Driftwood.Automation.Escalation.EscalationDueScheduler,
          Driftwood.Automation.Run.StepDueScheduler,
          Samen.AI.Agent.Run.AgentTurnDueScheduler,
          Samen.Automation.RunRecoveryWorker
        ] do
      assert Enum.count(workers, &(&1 == scheduler)) == 1, inspect(scheduler)
    end
  end
end
