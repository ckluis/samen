defmodule Samen.Automation.SuiteOffTest do
  @moduledoc """
  Automation while it is switched off (`Samen.Suites`, ADR-059 §6): no workflow starts, a run that is under way does no more step and sends no
  email, nobody is told or reminded, and nothing is ended for having waited. When it is on again a held run goes on when a person releases it,
  with what really happened meanwhile. Real rows, the real queues, and a control beside every refusal.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import SamenCore.Support.EmailRunFixture
  import SamenCore.Support.SuiteSwitch

  alias Samen.Automation.{AskWorker, Breaker, DispatchWorker, Escalate, EventWorker, Health, Remind, RunRecoveryWorker, Runs}
  alias Samen.OperatorPlane.Actor
  alias SamenCore.Support.{AgentMembershipFixture, AutomationDrain}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Reminder, Target, Workflow}
  alias SamenCore.Support.NotificationFixture.Notification
  alias SamenCore.TestRepo, as: Repo

  @target_key "SamenCore.Support.AutomationFixture.Target"

  setup do
    Samen.TestSandbox.shared!(Repo)
    setup!()
    ctx = org!()
    {:ok, Map.put(ctx, :scope, %Samen.Scope{actor: %{id: ctx.owner, org_id: ctx.org, role: :admin, kind: :tenant, plane: :tenant}})}
  end

  defp probe(key, to), do: step(key, "actions", %{"actions" => [%{"kind" => "corpus_probe", "name" => key}]}, [{"ok", to}, {"failed", "end_failed"}])
  defp on_event!(ctx, steps), do: workflow!(ctx, steps, %{trigger_kind: :resource_event, event: :created, resource_key: @target_key})
  defp target!(ctx), do: create!(Target, %{org_id: ctx.org, title: "t", priority: :high})
  defp change!(target), do: target |> Ash.Changeset.for_update(:update, %{title: "x"}, authorize?: false) |> Ash.update!()
  defp by_hand!(workflow, contact), do: {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: workflow.org_id, resource_key: resource_key(), record_id: contact.id})
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)
  defp jobs(worker), do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id))
  defp told(ctx), do: Repo.aggregate(from(n in Notification, where: n.org_id == ^ctx.org), :count)
  defp soon, do: DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

  describe "nothing starts" do
    test "what happens while it is off starts no workflow, then or later; CONTROL: the next event does", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      off!([:automation])
      target!(ctx)
      assert jobs(DispatchWorker) == []

      on!()
      AutomationDrain.all()
      assert runs(workflow) == []
      target!(ctx)
      AutomationDrain.all()
      assert [%{state: :succeeded}] = runs(workflow)
      assert ran() == ["a"]
    end

    test "an event whose job still waits ends without a run, and is not tried again", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      target!(ctx)
      off!([:automation])
      AutomationDrain.all()
      assert [%{state: "cancelled", attempt: 1}] = jobs(DispatchWorker)
      on!()
      AutomationDrain.all()
      assert {runs(workflow), ran()} == {[], []}
    end

    test "a run whose first job still waits is recorded as skipped, and does nothing", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      target!(ctx)
      Oban.drain_queue(queue: :automation)
      off!([:automation])
      Oban.drain_queue(queue: :automation_steps)
      assert [%{state: :skipped, error_kind: :killed}] = runs(workflow)
      assert ran() == []
    end

    test "nobody starts one by hand; CONTROL: on, they do", ctx do
      attrs = %{workflow_id: workflow!(ctx, [probe("a", "end")]).id, org_id: ctx.org, resource_key: resource_key(), record_id: contact!(ctx).id}
      off!([:automation])
      assert Samen.Automation.trigger_manual(attrs) == {:error, :suite_off}
      assert jobs(DispatchWorker) == []
      on!()
      assert {:ok, %{enqueued: true}} = Samen.Automation.trigger_manual(attrs)
    end
  end

  describe "a run under way" do
    test "is held between two steps, and does the next one when a person releases it", ctx do
      workflow = on_event!(ctx, [probe("a", "b"), probe("b", "end")])
      target!(ctx)
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      assert ran() == ["a"]

      off!([:automation])
      AutomationDrain.all()
      assert %{state: :running, current_step: "b", held_at: %DateTime{}} = run!(workflow)
      assert ran() == ["a"]

      on!()
      AutomationDrain.all()
      assert ran() == ["a"]
      assert Runs.release(ctx.scope, workflow.id) == {:ok, 1}
      AutomationDrain.all()
      assert %{state: :succeeded} = run!(workflow)
      assert ran() == ["a", "b"]
    end

    test "that waits for an event keeps it: released, it goes on by the event and not by the clock", ctx do
      wait = step("w", "wait", %{"mode" => "event", "event" => "updated", "timeout_minutes" => 60}, [{"done", "b"}, {"timeout", "late"}])
      workflow = on_event!(ctx, [wait, probe("b", "end"), probe("late", "end")])
      target = target!(ctx)
      AutomationDrain.all()
      assert %{state: :waiting} = run!(workflow)

      off!([:automation])
      change!(target)
      AutomationDrain.all()
      assert %{state: :waiting, held_at: %DateTime{}} = run!(workflow)
      due!(run!(workflow))
      minute()
      assert ran() == []

      on!()
      assert Runs.release(ctx.scope, workflow.id) == {:ok, 1}
      minute()
      assert ran() == ["b"]
      assert %{state: :succeeded} = run!(workflow)
    end

    test "that is held at a step lets the job of an event come back later, not every two seconds", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      target = target!(ctx)
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      run = run!(workflow)
      args = %{"run_id" => run.id, "org_id" => ctx.org, "seq" => run.step_seq, "state" => "running", "event" => "updated", "record_id" => target.id}
      set = fn held_at -> Repo.query!("UPDATE sar_run SET sar_state = 'running', sar_held_at = $1 WHERE sar_id = $2", [held_at, Ecto.UUID.dump!(run.id)]) end
      set.(nil)
      assert EventWorker.perform(%Oban.Job{args: args}) == {:snooze, 2}
      set.(DateTime.truncate(DateTime.utc_now(), :second))
      assert EventWorker.perform(%Oban.Job{args: args}) == {:snooze, 300}
    end

    test "is not ended for having stood still; CONTROL: on, one that was lost is", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      target!(ctx)
      AutomationDrain.all()
      run = run!(workflow)
      long_ago = DateTime.utc_now() |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
      Repo.query!("UPDATE sar_run SET sar_state = 'running', sar_finished_at = NULL, sar_lease_until = $1 WHERE sar_id = $2", [long_ago, Ecto.UUID.dump!(run.id)])

      off!([:automation])
      assert :ok = RunRecoveryWorker.perform(%Oban.Job{})
      assert %{state: :running} = run!(workflow)
      on!()
      capture_log(fn -> assert :ok = RunRecoveryWorker.perform(%Oban.Job{}) end)
      assert %{state: :failed, error_kind: :internal_error} = run!(workflow)
    end

    test "does not count against the workflow: nothing is stopped for too many runs", ctx do
      workflow = on_event!(ctx, [probe("a", "end")])
      target!(ctx)
      AutomationDrain.all()
      assert run!(workflow)
      on_exit(fn -> Application.delete_env(:samen_core, :automation_rate_limit) end)
      Application.put_env(:samen_core, :automation_rate_limit, 0)
      off!([:automation])
      Breaker.check!(workflow)
      assert %{disabled_by_operator_at: nil} = Repo.get!(Workflow, workflow.id)
      on!()
      Breaker.check!(workflow)
      assert %{disabled_by_operator_at: %DateTime{}} = Repo.get!(Workflow, workflow.id)
    end
  end

  describe "an email of a run" do
    test "is not sent while Automation is off; released, it is sent once", ctx do
      held_and_sent_once!(ctx, :automation)
    end

    test "is not sent while Outreach, which sends it, is off; released, it is sent once", ctx do
      held_and_sent_once!(ctx, :outreach)
    end

    defp held_and_sent_once!(ctx, suite) do
      workflow = workflow!(ctx)
      run = start!(workflow, contact!(ctx))
      assert [%{status: :queued}] = rows(run)

      off!([suite])
      assert perform(run) == :ok
      assert sent() == []
      assert %{state: :waiting, current_step: "one", held_at: %DateTime{}} = run!(workflow)
      AutomationDrain.all()
      due!(run)
      minute()
      assert sent() == []

      # released too early, it is held again
      if suite == :outreach do
        assert Runs.release(ctx.scope, workflow.id) == {:ok, 1}
        due!(run)
        minute()
        assert %{held_at: %DateTime{}} = run!(workflow)
        assert sent() == []
      end

      on!()
      assert Runs.release(ctx.scope, workflow.id) == {:ok, 1}
      due!(run)
      minute()
      assert sent() == [{"ada@example.test", "one"}]
      assert %{current_step: "between"} = run!(workflow)
    end

    test "CONTROL: a run that is at no email goes on while Outreach is off", ctx do
      workflow = workflow!(ctx, [probe("a", "end")])
      off!([:outreach])
      by_hand!(workflow, contact!(ctx))
      AutomationDrain.all()
      assert %{state: :succeeded} = run!(workflow)
    end
  end

  describe "nobody is told" do
    test "of a decision; the question stays, and can be answered when it is on again", ctx do
      member = Ash.UUID.generate()
      AgentMembershipFixture.register(member, ctx.org, :member)
      scope = Samen.Scope.new(%{id: member, org_id: ctx.org, role: :member})
      workflow = workflow!(ctx, [step("ask", "person", %{"user_id" => member}, [{"go_on", "end"}, {"again", "end"}])])
      by_hand!(workflow, contact!(ctx))
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      assert %{state: :waiting} = run = run!(workflow)

      off!([:automation])
      AutomationDrain.all()
      assert [%{state: "cancelled"}] = jobs(AskWorker)
      assert told(ctx) == 0
      assert {:error, _closed} = Samen.Automation.Decide.decide(scope, run.id, 1, "go_on")
      assert %{state: :waiting} = run!(workflow)

      on!()
      assert Samen.Automation.Decide.decide(scope, run.id, 1, "go_on") == {:ok, :decided}
      assert :ok = AskWorker.perform(%Oban.Job{args: hd(jobs(AskWorker)).args})
      assert %{state: :succeeded} = run!(workflow)
    end

    test "by a reminder or an escalation: neither is made; a case that is over can still be ended", ctx do
      reminder = %{org_id: ctx.org, recipient_id: ctx.owner, subject_ref: "samen:x:1", remind_at: soon(), note: "n"}
      escalation = &%{org_id: ctx.org, kind: "test", dedupe_key: &1, subject_ref: "samen:x:1", deadline_at: soon()}
      assert {:ok, %{id: id}} = Escalate.open(escalation.("before"))

      off!([:automation])
      assert Remind.schedule(reminder) == {:error, :suite_off}
      assert Escalate.open(escalation.("new")) == {:error, :suite_off}
      assert Repo.aggregate(Reminder, :count) == 0
      assert {:ok, %{id: ^id, state: :resolved}} = Escalate.resolve({ctx.org, "test", "before"}, :resolved)

      on!()
      assert {:ok, _} = Remind.schedule(reminder)
      assert {:ok, _} = Escalate.open(escalation.("new"))
    end
  end

  test "the operator's own reads and its stop answer `:suite_off`; who may not ask hears that first", ctx do
    workflow = workflow!(ctx)
    {admin, nobody} = {Actor.new(Ash.UUID.generate(), :operator_admin), ctx.scope.actor}

    calls = fn who ->
      [Health.summary(who, ctx.org), Health.runs(who, ctx.org), Health.kill(who, ctx.org, workflow.id), Health.rearm(who, ctx.org, workflow.id)]
    end

    off!([:automation])
    assert Enum.uniq(calls.(admin)) == [{:error, :suite_off}]
    assert Enum.uniq(calls.(nobody)) == [{:error, :not_authorized}]
    assert %{disabled_by_operator_at: nil} = Repo.get!(Workflow, workflow.id)
    on!()
    assert Enum.all?(calls.(admin), &match?({:ok, _}, &1))
  end
end
