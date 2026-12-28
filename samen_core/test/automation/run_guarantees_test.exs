defmodule Samen.Automation.RunGuaranteesTest do
  @moduledoc """
  What a workflow run and a saved workflow guarantee (ADR-039 §4.4, §4.5, §4.6, §5.1, §8.4), against a real Postgres
  through the `SamenCore.Support.AutomationFixture` mount. Every refusal has a positive control beside it.

    * **One execution for each dispatch** - the run row is claimed before the first action, by one job, once.
    * **One organisation** - a run reads its workflow and its record in the organisation it was started for.
    * **Rights** - an admin writes workflows, and nobody saves one that runs with more rights than they hold.
    * **Saved actions are checked** - an action's own `validate/2` judges it when it is saved.
    * **Recipients** - a named recipient is an active member of the run's organisation.
    * **Repeatable email identity** - an action's `send_id` is derived from its run, not drawn at random.
    * **Schedule** - a fire time is only passed when its dispatch was enqueued.
  """
  use ExUnit.Case, async: false

  import Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Automation.{Advance, Context, Definition, Notify, RunRecord, StepWorker}
  alias Samen.Automation.Actions.{EnqueueReminder, SendEmail}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus}
  alias SamenCore.Support.AutomationFixture.{Reminder, Run, Target, Transition, Workflow}
  alias SamenCore.Support.NotificationFixture.Notification
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @notify %{"kind" => "notify", "recipient" => "owner", "event_type" => "workflow.fired"}

  defmodule Mailer do
    @moduledoc "A delivery adapter that records what it is handed."
    use Samen.Delivery.Provider
    use Agent

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, & &1)

    @impl true
    def configured?(_config), do: true

    @impl true
    def deliver(message, _config) do
      Agent.update(__MODULE__, &(&1 ++ [message]))
      {:ok, %{provider_message_id: "m-1"}}
    end
  end

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    prev_agent = AgentMembershipFixture.install!()
    AgentMembershipFixture.reset()

    keys = [Samen.Automation, Samen.Notifications.Engine, Samen.Automation.Remind, SendEmail]
    prev = Map.new(keys, &{&1, Application.get_env(:samen_core, &1)})

    Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: TestRepo)
    Application.put_env(:samen_core, Samen.Automation.Remind, reminder_module: Reminder, repo: TestRepo)

    Application.put_env(:samen_core, Samen.Notifications.Engine,
      notification_module: Notification,
      preference_module: SamenCore.Support.NotificationFixture.NotificationPreference,
      repo: TestRepo
    )

    on_exit(fn ->
      AgentMembershipFixture.restore!(prev_agent)
      AgentMembershipFixture.reset()

      for {key, value} <- prev do
        if value, do: Application.put_env(:samen_core, key, value), else: Application.delete_env(:samen_core, key)
      end
    end)

    org = Ash.UUID.generate()
    {:ok, org: org, owner: member!(org)}
  end

  describe "one execution for each dispatch (ADR-039 §4.6)" do
    test "a dispatch delivered again after its run finished runs no action; a new event does", %{org: org, owner: owner} do
      wf = workflow!(org, owner)

      assert :ok = perform(org, wf, "event-1")
      assert [%{state: :succeeded}] = runs(org, wf)
      assert notified(org) == 1

      assert :ok = perform(org, wf, "event-1")
      assert :ok = perform(org, wf, "event-1", attempt: 2)
      assert notified(org) == 1
      assert [%{state: :succeeded}] = runs(org, wf)

      assert :ok = perform(org, wf, "event-2")
      assert notified(org) == 2
    end

    test "a dispatch delivered again after its run was skipped stays skipped, even when its conditions would pass now",
         %{org: org, owner: owner} do
      wf = workflow!(org, owner, status: :paused)
      assert :ok = perform(org, wf, "event-1")
      assert [%{state: :skipped, error_kind: :killed}] = runs(org, wf)

      wf = update!(wf, %{status: :active})
      assert :ok = perform(org, wf, "event-1")
      assert notified(org) == 0
      assert [%{state: :skipped, error_kind: :killed}] = runs(org, wf)

      assert :ok = perform(org, wf, "event-2")
      assert notified(org) == 1
    end

    test "a run another job has started is left to it; a queued run is started", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      started = RunRecord.open!(wf, args(org, wf, "started"))
      AutomationCorpus.started!(started)

      assert :ok = perform(org, wf, "started")
      assert notified(org) == 0
      assert [%{state: :running}] = runs(org, wf)

      RunRecord.open!(wf, args(org, wf, "queued"))
      assert :ok = perform(org, wf, "queued")
      assert notified(org) == 1
    end

    test "two jobs that both read the run as queued: one starts it", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      first = RunRecord.open!(wf, args(org, wf, "event-1"))
      second = RunRecord.open!(wf, args(org, wf, "event-1"))
      assert first.id == second.id and second.state == :queued

      assert %{state: :running} = AutomationCorpus.started!(first)
      assert {:error, :stale_step} = Advance.take(second, 0, Advance.start(), :engine, next_job: fn _ -> nil end)
      assert length(moves(first)) == 1
    end

    test "a job that decided to skip from a stale copy does not change a run that has started", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      stale = RunRecord.open!(wf, args(org, wf, "event-1"))
      running = AutomationCorpus.started!(RunRecord.open!(wf, args(org, wf, "event-1")))

      capture_log(fn -> RunRecord.skip!(stale, :conditions_unmet) end)
      assert [%{state: :running, error_kind: nil}] = runs(org, wf)

      {:ok, _} = Advance.take(running, 1, "ok", :engine, next_job: fn _ -> nil end)
      assert [%{state: :succeeded}] = runs(org, wf)
    end

    test "a retry of a job that stopped part way ends the run failed and repeats no action", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      AutomationCorpus.started!(RunRecord.open!(wf, args(org, wf, "event-1")))

      log = capture_log(fn -> assert :ok = perform(org, wf, "event-1", attempt: 2) end)
      assert log =~ "run_worker_interrupted"
      assert notified(org) == 0
      assert [%{state: :failed, error_kind: :internal_error}] = runs(org, wf)

      # The positive control: a retry of a run that had not started yet runs it.
      RunRecord.open!(wf, args(org, wf, "event-2"))
      assert :ok = perform(org, wf, "event-2", attempt: 2)
      assert notified(org) == 1
    end

    test "with a run log, a run that cannot be recorded is retried and runs no action; without one it runs", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      auto = Application.get_env(:samen_core, Samen.Automation)

      Application.put_env(:samen_core, Samen.Automation, Keyword.put(auto, :run_module, __MODULE__.NoRunLog))
      capture_log(fn -> assert {:error, :unavailable} = perform(org, wf, "event-1") end)
      assert notified(org) == 0

      Application.put_env(:samen_core, Samen.Automation, Keyword.delete(auto, :run_module))
      assert :ok = perform(org, wf, "event-1")
      assert notified(org) == 1
    end
  end

  describe "one organisation (ADR-039 §4.2)" do
    test "a manual start names a workflow of its own organisation; another organisation's is not run", %{org: org, owner: owner} do
      wf = workflow!(org, owner, trigger_kind: :manual, event: nil)
      other = Ash.UUID.generate()

      assert {:ok, _} = Samen.Automation.trigger_manual(%{org_id: other, workflow_id: wf.id})
      drain()
      assert runs(org, wf) == [] and runs(other, wf) == []
      assert notified(org) == 0 and notified(other) == 0
      assert run_jobs(wf) == 0

      assert {:ok, _} = Samen.Automation.trigger_manual(%{org_id: org, workflow_id: wf.id})
      drain()
      assert [%{state: :succeeded}] = runs(org, wf)
      assert run_jobs(wf) == 1
    end

    test "a job that names a workflow of another organisation does nothing", %{org: org, owner: owner} do
      wf = workflow!(org, owner)
      other = Ash.UUID.generate()

      assert :ok = perform(other, wf, "event-1")
      assert runs(org, wf) == [] and runs(other, wf) == []
      assert notified(org) == 0

      assert :ok = perform(org, wf, "event-1")
      assert notified(org) == 1
    end

    test "a run on a record of another organisation is skipped as having no record; its own record runs", %{org: org, owner: owner} do
      wf = workflow!(org, owner, conditions: [%{"attribute" => "priority", "op" => "eq", "values" => ["high"]}])
      foreign = target!(Ash.UUID.generate(), :high)
      own = target!(org, :high)

      assert :ok = perform(org, wf, "event-1", record_id: foreign.id)
      assert [%{state: :skipped, error_kind: :no_subject_record}] = runs(org, wf)
      assert notified(org) == 0

      assert :ok = perform(org, wf, "event-2", record_id: own.id)
      assert notified(org) == 1
    end
  end

  describe "who writes a workflow (ADR-039 §4.5)" do
    test "an admin and an owner write workflows; a member and a viewer read them", %{org: org, owner: owner} do
      wf = workflow!(org, owner)

      for role <- [:viewer, :member] do
        scope = scope(org, role)
        assert {:error, %Ash.Error.Forbidden{}} = create(scope, org, %{})
        assert {:error, %Ash.Error.Forbidden{}} = update(scope, wf, %{name: "renamed"})
        assert {:error, %Ash.Error.Forbidden{}} = wf |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope) |> Ash.destroy()
        assert [_] = Workflow |> filter(id == ^wf.id) |> Ash.read!(scope: scope)
      end

      for role <- [:admin, :owner] do
        scope = scope(org, role)
        assert {:ok, made} = create(scope, org, %{})
        assert {:ok, %{name: "renamed"}} = update(scope, made, %{name: "renamed"})
        assert :ok = made |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope) |> Ash.destroy()
      end
    end

    test "the workflow's owner holds no higher role than the person who names them", %{org: org} do
      admin = scope(org, :admin)
      top = member!(org, :owner)

      assert {:error, error} = create(admin, org, %{owner_id: top})
      assert Exception.message(error) =~ "higher role"
      assert {:error, error} = create(admin, org, %{owner_id: Ash.UUID.generate()})
      assert Exception.message(error) =~ "active member"

      assert {:ok, wf} = create(admin, org, %{owner_id: admin.actor.id})
      assert {:error, _} = update(admin, wf, %{owner_id: top})
      assert {:ok, _} = update(admin, wf, %{owner_id: member!(org)})
      assert {:ok, _} = update(scope(org, :owner), wf, %{owner_id: top})
    end

    test "what a workflow does is changed by someone whose role is at least its owner's; pausing is open to any admin", %{org: org} do
      top = scope(org, :owner)
      admin = scope(org, :admin)
      {:ok, wf} = create(top, org, %{owner_id: top.actor.id})

      for attrs <- [
            %{actions: [@notify, @notify]},
            %{conditions: [%{"attribute" => "priority", "op" => "eq", "values" => ["low"]}]},
            %{event: :updated},
            %{trigger_kind: :manual}
          ] do
        assert {:error, error} = update(admin, wf, attrs)
        assert Exception.message(error) =~ "higher role"
      end

      assert {:ok, %{status: :paused}} = update(admin, wf, %{status: :paused})
      assert {:ok, %{steps: [%{"config" => %{"actions" => [_, _]}}]}} = update(top, wf, %{actions: [@notify, @notify]})
    end

    test "an owner whose membership cannot be looked up is not accepted", %{org: org} do
      admin = scope(org, :admin)
      other = member!(org)
      seam = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, Keyword.delete(seam, :membership))

      capture_log(fn ->
        assert {:error, error} = create(admin, org, %{owner_id: other})
        assert Exception.message(error) =~ "could not be checked"
      end)

      # Naming yourself needs no lookup: your role is the one you act with.
      assert {:ok, _} = create(admin, org, %{owner_id: admin.actor.id})
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, seam)
      assert {:ok, _} = create(admin, org, %{owner_id: other})
    end

    test "the operator's stop columns are not accepted on create, and the operator's own action sets them", %{org: org, owner: owner} do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      for {key, value} <- [disabled_by_operator_at: now, disabled_reason: :operator] do
        assert {:error, %Ash.Error.Invalid{}} = create(scope(org, :owner), org, %{key => value})
      end

      wf = workflow!(org, owner)
      killed = wf |> Ash.Changeset.for_update(:operator_kill, %{}, authorize?: false) |> Ash.update!()
      assert killed.disabled_by_operator_at
    end
  end

  describe "actions are checked when they are saved (ADR-039 §5.1)" do
    test "an action its own module refuses, or of no known kind, is refused with its position; a valid one is saved", %{org: org} do
      admin = scope(org, :admin)

      for {action, reason} <- [
            {%{"kind" => "webhook"}, "invalid_url"},
            {%{"kind" => "send_email", "to" => "owner"}, "invalid_template_key"},
            {%{"kind" => "no_such_kind"}, "unknown_action_kind"},
            {%{"recipient" => "owner"}, "unknown_action_kind"}
          ] do
        assert {:error, error} = create(admin, org, %{actions: [@notify, action]})
        assert Exception.message(error) =~ "action 2"
        assert Exception.message(error) =~ reason
      end

      webhook = %{"kind" => "webhook", "url" => "https://hooks.example.test/x"}
      assert {:ok, %{steps: [%{"config" => %{"actions" => [_, ^webhook]}}]}} = create(admin, org, %{actions: [@notify, webhook]})
    end

    test "a refusal names the kind of problem, never the configured value", %{org: org} do
      assert {:error, error} = create(scope(org, :admin), org, %{actions: [%{"kind" => "webhook", "url" => "ftp://secret-value"}]})
      assert Exception.message(error) =~ "invalid_url"
      refute Exception.message(error) =~ "secret-value"
    end

    test "a stored action that would be refused today does not block a pause, a rename or its own removal", %{org: org, owner: owner} do
      admin = scope(org, :admin)
      wf = workflow!(org, owner)
      store_actions!(wf, [%{"kind" => "webhook"}, %{"kind" => "send_email"}])
      wf = Ash.get!(Workflow, wf.id, authorize?: false)

      assert {:ok, _} = update(admin, wf, %{status: :paused, name: "renamed"})
      assert {:ok, wf} = update(admin, wf, %{actions: [%{"kind" => "webhook"}]})
      assert {:error, _} = update(admin, wf, %{actions: [%{"kind" => "webhook"}, %{"kind" => "webhook", "url" => 1}]})
      assert {:ok, %{steps: [%{"config" => %{"actions" => []}}]}} = update(admin, wf, %{actions: []})
    end

    test "SavedCheck lists the stored workflows whose actions a save would refuse, by id and reason only", %{org: org, owner: owner} do
      good = workflow!(org, owner)
      bad = workflow!(org, owner, name: "private name")
      store_actions!(bad, [@notify, %{"kind" => "webhook", "url" => "secret-value"}])

      assert {:ok, report} = Samen.Automation.SavedCheck.run(workflow_module: Workflow)
      ids = Enum.map(report.refused, & &1.id)
      assert bad.id in ids
      refute good.id in ids
      assert %{org_id: ^org, position: 2, kind: "webhook", reason: :invalid_url} = Enum.find(report.refused, &(&1.id == bad.id))
      refute inspect(report) =~ "secret-value"
      refute inspect(report) =~ "private name"

      lines = Mix.Tasks.Samen.Automation.Check.format(report)
      assert "workflow #{bad.id} org #{org} action 2 (webhook): invalid_url" in lines
      assert List.last(lines) =~ ~r/^\d+ workflow\(s\) checked, \d+ with an action/
      assert {:error, :no_automation_module} = without_workflow_module(fn -> Samen.Automation.SavedCheck.run() end)
    end
  end

  describe "a named recipient is a member of the run's organisation (ADR-039 §5.2)" do
    test "notify, send_email and enqueue_reminder refuse a user outside it and accept a member", %{org: org, owner: owner} do
      start_supervised!(Mailer)
      Application.put_env(:samen_core, SendEmail, adapter: Mailer, adapter_config: %{})
      outsider = member!(Ash.UUID.generate())
      ctx = context(org, owner)

      for {module, config, key} <- [
            {Notify, %{"event_type" => "workflow.fired"}, "recipient"},
            {SendEmail, %{"template_key" => "welcome"}, "to"},
            {EnqueueReminder, %{"offset_minutes" => 5}, "recipient"}
          ] do
        assert {:error, :invalid_recipient} = module.run(Map.put(config, key, outsider), ctx)
        assert {:ok, _} = module.run(Map.put(config, key, member!(org)), ctx)
        assert {:ok, _} = module.run(Map.put(config, key, "owner"), ctx)
      end

      assert notified(org) == 2
      assert length(Mailer.calls()) == 2
    end

    test "a membership that cannot be looked up is no recipient; the organisation itself needs no lookup", %{org: org, owner: owner} do
      user = member!(org)
      ctx = context(org, owner)
      seam = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, Keyword.delete(seam, :membership))

      capture_log(fn -> assert {:error, :no_recipient} = Notify.run(%{"recipient" => user}, ctx) end)
      assert {:ok, _} = Notify.run(%{"recipient" => "org"}, ctx)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, seam)
      assert {:ok, _} = Notify.run(%{"recipient" => user}, ctx)
    end
  end

  test "an email action keeps its send_id when it is run again; another action or another event has its own", %{org: org, owner: owner} do
    start_supervised!(Mailer)
    Application.put_env(:samen_core, SendEmail, adapter: Mailer, adapter_config: %{})
    ctx = context(org, owner)
    config = %{"to" => "owner", "template_key" => "welcome"}

    for c <- [ctx, ctx, %{ctx | action_index: 1}, %{ctx | event_id: "event-2"}, %{ctx | event_id: nil}, %{ctx | event_id: nil}] do
      assert {:ok, _} = SendEmail.run(config, c)
    end

    assert [a, again, second, other, loose, loose2] = Enum.map(Mailer.calls(), & &1.send_id)
    assert a == again
    assert length(Enum.uniq([a, second, other, loose, loose2])) == 5
    for id <- [a, second, loose], do: assert({:ok, ^id} = Ecto.UUID.cast(id))
  end

  test "a schedule passes a fire time only when its dispatch was enqueued", %{org: org, owner: owner} do
    due = DateTime.utc_now() |> DateTime.add(-120, :second) |> DateTime.truncate(:second)
    refused = workflow!(org, owner, trigger_kind: :schedule, event: nil, schedule_cron: "* * * * *", next_fire_at: due)
    healthy = workflow!(org, owner, trigger_kind: :schedule, event: nil, schedule_cron: "* * * * *", next_fire_at: due)

    # Oban answers `{:error, changeset}` for a job its table refuses.
    TestRepo.query!("ALTER TABLE oban_jobs DROP CONSTRAINT IF EXISTS priority_range")
    TestRepo.query!("ALTER TABLE oban_jobs ADD CONSTRAINT priority_range CHECK (queue <> 'automation') NOT VALID")
    {answer, log} = with_log(fn -> advance(refused) end)
    assert {:error, _} = answer
    assert log =~ "write failed write=schedule_advance_enqueue org=#{org}"
    refute log =~ "workflow_id"
    assert DateTime.compare(Ash.get!(Workflow, refused.id, authorize?: false).next_fire_at, due) == :eq

    TestRepo.query!("ALTER TABLE oban_jobs DROP CONSTRAINT priority_range")
    assert {:ok, advanced} = advance(healthy)
    assert DateTime.compare(advanced.next_fire_at, due) == :gt
  end

  # ---------------------------------------------------------------------------

  defp advance(wf) do
    wf = Ash.get!(Workflow, wf.id, authorize?: false)
    wf |> Ash.Changeset.for_update(:dispatch_due, %{}) |> Ash.update(authorize?: false)
  end

  defp without_workflow_module(fun) do
    config = Application.get_env(:samen_core, Samen.Automation)
    Application.put_env(:samen_core, Samen.Automation, Keyword.delete(config, :workflow_module))
    fun.()
  after
    Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: TestRepo)
  end

  defp member!(org, role \\ :member) do
    user = Ash.UUID.generate()
    AgentMembershipFixture.register(user, org, role)
    user
  end

  defp scope(org, role), do: Samen.Scope.new(%{id: member!(org, role), org_id: org, role: role})

  defp context(org, owner) do
    {:ok, actor} = Samen.Identity.ActiveMember.resolve(owner, org)
    %Context{org_id: org, workflow_id: "wf-1", subject_ref: "samen:x:1", event_id: "event-1", action_index: 0, actor: actor}
  end

  defp attrs(org, extra) do
    Map.merge(
      %{
        org_id: org,
        name: "wf-#{System.unique_integer([:positive])}",
        status: :active,
        trigger_kind: :resource_event,
        resource_key: @target_key,
        event: :created,
        conditions: [],
        actions: [@notify]
      },
      Map.new(extra)
    )
  end

  defp create(scope, org, extra), do: Workflow |> Ash.Changeset.for_create(:create, attrs(org, extra), scope: scope) |> Ash.create()
  defp update(scope, wf, attrs), do: wf |> Ash.Changeset.for_update(:update, attrs, scope: scope) |> Ash.update()
  defp update!(wf, attrs), do: wf |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()

  defp workflow!(org, owner, extra \\ []) do
    Workflow
    |> Ash.Changeset.for_create(:create, attrs(org, [owner_id: owner] ++ extra), authorize?: false)
    |> Ash.create!()
  end

  # What an earlier release may have stored: written past the save check.
  defp store_actions!(wf, actions) do
    {:ok, step} = Samen.Automation.Steps.from_actions(actions)
    TestRepo.query!("UPDATE awf_workflow SET awf_steps = $1 WHERE awf_id = $2", [[step], Ecto.UUID.dump!(wf.id)])
  end

  defp target!(org, priority) do
    Target
    |> Ash.Changeset.for_create(:create, %{org_id: org, title: "t", priority: priority, email: "p@example.com"})
    |> Ash.create!(authorize?: false)
  end

  defp args(org, wf, event_id, extra \\ []) do
    %{
      "workflow_id" => wf.id,
      "org_id" => org,
      "event_id" => event_id,
      "record_id" => extra[:record_id],
      "resource_key" => @target_key,
      "event" => "created",
      "trigger_kind" => "resource_event"
    }
    |> Definition.put_pin(wf)
  end

  defp perform(org, wf, event_id, opts \\ []) do
    StepWorker.perform(%Oban.Job{args: args(org, wf, event_id, opts), attempt: opts[:attempt] || 1, max_attempts: 3})
  end

  defp runs(org, wf), do: Run |> filter(org_id == ^org and workflow_id == ^wf.id) |> Ash.read!(authorize?: false)
  defp moves(run), do: Transition |> filter(run_id == ^run.id) |> Ash.read!(authorize?: false)
  defp notified(org), do: Notification |> filter(org_id == ^org) |> Ash.read!(authorize?: false) |> length()
  defp run_jobs(wf) do
    sql = "SELECT count(*) FROM oban_jobs WHERE worker = 'Samen.Automation.StepWorker' AND args->>'workflow_id' = $1"
    TestRepo.query!(sql, [wf.id]).rows |> hd() |> hd()
  end

  defp drain, do: Enum.each(1..4, fn _ -> SamenCore.Support.AutomationDrain.once() end)
end
