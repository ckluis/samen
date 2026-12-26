defmodule Samen.Automation.EventWaitsTest do
  @moduledoc """
  Runs that wait for an event on their record, the resources that send events, and a start by hand on a record (ADR-061 §6).
  Real rows, the real capture in the write's own transaction and the real queues; every refusal has a control beside it.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Samen.Automation.{EventSources, EventWorker, Runs, Steps}
  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain, AutomationFixture, MovedSuites}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Subject, Target, Transition, Workflow}
  alias SamenCore.Support.SuiteFixture.Article
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @subject_key "SamenCore.Support.AutomationFixture.Subject"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    {:ok, someone()}
  end

  defp someone(role \\ :admin, org \\ Ash.UUID.generate()) do
    owner = Ash.UUID.generate()
    AgentMembershipFixture.register(owner, org, role)
    %{org: org, owner: owner, scope: Samen.Scope.new(%{id: owner, org_id: org, role: role})}
  end

  # ── steps ───────────────────────────────────────────────────────────────────────────────────────────────────────

  defp step(key, kind, config, outcomes),
    do: %{"key" => key, "kind" => kind, "title" => nil, "config" => config, "outcomes" => for({k, to} <- outcomes, do: %{"key" => k, "label" => nil, "to" => to})}

  defp actions(key, to, actions \\ nil),
    do: step(key, "actions", %{"actions" => actions || [%{"kind" => "corpus_probe", "name" => key}]}, [{"ok", to}, {"failed", "end_failed"}])

  defp event(key, to, late, event \\ "updated"),
    do: step(key, "wait", %{"mode" => "event", "event" => event, "timeout_minutes" => 60}, [{"done", to}, {"timeout", late}])

  defp pause(key, to), do: step(key, "wait", %{"mode" => "for", "minutes" => 60}, [{"done", to}])
  defp around(event \\ "updated"), do: [actions("a", "w"), event("w", "b", "late", event), actions("b", "end"), actions("late", "end")]

  # ── rows ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp create!(ctx, attrs) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "wf", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key}
    Workflow |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), authorize?: false) |> Ash.create!() |> reload()
  end

  defp reload(%resource{id: id}), do: resource |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp update!(row, attrs, opts \\ []), do: row |> reload() |> Ash.Changeset.for_update(:update, attrs, [authorize?: false] ++ opts) |> Ash.update!()
  defp destroy!(row), do: row |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false) |> Ash.destroy!()
  defp target!(ctx, resource \\ Target), do: resource |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
  defp runs(ctx), do: Run |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  defp run!(ctx), do: ctx |> runs() |> then(fn [run] -> run end)
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)

  defp moves(run) do
    Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.from_step, &1.outcome, &1.to_step, &1.cause})
  end

  defp in_seconds(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
  defp due!(run), do: tap(run, &TestRepo.query!("UPDATE sar_run SET sar_wake_at = $1 WHERE sar_id = $2", [in_seconds(-60), Ecto.UUID.dump!(&1.id)]))
  defp wake_jobs, do: TestRepo.query!("SELECT args FROM oban_jobs WHERE worker = 'Samen.Automation.EventWorker' ORDER BY id").rows |> List.flatten()

  defp minute do
    for %{resource: Run, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), do: :ok = scheduler.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :automation_timers)
    AutomationDrain.all()
  end

  defp waiting!(ctx, steps \\ around()) do
    workflow = create!(ctx, %{steps: steps})
    target = target!(ctx)
    AutomationDrain.all()
    %{workflow: workflow, target: target, run: run!(ctx)}
  end

  describe "a wait for an event on the record" do
    test "leaves a row and no job, and goes on once when the record is changed", ctx do
      %{run: run, target: target} = waiting!(ctx)
      assert %{state: :waiting, current_step: "w", wait_resource: @target_key, wait_event: :updated} = run
      assert run.wait_record_id == target.id
      assert abs(DateTime.diff(run.wake_at, in_seconds(3600))) <= 5
      minute()
      assert ran() == ["a"]

      update!(target!(ctx), %{title: "another"})
      AutomationDrain.once()
      assert reload(run).state == :waiting

      update!(target, %{title: "x"})
      update!(target, %{title: "y"})
      AutomationDrain.all()
      assert %{state: :succeeded, wait_record_id: nil, wait_event: nil} = reload(run)
      assert moves(run) == [{nil, "start", "a", :engine}, {"a", "ok", "w", :engine}, {"w", "done", "b", :event}, {"b", "ok", nil, :engine}]
      assert "late" not in ran()
    end

    test "takes the other way when its time is up first", ctx do
      %{run: run} = waiting!(ctx)
      due!(run)
      minute()
      assert ran() == ["a", "late"]
      assert {"w", "timeout", "late", :clock} in moves(run)
    end

    test "is for the event it names: a change does not end a wait for the deletion", ctx do
      %{run: run, target: target} = waiting!(ctx, around("destroyed"))
      update!(target, %{title: "x"})
      AutomationDrain.all()
      assert reload(run).state == :waiting
      assert wake_jobs() == []

      destroy!(target)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
      assert reload(run).state == :succeeded
    end

    test "a run whose record is gone, as it waited for, goes on without it, also after one more wait", ctx do
      gate = step("g", "condition", %{"conditions" => [%{"attribute" => "priority", "op" => "is_nil"}]}, [{"true", "end"}, {"false", "end"}])
      steps = [event("w", "b", "end", "destroyed"), actions("b", "v"), pause("v", "c"), actions("c", "g"), gate]
      workflow = create!(ctx, %{steps: steps, conditions: [%{"attribute" => "priority", "op" => "eq", "values" => ["high"]}]})
      target = target!(ctx)
      AutomationDrain.all()
      destroy!(target)
      AutomationDrain.all()
      assert ran() == ["b"]
      ctx |> run!() |> due!()
      minute()
      assert ran() == ["b", "c"]
      # A condition on a field of a record that is gone is not judged.
      assert %{state: :failed, error_kind: :no_subject_record, workflow_id: id} = run!(ctx)
      assert id == workflow.id
    end

    test "a run whose record is gone without waiting for that ends", ctx do
      %{run: run, target: target} = waiting!(ctx, [actions("a", "v"), pause("v", "b"), actions("b", "w"), event("w", "end", "end", "destroyed")])
      destroy!(target)
      due!(run)
      minute()
      assert ran() == ["a"]
      assert %{state: :failed, error_kind: :no_subject_record} = reload(run)
    end

    test "of a run without a record ends the run", ctx do
      create!(ctx, %{steps: around(), trigger_kind: :manual, event: nil}) |> then(&Samen.Automation.trigger_manual(%{workflow_id: &1.id, org_id: ctx.org}))
      AutomationDrain.all()
      assert %{state: :failed, error_kind: :no_subject_record} = run!(ctx)
    end
  end

  describe "whose event it is" do
    test "a record of another organisation with the same id wakes nothing; the organisation's own does", ctx do
      %{run: run, target: target} = waiting!(ctx)
      other = someone()
      %{run: foreign} = waiting!(other)
      TestRepo.query!("UPDATE sar_run SET sar_wait_record_id = $1 WHERE sar_id = $2", [Ecto.UUID.dump!(target.id), Ecto.UUID.dump!(foreign.id)])

      update!(target, %{title: "x"})
      assert Enum.map(wake_jobs(), & &1["run_id"]) == [run.id]
      AutomationDrain.all()
      assert reload(run).state == :succeeded
      assert reload(foreign).state == :waiting
    end

    test "a record of another kind with the same id wakes nothing", ctx do
      %{run: run, target: target} = waiting!(ctx)
      TestRepo.query!("UPDATE sar_run SET sar_wait_resource = $1 WHERE sar_id = $2", [@subject_key, Ecto.UUID.dump!(run.id)])
      update!(target, %{title: "x"})
      assert wake_jobs() == []
      TestRepo.query!("UPDATE sar_run SET sar_wait_resource = $1 WHERE sar_id = $2", [@target_key, Ecto.UUID.dump!(run.id)])
      update!(target, %{title: "y"})
      assert [_job] = wake_jobs()
    end

    test "a job that names a run of another organisation finds none", ctx do
      %{run: run, target: target} = waiting!(ctx)
      update!(target, %{title: "x"})
      [args] = wake_jobs()
      assert :ok = EventWorker.perform(%Oban.Job{args: %{args | "org_id" => Ash.UUID.generate()}})
      assert reload(run).state == :waiting
      assert :ok = EventWorker.perform(%Oban.Job{args: args})
      assert %{state: :running, current_step: "b"} = reload(run)
    end
  end

  describe "an event around the moment the wait begins" do
    # The run is at `b`, the step before the wait, and its job has not run yet.
    defp before_the_wait!(ctx) do
      create!(ctx, %{steps: [actions("a", "b"), actions("b", "w"), event("w", "c", "end"), actions("c", "end")]})
      target = target!(ctx)
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      assert %{state: :running, current_step: "b"} = run = run!(ctx)
      %{target: target, run: run}
    end

    test "during the step before is not missed", ctx do
      %{target: target, run: run} = before_the_wait!(ctx)
      update!(target, %{title: "x"})
      [args] = wake_jobs()
      assert {:snooze, _seconds} = EventWorker.perform(%Oban.Job{args: args})
      AutomationDrain.all_and_snoozed()
      assert ran() == ["a", "b", "c"]
      assert {"w", "done", "c", :event} in moves(run)
    end

    test "during the step before counts once, and not for the wait after the next", ctx do
      create!(ctx, %{steps: [actions("a", "b"), actions("b", "w"), event("w", "v", "end"), event("v", "end", "end")]})
      target = target!(ctx)
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      update!(target, %{title: "x"})
      AutomationDrain.all_and_snoozed()
      assert %{state: :waiting, current_step: "v"} = run!(ctx)
    end

    test "of another kind during the step before does not end the wait", ctx do
      create!(ctx, %{steps: [actions("a", "b"), actions("b", "w"), event("w", "end", "end", "destroyed")]})
      target = target!(ctx)
      Oban.drain_queue(queue: :automation)
      Oban.drain_queue(queue: :automation_steps, with_limit: 1)
      update!(target, %{title: "x"})
      AutomationDrain.all_and_snoozed()
      assert %{state: :waiting, current_step: "w"} = run!(ctx)
    end

    test "between the start and a first step that waits is not missed; without one the run waits", ctx do
      create!(ctx, %{steps: [event("w", "b", "end"), actions("b", "end")]})
      target = target!(ctx)
      TestRepo.query!("UPDATE sat_target SET sat_updated_at = $1 WHERE sat_id = $2", [in_seconds(5), Ecto.UUID.dump!(target.id)])
      AutomationDrain.all()
      assert ran() == ["b"]
      assert {"w", "done", "b", :event} in (ctx |> run!() |> moves())

      other = someone()
      create!(other, %{steps: [event("w", "b", "end"), actions("b", "end")]})
      target!(other)
      AutomationDrain.all()
      assert %{state: :waiting, current_step: "w"} = run!(other)
    end

    test "the record is locked while the wait is written, so a write that is under way is seen by one of the two", ctx do
      test = self()
      :telemetry.attach("lock", [:samen_core, :test_repo, :query], fn _e, _m, %{query: sql}, _c -> if sql =~ "sat_target" and sql =~ "FOR SHARE", do: send(test, :locked) end, nil)
      on_exit(fn -> :telemetry.detach("lock") end)
      create!(ctx, %{steps: [pause("v", "w"), event("w", "end", "end")]})
      target!(ctx)
      AutomationDrain.all()
      refute_received :locked
      ctx |> run!() |> due!()
      minute()
      assert %{state: :waiting, current_step: "w"} = run!(ctx)
      assert_received :locked
    end
  end

  describe "a workflow does not wake itself" do
    # Each time the record changes, the step writes the record and the run waits again.
    defp answers!(ctx, tag \\ "seen"), do: create!(ctx, %{steps: [event("w", "s", "end"), actions("s", "w", [%{"kind" => "add_tag", "tag" => tag}])]})

    test "with what it writes itself; a person's change wakes it again", ctx do
      answers!(ctx)
      target = target!(ctx)
      AutomationDrain.all()
      update!(target, %{title: "x"})
      AutomationDrain.all()
      assert reload(target).tags == ["seen"]
      assert %{state: :waiting, step_seq: 3} = run!(ctx)

      update!(target, %{title: "y"})
      AutomationDrain.all()
      assert %{state: :waiting, step_seq: 5} = run!(ctx)
    end

    test "by way of a second workflow that answers it", ctx do
      answers!(ctx, "one")
      answers!(ctx, "two")
      target = target!(ctx)
      AutomationDrain.all()
      update!(target, %{title: "x"})
      assert Enum.sum(Map.values(Map.take(AutomationDrain.all(), [:success, :snoozed]))) < 30
      assert Enum.all?(runs(ctx), &(&1.state == :waiting and &1.step_seq < 10))
      assert Enum.sort(reload(target).tags) == ["one", "two"]
      assert Enum.any?(runs(ctx), &(&1.chain != [] and &1.depth > 0))
    end

    test "past the depth limit nobody is woken", ctx do
      %{target: target} = waiting!(ctx)
      write = fn depth -> update!(target, %{title: "d#{depth}"}, context: %{automation: %{depth: depth, chain: []}}) end
      write.(Samen.Automation.max_depth() + 1)
      assert wake_jobs() == []
      write.(Samen.Automation.max_depth())
      assert [%{"depth" => 3}] = wake_jobs()
    end
  end

  describe "an event while the workflow is stopped" do
    test "is kept: the run is held, and takes the way of the event when it is started again", ctx do
      %{run: run, target: target, workflow: workflow} = waiting!(ctx)
      update!(workflow, %{status: :paused})
      update!(target, %{title: "x"})
      AutomationDrain.all()
      assert %{state: :waiting, held_at: %DateTime{}} = reload(run)
      assert ran() == ["a"]

      update!(workflow, %{status: :active})
      minute()
      assert ran() == ["a", "b"]
      assert {"w", "done", "b", :event} in moves(run)
    end

    test "is kept for a run that is held already, and its time does not count before the event", ctx do
      %{run: run, target: target, workflow: workflow} = waiting!(ctx)
      update!(workflow, %{status: :paused})
      due!(run)
      minute()
      assert %{held_at: %DateTime{}, wait_event: :updated} = reload(run)
      update!(target, %{title: "x"})
      AutomationDrain.all()
      assert %{held_at: %DateTime{}, wait_event: nil} = reload(run)
      update!(workflow, %{status: :active})
      minute()
      assert ran() == ["a", "b"]
    end

    test "that was not there leaves the timeout as it is", ctx do
      %{run: run, workflow: workflow} = waiting!(ctx)
      update!(workflow, %{status: :paused})
      due!(run)
      minute()
      update!(workflow, %{status: :active})
      minute()
      assert ran() == ["a", "late"]
    end

    test "a cancelled run is not woken", ctx do
      %{run: run, target: target} = waiting!(ctx)
      update!(target, %{title: "x"})
      assert {:ok, _} = Runs.cancel(ctx.scope, run.id)
      AutomationDrain.all()
      assert reload(run).state == :cancelled
      assert ran() == ["a"]
    end
  end

  describe "the resources that send events" do
    test "are the ones the app lists and those that name the capture themselves; no other", _ctx do
      for resource <- [Subject, Target], event <- ["created", "updated", "destroyed"], do: assert(EventSources.sends?(resource, event))
      for resource <- [AutomationFixture.Reminder, Enum], do: refute(EventSources.sends?(resource, "updated"))
      # One that names the change without `on:` sends no deletions.
      assert EventSources.sends?(Article, "updated")
      refute EventSources.sends?(Article, "destroyed")
      assert EventSources.listed?(Subject, [Target, Subject])
      refute EventSources.listed?(Subject, [Target])
      # a list that names the app's own module of before means the suite's
      assert EventSources.listed?(MovedSuites.Crm.Company, [Driftwood.Crm.Company])
      refute EventSources.listed?(MovedSuites.Crm.Person, [Driftwood.Crm.Company])
      assert_raise ArgumentError, ~r/event_resources/, fn -> EventSources.listed?(Subject, Enum.random([Subject])) end
      assert_raise ArgumentError, ~r/event_resources/, fn -> EventSources.listed?(Subject, ["Subject"]) end
    end

    test "a listed resource starts a workflow, once for each write", ctx do
      create!(ctx, %{resource_key: @subject_key, actions: [%{"kind" => "corpus_probe", "name" => "s"}]})
      Subject |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t"}, authorize?: false) |> Ash.create!()
      AutomationDrain.all()
      assert ran() == ["s"]
    end

    test "a wait for an event of a resource that sends none is refused at the save", ctx do
      assert {:error, [%{step: 2, reason: :resource_sends_no_events}]} = Steps.Validate.check(around(), "SamenCore.Support.AutomationFixture.Reminder")
      assert :ok = Steps.Validate.check(around(), @target_key)
      assert %{id: _} = create!(ctx, %{steps: around()})
    end

    test "a wait for the creation of a record that is there already is refused" do
      assert {:error, [%{step: 2, reason: :invalid_config}]} = Steps.Validate.shape(around("created"))
      for event <- ["updated", "destroyed"], do: assert(:ok = Steps.Validate.shape(around(event)))
    end

    test "the engine's own rows send none, whatever is listed", ctx do
      run = waiting!(ctx).run
      changeset = Ash.Changeset.for_update(run, :postpone, %{wake_at: in_seconds(60)}, authorize?: false)
      assert Samen.Automation.EventCapture.change(changeset, [], %{}).after_action == changeset.after_action
    end

    test "a write of many rows in one statement sends one event for each, with the names of the fields", ctx do
      create!(ctx, %{event: :updated, resource_key: inspect(Article), actions: []})
      ids = for title <- ["one", "two"], do: (Article |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: title}, authorize?: false) |> Ash.create!()).id
      many = fn strategy, title -> Article |> Ash.Query.filter(id in ^ids) |> Ash.bulk_update(:update, %{title: title}, strategy: strategy, authorize?: false, return_errors?: true) end
      sent = fn -> TestRepo.query!("DELETE FROM oban_jobs WHERE worker = 'Samen.Automation.DispatchWorker' RETURNING args").rows |> List.flatten() end

      for strategy <- [:atomic, :atomic_batches, :stream] do
        assert %{status: :success} = many.(strategy, "by #{strategy}")
        args = sent.()
        assert Enum.sort(Enum.map(args, & &1["record_id"])) == Enum.sort(ids)
        assert Enum.all?(args, &("title" in &1["changed"] and "body" not in &1["changed"] and &1["org_id"] == ctx.org))
      end

      create!(ctx, %{event: :destroyed, actions: []})
      targets = for _ <- 1..4, do: target!(ctx)
      sent.()

      for {strategy, targets} <- Enum.zip([:atomic, :stream], Enum.chunk_every(targets, 2)) do
        ids = Enum.map(targets, & &1.id)
        assert %{status: :success} = Target |> Ash.Query.filter(id in ^ids) |> Ash.bulk_destroy(:destroy, %{}, strategy: strategy, authorize?: false, return_errors?: true)
        assert Enum.sort(Enum.map(sent.(), &{&1["record_id"], &1["org_id"], &1["event"]})) == Enum.sort(Enum.map(ids, &{&1, ctx.org, "destroyed"}))
      end
    end

    test "a deletion sends its event although the row was read without its organisation", ctx do
      create!(ctx, %{event: :destroyed, actions: [%{"kind" => "corpus_probe", "name" => "d"}]})
      target = target!(ctx)
      row = Target |> Ash.Query.filter(id == ^target.id) |> Ash.read_one!(authorize?: false)
      assert is_struct(row.org_id, Ash.NotLoaded)
      destroy!(row)
      AutomationDrain.all()
      assert ran() == ["d"]
    end
  end

  describe "a start by hand on a record" do
    defp by_hand!(ctx), do: create!(ctx, %{trigger_kind: :manual, event: nil, actions: [%{"kind" => "corpus_probe", "name" => "m"}]})
    defp start(ctx, workflow, record_id, more \\ %{}), do: Samen.Automation.trigger_manual(Map.merge(%{workflow_id: workflow.id, org_id: ctx.org, record_id: record_id}, more), scope: ctx.scope)

    test "runs on the organisation's own record and keeps who started it", ctx do
      workflow = by_hand!(ctx)
      target = target!(ctx)
      assert {:ok, %{enqueued: true}} = start(ctx, workflow, target.id)
      AutomationDrain.all()
      assert ran() == ["m"]
      assert %{started_by: started_by, subject_ref: subject_ref} = run!(ctx)
      assert started_by == ctx.owner
      assert subject_ref == "samen:target:#{target.id}"
    end

    test "is refused for a record of another organisation, for none and for no id, and nothing is put in the queue", ctx do
      workflow = by_hand!(ctx)
      foreign = target!(someone())
      for id <- [foreign.id, Ash.UUID.generate(), "no id"], do: assert({:error, :record_not_found} = start(ctx, workflow, id))
      assert {:error, :record_not_found} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, record_id: foreign.id})
      assert TestRepo.query!("SELECT count(*) FROM oban_jobs").rows == [[0]]
    end

    test "is refused for a record the person may not read; without a person the organisation decides", ctx do
      urgent = Subject |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :urgent}, authorize?: false) |> Ash.create!()
      workflow = create!(ctx, %{trigger_kind: :manual, event: nil, resource_key: @subject_key, actions: []})
      member = someone(:member, ctx.org)
      assert {:error, :record_not_found} = start(member, workflow, urgent.id)
      assert {:ok, _} = start(ctx, workflow, urgent.id)
      assert {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, record_id: urgent.id})
    end

    test "is refused for a record of another kind than the workflow's, and for a workflow of another organisation", ctx do
      workflow = by_hand!(ctx)
      subject = target!(ctx, Subject)
      assert {:error, :wrong_resource} = start(ctx, workflow, subject.id, %{resource_key: @subject_key})
      other = someone()
      assert {:error, :workflow_not_found} = start(other, workflow, target!(other).id)
    end
  end

end
