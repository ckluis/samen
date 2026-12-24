defmodule Samen.Automation.WaitsTest do
  @moduledoc """
  Runs that wait for a time, are held while their workflow is stopped, and are cancelled (ADR-061 §6), and the limits on them.
  Real rows, the real `:step_due` scan and the real queues; every refusal has a control beside it.
  """
  use ExUnit.Case, async: false

  require Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Automation.{Advance, Breaker, Convert, Engine, Health, RunRecoveryWorker, Runs}
  alias Samen.Jobs.{Overdue, Triggers}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain, AutomationFixture}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Target, Transition, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @day 24 * 60 * 60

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

  defp probe(name), do: %{"kind" => "corpus_probe", "name" => name}
  defp step(key, kind, config, outcomes), do: %{"key" => key, "kind" => kind, "title" => nil, "config" => config, "outcomes" => for({k, to} <- outcomes, do: %{"key" => k, "label" => nil, "to" => to})}
  defp actions(key, to), do: step(key, "actions", %{"actions" => [probe(key)]}, [{"ok", to}, {"failed", "end_failed"}])
  defp wait(key, to, config \\ %{"mode" => "for", "minutes" => 60}), do: step(key, "wait", config, [{"done", to}])
  defp until(attribute), do: %{"mode" => "until", "attribute" => attribute}
  defp around(config \\ %{"mode" => "for", "minutes" => 60}), do: [actions("a", "w"), wait("w", "b", config), actions("b", "end")]

  # ── rows ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp create!(ctx, attrs) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "wf", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key}
    Workflow |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), authorize?: false) |> Ash.create!() |> reload()
  end

  defp reload(%resource{id: id}), do: resource |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp update!(row, attrs), do: row |> reload() |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()
  defp target!(ctx), do: Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
  defp fire!(ctx), do: ctx |> target!() |> tap(fn _ -> AutomationDrain.all() end)
  defp runs(ctx), do: Run |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  # The one run there is. Times are stored to the second, so no test asks for the newest.
  defp run!(ctx), do: ctx |> runs() |> then(fn [run] -> run end)
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)
  defp moves(run), do: Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.from_step, &1.outcome, &1.to_step, &1.cause})
  defp in_seconds(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
  defp near?(at, seconds), do: abs(DateTime.diff(at, in_seconds(seconds))) <= 5

  defp notices(org) do
    module = Application.get_env(:samen_core, Samen.Notifications.Engine)[:notification_module]
    module |> Ash.Query.filter(org_id == ^org) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.event_type, &1.recipient_id})
  end

  defp due!(run, late \\ 60), do: tap(run, &TestRepo.query!("UPDATE sar_run SET sar_wake_at = $1 WHERE sar_id = $2", [in_seconds(-late), Ecto.UUID.dump!(&1.id)]))
  defp dated!(target, seconds), do: TestRepo.query!("UPDATE sat_target SET sat_updated_at = $1 WHERE sat_id = $2", [in_seconds(seconds), Ecto.UUID.dump!(target.id)])

  # One minute of the clock: the real scan, the jobs it makes, and what those lead to.
  defp minute do
    for %{resource: Run, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), do: :ok = scheduler.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :automation_timers)
    AutomationDrain.all()
  end

  # A run that has done step `a` and waits at `w`.
  defp waiting!(ctx, steps \\ around()) do
    workflow = create!(ctx, %{steps: steps})
    target = fire!(ctx)
    %{workflow: workflow, target: target, run: ctx |> runs() |> Enum.find(&(&1.workflow_id == workflow.id))}
  end

  describe "a wait for a time" do
    test "leaves a row and no job, does nothing before its time, and goes on once after it", ctx do
      %{run: run} = waiting!(ctx)
      assert %{state: :waiting, current_step: "w", lease_until: nil} = run
      assert near?(run.wake_at, 3600)
      assert TestRepo.query!("SELECT count(*) FROM oban_jobs WHERE state IN ('available', 'scheduled')").rows == [[0]]

      minute()
      assert ran() == ["a"]
      due!(run)
      minute()
      minute()
      assert ran() == ["a", "b"]
      assert %{state: :succeeded, wake_at: nil} = run!(ctx)
      assert moves(run) == [{nil, "start", "a", :engine}, {"a", "ok", "w", :engine}, {"w", "done", "b", :clock}, {"b", "ok", nil, :engine}]
    end

    test "can be the first step and can lead to another wait or to the end", ctx do
      create!(ctx, %{steps: [wait("v", "w"), wait("w", "end")]})
      fire!(ctx)
      assert %{state: :waiting, current_step: "v"} = due!(run!(ctx))
      minute()
      assert %{state: :waiting, current_step: "w", wake_at: wake_at} = run!(ctx)
      assert near?(wake_at, 3600)
      due!(run!(ctx))
      minute()
      assert %{state: :succeeded} = run!(ctx)
    end

    test "the step after it still knows the event, the record, the depth and the workflows that led to it", ctx do
      %{run: run, target: target} = waiting!(ctx)
      other = Ash.UUID.generate()
      TestRepo.query!("UPDATE sar_run SET sar_depth = 2, sar_chain = $1 WHERE sar_id = $2", [[other], Ecto.UUID.dump!(run.id)])
      due!(run)
      assert :ok = Engine.wake(reload(run))
      [[args]] = TestRepo.query!("SELECT args FROM oban_jobs WHERE worker = 'Samen.Automation.StepWorker' AND state = 'available'").rows
      assert %{"event" => "created", "trigger_kind" => "resource_event", "resource_key" => @target_key, "depth" => 2, "chain" => [^other], "changed" => []} = args
      assert args["record_id"] == target.id
      assert args["org_id"] == ctx.org
      assert args["run_id"] == run.id
    end

    test "of a run by hand keeps its record, and of one without a record says manual", ctx do
      workflow = create!(ctx, %{steps: around(), trigger_kind: :manual, event: nil})
      target = target!(ctx)
      for more <- [%{record_id: target.id, resource_key: @target_key}, %{subject_ref: "samen:workflow:#{workflow.id}:manual"}],
          do: {:ok, _} = Samen.Automation.trigger_manual(Map.merge(%{workflow_id: workflow.id, org_id: ctx.org}, more))

      AutomationDrain.all()
      args = ctx |> runs() |> Enum.map(&(&1 |> Ash.load!([:org_id, :definition], authorize?: false) |> Samen.Automation.Envelope.of_run()))
      assert Enum.sort(Enum.map(args, & &1["record_id"])) == Enum.sort([nil, target.id])
      assert Enum.map(args, & &1["event"]) == ["manual", "manual"]
    end

    test "keeps the workflows that led to the run, so a workflow does not start itself after a wait", ctx do
      workflow = create!(ctx, %{steps: around()})
      chain = [Ash.UUID.generate()]
      run = Samen.Automation.RunRecord.open!(workflow, %{"org_id" => ctx.org, "event_id" => "e", "trigger_kind" => "manual", "chain" => chain})
      assert reload(run).chain == chain
    end
  end

  describe "a wait for a date of the record" do
    test "waits until that date; a date moved to later is waited for, and one that is past does not wait", ctx do
      workflow = create!(ctx, %{steps: around(until("updated_at"))})
      target = target!(ctx)
      dated!(target, 2 * @day)
      AutomationDrain.all()
      run = run!(ctx)
      assert near?(run.wake_at, 2 * @day)

      due!(run)
      dated!(target, 3 * @day)
      minute()
      assert %{state: :waiting, step_seq: 2, wake_at: wake_at} = run!(ctx)
      assert near?(wake_at, 3 * @day)

      dated!(target, -60)
      due!(run)
      minute()
      assert ran() == ["a", "b"]

      # A date long past is due now; it is not held as overdue.
      other = Map.merge(ctx, someone())
      update!(workflow, %{status: :paused})
      create!(other, %{steps: around(until("updated_at"))})
      dated!(target!(other), -30 * @day)
      AutomationDrain.all()
      minute()
      assert %{state: :succeeded} = run!(other)
    end

    test "a date more than a year away ends the run failed; one of a year is waited for", ctx do
      create!(ctx, %{steps: around(until("updated_at"))})
      dated!(target!(ctx), 366 * @day)
      dated!(target!(ctx), 365 * @day - 60)
      AutomationDrain.all()
      assert [{:failed, :invalid_at_attribute, 1}, {:waiting, nil, 1}] = ctx |> runs() |> Enum.map(&{&1.state, &1.error_kind, length(&1.outcome)}) |> Enum.sort()
    end

    test "a record that is gone when the time comes ends the run failed", ctx do
      %{run: run, target: target} = waiting!(ctx, around(until("updated_at")))
      TestRepo.query!("DELETE FROM sat_target WHERE sat_id = $1", [Ecto.UUID.dump!(target.id)])
      due!(run)
      minute()
      assert %{state: :failed, error_kind: :no_subject_record, wake_at: nil, open_key: nil} = run!(ctx)
    end

    test "a day begins at its first moment in UTC" do
      assert Engine.moment(~D[2030-05-01]) == ~U[2030-05-01 00:00:00Z]
      assert Engine.moment(~N[2030-05-01 10:00:00.5]) == ~U[2030-05-01 10:00:00Z]
      assert Engine.moment(~U[2030-05-01 10:00:00.5Z]) == ~U[2030-05-01 10:00:00Z]
      assert Engine.moment(nil) == nil
      assert Engine.moment("2030-05-01") == nil
    end
  end

  describe "a stopped workflow" do
    test "holds a wait that comes due and fires it once when it is started again, by each switch; an active one fires", ctx do
      operator = %Samen.OperatorPlane.Actor{id: Ash.UUID.generate(), operator_role: :operator_admin}

      switches = [
        {&update!(&1, %{status: :paused}), &update!(&1, %{status: :active})},
        {fn wf -> {:ok, _} = Health.kill(operator, ctx.org, wf.id) end, fn wf -> {:ok, _} = Health.rearm(operator, ctx.org, wf.id) end},
        {fn wf -> wf |> Ash.Changeset.for_update(:operator_kill, %{reason: :rate_tripped}, authorize?: false) |> Ash.update!() end,
         fn wf -> wf |> reload() |> Ash.Changeset.for_update(:rearm, %{}, scope: ctx.scope) |> Ash.update!() end}
      ]

      for {stop, start} <- switches do
        %{workflow: workflow, run: run} = waiting!(ctx)
        due!(run, 2 * 60)
        stop.(workflow)
        minute()
        minute()
        assert ran() == ["a"]
        assert %{state: :waiting, current_step: "w", held_at: %DateTime{}} = reload(run)

        # Held for days: it is due at its release, not overdue.
        due!(run, 3 * @day)
        start.(workflow)
        assert %{held_at: nil, wake_at: wake_at} = reload(run)
        assert near?(wake_at, 0)
        minute()
        minute()
        assert ran() == ["a", "b"]
        assert %{state: :succeeded} = reload(run)
        update!(workflow, %{status: :paused})
        Agent.update(Trace, fn _ -> [] end)
      end

      %{run: run} = waiting!(ctx)
      due!(run)
      minute()
      assert ran() == ["a", "b"]
    end

    test "leaves a wait whose time has not come alone, and its release does not hurry it", ctx do
      %{workflow: workflow, run: run} = waiting!(ctx)
      update!(workflow, %{status: :paused})
      minute()
      assert reload(run).held_at == nil
      update!(workflow, %{status: :active})
      assert reload(run).wake_at == run.wake_at

      TestRepo.query!("UPDATE sar_run SET sar_held_at = now()")
      assert {:ok, 1} = Runs.release(ctx.scope, workflow.id)
      assert %{held_at: nil, wake_at: wake_at} = reload(run)
      assert wake_at == run.wake_at
    end

    test "a release whose job cannot be stored leaves the run held; the next one gives it its job", ctx do
      workflow = create!(ctx, %{steps: [actions("a", "b"), actions("b", "end")]})
      target!(ctx)
      AutomationDrain.once()
      AutomationDrain.once()
      update!(workflow, %{status: :paused})
      AutomationDrain.all()
      TestRepo.query!("UPDATE awf_workflow SET awf_status = 'active'")
      assert %{state: :running, held_at: %DateTime{} = held_at} = run!(ctx)

      TestRepo.query!("CREATE FUNCTION pg_temp.no_job() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE check_violation USING CONSTRAINT = TG_ARGV[0]; END $$")
      # A constraint the job knows is an error it answers, one it does not know is an exception.
      for constraint <- ["priority_range", "unknown"] do
        TestRepo.query!("CREATE TRIGGER no_job BEFORE INSERT ON oban_jobs FOR EACH ROW EXECUTE FUNCTION pg_temp.no_job('#{constraint}')")
        assert capture_log(fn -> assert Runs.release(ctx.scope, workflow.id) == {:error, :unavailable} end) =~ "automation_run_release"
        assert run!(ctx).held_at == held_at
        TestRepo.query!("DROP TRIGGER no_job ON oban_jobs")
      end

      assert {:ok, 1} = Runs.release(ctx.scope, workflow.id)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
    end

    test "holds a run between two steps and gives its step a new job when it is started again; a save that starts nothing does not", ctx do
      workflow = create!(ctx, %{steps: [actions("a", "b"), actions("b", "end")]})
      target!(ctx)
      AutomationDrain.once()
      AutomationDrain.once()
      assert ran() == ["a"]
      update!(workflow, %{status: :paused})
      AutomationDrain.all()
      assert %{state: :running, current_step: "b", held_at: %DateTime{}} = run!(ctx)

      update!(workflow, %{name: "renamed"})
      AutomationDrain.all()
      assert ran() == ["a"]

      # A held run is not a lost one, however long it takes.
      TestRepo.query!("UPDATE sar_run SET sar_updated_at = now() - interval '9 days'")
      :ok = RunRecoveryWorker.perform(%Oban.Job{})
      assert %{state: :running} = run!(ctx)

      update!(workflow, %{status: :active})
      AutomationDrain.all()
      assert ran() == ["a", "b"]
      assert %{state: :succeeded} = run!(ctx)
    end

    test "that is started again at the moment a run is held does not leave it held", ctx do
      %{workflow: workflow, run: run} = waiting!(ctx)
      due!(run)
      update!(workflow, %{status: :paused})
      test = self()

      # The engine has just read the workflow as paused.
      :telemetry.attach(
        "start-again",
        [:samen_core, :test_repo, :query],
        fn _event, _measure, %{query: query}, _config ->
          if self() == test and query =~ ~s(FROM "awf_workflow") and Process.get(:started) == nil do
            Process.put(:started, true)
            TestRepo.query!("UPDATE awf_workflow SET awf_status = 'active'")
          end
        end,
        nil
      )

      assert :ok = Engine.wake(reload(run))
      :telemetry.detach("start-again")
      assert Process.get(:started)
      assert %{state: :waiting, held_at: nil} = reload(run)
      minute()
      assert ran() == ["a", "b"]
    end

    test "a run whose owner left is held, the admins hear it once, and a new owner lets it go on", ctx do
      %{workflow: workflow} = waiting!(ctx)
      fire!(ctx)
      for run <- runs(ctx), do: due!(run)
      next = someone(:admin, ctx.org)
      AgentMembershipFixture.reset()
      AgentMembershipFixture.register(next.owner, ctx.org, :admin)
      minute()
      assert ran() == ["a", "a"]
      assert [%{state: :running, held_at: %DateTime{}}, %{state: :running, held_at: %DateTime{}}] = runs(ctx)
      assert notices(ctx.org) == [{"workflow_owner_left", ctx.owner}]

      update!(workflow, %{owner_id: next.owner})
      AutomationDrain.all()
      assert Enum.sort(ran()) == ["a", "a", "b", "b"]
    end

    test "a workflow that was deleted ends a wait that comes due", ctx do
      %{run: run} = waiting!(ctx)
      due!(run)
      TestRepo.query!("DELETE FROM awf_workflow")
      minute()
      assert %{state: :failed, error_kind: :killed} = run!(ctx)
    end
  end

  describe "a cancel" do
    test "and a timer that saw the same run: the first one wins, both ways", ctx do
      %{run: run} = waiting!(ctx)
      due!(run)
      seen = reload(run)
      assert {:ok, %{state: :cancelled, open_key: nil, wake_at: nil}} = Runs.cancel(ctx.scope, run.id)
      assert {:error, :stale_step} = Advance.take(seen, seen.step_seq, "done", :clock, next_job: fn _ -> nil end)
      assert :ok = Engine.wake(seen)
      AutomationDrain.all()
      assert ran() == ["a"]
      assert {"w", "cancel", nil, :click} = List.last(moves(run))

      %{run: run} = waiting!(Map.merge(ctx, someone()))
      due!(run)
      seen = reload(run)
      assert :ok = Engine.wake(seen)
      assert {:error, :stale_step} = Advance.cancel(seen, seen.step_seq)
      assert %{state: :running, current_step: "b"} = reload(run)
    end

    test "of a step that is running lets it finish and starts nothing after it", ctx do
      create!(ctx, %{steps: [actions("a", "b"), actions("b", "end")]})
      target!(ctx)
      AutomationDrain.once()
      AutomationDrain.once()
      run = run!(ctx)
      assert ran() == ["a"]
      {:ok, begun} = Samen.Automation.RunRecord.begin_step(run, in_seconds(600))
      assert {:ok, %{state: :cancelled}} = Runs.cancel(ctx.scope, run.id)
      assert {:error, :stale_step} = Advance.take(begun, begun.step_seq, "ok", :engine, next_job: fn _ -> raise "started" end)
      AutomationDrain.all()
      assert ran() == ["a"]
      assert %{state: :cancelled} = run!(ctx)
    end

    test "is for who may change the workflow: not a member, not another organisation, and not twice", ctx do
      %{run: run, workflow: workflow} = waiting!(ctx)
      member = someone(:member, ctx.org)
      assert Runs.cancel(member.scope, run.id) == {:error, :forbidden}
      assert Runs.cancel(someone().scope, run.id) == {:error, :not_found}
      assert Runs.cancel_all(member.scope, workflow.id) == {:error, :forbidden}
      assert Runs.release(member.scope, workflow.id) == {:error, :forbidden}
      assert Runs.cancel(ctx.scope, "not-an-id") == {:error, :not_found}
      assert {:error, %Ash.Error.Invalid{}} = run |> Ash.Changeset.for_update(:release, %{}, authorize?: false) |> Ash.update()
      assert %{state: :waiting} = reload(run)

      assert {:ok, _} = Runs.cancel(ctx.scope, run.id)
      assert Runs.cancel(ctx.scope, run.id) == {:error, :finished}
      %{actor_id: actor} = Transition |> Ash.Query.filter(run_id == ^run.id and outcome == "cancel") |> Ash.read_one!(authorize?: false)
      assert actor == ctx.owner
    end

    test "of all runs of a workflow leaves the runs of another alone, and then the workflow can be deleted", ctx do
      %{workflow: workflow} = waiting!(ctx)
      fire!(ctx)
      update!(workflow, %{status: :paused})
      %{run: other} = waiting!(ctx)

      assert {:error, error} = workflow |> reload() |> Ash.destroy(scope: ctx.scope)
      assert Exception.message(error) =~ "2 open run(s)"
      assert {:ok, 2} = Runs.cancel_all(ctx.scope, workflow.id)
      assert %{state: :waiting} = reload(other)
      assert :ok = workflow |> reload() |> Ash.destroy(scope: ctx.scope)
      assert reload(workflow) == nil
    end
  end

  describe "the limits" do
    defp open!(ctx, workflow_id, n) do
      TestRepo.query!(
        "INSERT INTO sar_run (sar_id, sar_org_id, sar_workflow_id, sar_dispatch_key, sar_state, sar_inserted_at, sar_updated_at) " <>
          "SELECT gen_random_uuid(), $1, $2, gen_random_uuid()::text, 'waiting', now() - interval '1 hour', now() FROM generate_series(1, $3)",
        [Ecto.UUID.dump!(ctx.org), Ecto.UUID.dump!(workflow_id), n]
      )
    end

    defp newest(ctx), do: Run |> Ash.Query.filter(org_id == ^ctx.org and inserted_at > ago(10, :minute)) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.state, &1.error_kind}) |> Enum.sort()

    test "run 1,000 of a workflow is taken and run 1,001 is skipped with its reason", ctx do
      workflow = create!(ctx, %{steps: around()})
      open!(ctx, workflow.id, 999)
      fire!(ctx)
      assert newest(ctx) == [waiting: nil]
      fire!(ctx)
      assert newest(ctx) == [skipped: :too_many_open_runs, waiting: nil]
      assert ran() == ["a"]
    end

    test "run 10,000 of an organisation is taken and run 10,001 is skipped; one of another organisation is not", ctx do
      create!(ctx, %{steps: around()})
      open!(ctx, Ash.UUID.generate(), 9_999)
      fire!(ctx)
      assert newest(ctx) == [waiting: nil]
      fire!(ctx)
      assert newest(ctx) == [skipped: :too_many_open_runs, waiting: nil]

      other = someone()
      create!(other, %{steps: around()})
      fire!(other)
      assert newest(other) == [waiting: nil]
    end

    test "a second event of a record whose run is open is skipped; the next one after its end is not, and without a wait each runs", ctx do
      %{run: run, target: target, workflow: workflow} = waiting!(ctx)
      again = fn workflow -> {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, record_id: target.id, resource_key: @target_key}) end
      again.(workflow)
      AutomationDrain.all()
      assert newest(ctx) == [skipped: :already_open, waiting: nil]
      assert %{state: :waiting} = reload(run)

      {:ok, _} = Runs.cancel(ctx.scope, run.id)
      again.(workflow)
      AutomationDrain.all()
      assert Enum.count(newest(ctx), &(&1 == {:waiting, nil})) == 1

      update!(workflow, %{status: :paused})
      Agent.update(Trace, fn _ -> [] end)
      simple = create!(ctx, %{steps: [actions("one", "end")]})
      for _ <- 1..2, do: again.(simple)
      AutomationDrain.all()
      assert ran() == ["one", "one"]
    end

    test "a run that has made 200 moves and is not at its end fails; move 200 to the end succeeds", ctx do
      loop = [wait("w", "c"), step("c", "condition", %{"conditions" => [%{"attribute" => "priority", "op" => "eq", "values" => ["high"]}]}, [{"true", "w"}, {"false", "end"}])]

      for {seq, step, outcome, expected} <- [
            {198, "w", "done", {:running, nil}},
            {199, "w", "done", {:failed, :too_many_moves}},
            {199, "c", "false", {:succeeded, nil}}
          ] do
        ctx = Map.merge(ctx, someone())
        %{run: run} = waiting!(ctx, loop)
        state = if step == "w", do: "waiting", else: "running"
        TestRepo.query!("UPDATE sar_run SET sar_step_seq = $1, sar_current_step = $2, sar_state = $3 WHERE sar_id = $4", [seq, step, state, Ecto.UUID.dump!(run.id)])
        {:ok, moved} = Advance.take(reload(run), seq, outcome, :clock, next_job: fn _ -> nil end)
        assert {moved.state, moved.error_kind} == expected
      end
    end

    test "a host without a run log runs no workflow that waits, and runs one that does not", ctx do
      create!(ctx, %{steps: around()})
      Application.put_env(:samen_core, Samen.Automation, Keyword.delete(Application.get_env(:samen_core, Samen.Automation), :run_module))
      fire!(ctx)
      assert ran() == []
      create!(ctx, %{steps: [actions("one", "end")]})
      fire!(ctx)
      assert ran() == ["one"]
    end
  end

  describe "a wait more than a day past its time" do
    test "is held as overdue; released it goes on, dropped it is cancelled with its history", ctx do
      %{run: first} = waiting!(ctx)
      fire!(ctx)
      second = ctx |> runs() |> Enum.find(&(&1.id != first.id))
      for run <- [first, second], do: due!(run, 7 * @day)
      minute()
      assert ran() == ["a", "a"]
      assert Enum.sort(Enum.map(Overdue.held(Run), & &1.id)) == Enum.sort([first.id, second.id])

      assert {:ok, 1} = Overdue.release(Run, [first.id])
      assert {:ok, 1} = Overdue.drop(Run, [second.id])
      minute()
      assert ran() == ["a", "a", "b"]
      assert %{state: :cancelled, open_key: nil} = reload(second)
      assert {"w", "cancel", nil, :click} = List.last(moves(second))
    end
  end

  test "a run parked for the release before is held after the way forward, and starting its workflow lets it go", ctx do
    %{run: run, workflow: workflow} = waiting!(ctx)
    {:ok, %{pauses: [_], parks: 1}} = Convert.back()
    {:ok, %{restored: 1}} = Convert.convert()
    due!(run)
    minute()
    assert ran() == ["a"]
    update!(workflow, %{status: :active})
    minute()
    assert ran() == ["a", "b"]
  end

  test "so is a run that was held between two steps, and the release before finds none that it would end as lost", ctx do
    workflow = create!(ctx, %{steps: [actions("a", "b"), actions("b", "end")]})
    target!(ctx)
    AutomationDrain.once()
    AutomationDrain.once()
    update!(workflow, %{status: :paused})
    AutomationDrain.all()

    assert {:ok, %{parks: 1, at_work: 0}} = Convert.back()
    assert %{state: :skipped, parked_state: :running, current_step: "b"} = run!(ctx)
    assert {:ok, 1} = Runs.count_open(workflow.id)
    assert {:ok, %{restored: 1}} = Convert.convert()
    assert %{state: :running, held_at: %DateTime{}} = run!(ctx)
    update!(workflow, %{status: :active})
    AutomationDrain.all()
    assert ran() == ["a", "b"]
  end

  describe "the rate breaker" do
    test "tells the admins, and an admin starts the workflow again; a member does not, and nobody undoes the operator's stop", ctx do
      workflow = create!(ctx, %{steps: around()})
      Application.put_env(:samen_core, :automation_rate_limit, 1)
      on_exit(fn -> Application.delete_env(:samen_core, :automation_rate_limit) end)
      for n <- 1..2, do: Samen.Automation.RunRecord.open!(workflow, %{"org_id" => ctx.org, "event_id" => "#{n}", "trigger_kind" => "manual"})
      :ok = Breaker.check!(workflow)
      :ok = Breaker.check!(reload(workflow))
      assert notices(ctx.org) == [{"workflow_rate_tripped", ctx.owner}]

      rearm = fn scope -> workflow |> reload() |> Ash.Changeset.for_update(:rearm, %{}, scope: scope) |> Ash.update() end
      assert {:error, %Ash.Error.Forbidden{}} = rearm.(someone(:member, ctx.org).scope)
      assert {:error, %Ash.Error.Forbidden{}} = rearm.(someone().scope)
      assert %{disabled_reason: :rate_tripped} = reload(workflow)
      assert {:ok, _} = rearm.(ctx.scope)
      assert %{disabled_by_operator_at: nil, disabled_reason: nil} = reload(workflow)
      assert %{actor_id: actor} = TestRepo |> Samen.AuditEvent.for_subject(workflow.id) |> Enum.find(&(&1.detail == "automation.workflow.rearm"))
      assert actor == ctx.owner

      workflow |> reload() |> Ash.Changeset.for_update(:operator_kill, %{}, authorize?: false) |> Ash.update!()
      assert {:error, error} = rearm.(ctx.scope)
      assert Exception.message(error) =~ "was not stopped for starting too many runs"
      assert %{disabled_reason: :operator} = reload(workflow)
    end
  end

  test "no actor runs the scan's actions or writes a run", ctx do
    %{run: run} = waiting!(ctx)
    owner = Samen.Scope.new(%{id: ctx.owner, org_id: ctx.org, role: :owner})
    for action <- [:wake, :hold, :release, :postpone, :release_held, :drop_held], do: refute(run |> Ash.Changeset.for_update(action, %{}, scope: owner) |> Ash.can?(owner.actor))
    assert {:error, %Ash.Error.Forbidden{}} = Run |> Ash.Query.for_read(:due_scan, %{}, scope: owner) |> Ash.read(scope: owner)
    assert {:ok, [_]} = Run |> Ash.read(scope: owner)
  end

  test "a run that could not be moved stays due and is tried again", ctx do
    %{run: run} = waiting!(ctx)
    due!(run)
    TestRepo.query!("CREATE FUNCTION no_move() RETURNS TRIGGER LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no'; END $$")
    TestRepo.query!("CREATE TRIGGER no_move BEFORE INSERT ON #{AshPostgres.DataLayer.Info.table(Transition)} FOR EACH ROW EXECUTE FUNCTION no_move()")
    log = capture_log(fn -> assert {:error, :unavailable} = Engine.wake(reload(run)) end)
    assert log =~ "automation_run_advance"
    assert %{state: :waiting, step_seq: 2} = reload(run)
    TestRepo.query!("DROP TRIGGER no_move ON #{AshPostgres.DataLayer.Info.table(Transition)}")
    minute()
    assert ran() == ["a", "b"]
  end
end
