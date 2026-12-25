defmodule Samen.Automation.EngineStepsTest do
  @moduledoc """
  The engine that runs steps (ADR-061 §5): a run of several steps, what a step job may do when it is delivered again, what a
  save stores, and what each release does with the other's rows and jobs while an upgrade replaces one with the other.
  """
  use ExUnit.Case, async: false

  require Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Automation.{Advance, Definition, DispatchWorker, RunRecord, RunRecoveryWorker, SavedCheck, StepWorker, Steps}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain, AutomationReleaseBefore}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Target, Transition, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @mirror [%{"kind" => "steps"}]

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    [org, owner] = [Ash.UUID.generate(), Ash.UUID.generate()]
    AgentMembershipFixture.register(owner, org, :admin)
    %{org: org, owner: owner}
  end

  defp probe(name, more \\ %{}), do: Map.merge(%{"kind" => "corpus_probe", "name" => name}, more)

  defp actions(key, actions, ok, failed \\ "end_failed") do
    %{"key" => key, "kind" => "actions", "title" => nil, "config" => %{"actions" => actions}, "outcomes" => [to("ok", ok), to("failed", failed)]}
  end

  defp condition(key, conditions, yes, no),
    do: %{"key" => key, "kind" => "condition", "title" => nil, "config" => %{"conditions" => conditions}, "outcomes" => [to("true", yes), to("false", no)]}

  defp to(key, to), do: %{"key" => key, "label" => nil, "to" => to}
  defp priority(value), do: [%{"attribute" => "priority", "op" => "eq", "values" => [value]}]

  defp changeset(ctx, attrs) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "wf", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key}
    Ash.Changeset.for_create(Workflow, :create, Map.merge(base, attrs), authorize?: false)
  end

  defp create!(ctx, attrs), do: ctx |> changeset(attrs) |> Ash.create!() |> reload()
  defp reload(%{id: id}), do: Workflow |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp update(workflow, attrs), do: workflow |> reload() |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()
  defp update!(workflow, attrs), do: workflow |> update(attrs) |> elem(1) |> reload()

  # What a node of the release before writes: the flat fields, and nothing beside them.
  defp saved_by_the_release_before!(workflow, column, value),
    do: TestRepo.query!("UPDATE awf_workflow SET #{column} = $1 WHERE awf_id = $2", [value, Ecto.UUID.dump!(workflow.id)])

  defp fire!(ctx, priority \\ :high) do
    Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: priority}, authorize?: false) |> Ash.create!()
  end

  defp run!(ctx), do: ctx |> runs() |> then(fn [run] -> run end)
  defp runs(ctx), do: Run |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)
  defp moves(run), do: Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false) |> Enum.map(&{&1.from_step, &1.outcome, &1.to_step, &1.to_state})
  defp job(args, attempt \\ 1), do: %Oban.Job{args: args, attempt: attempt, max_attempts: 3}

  defp queued do
    %{rows: rows} = TestRepo.query!("SELECT args FROM oban_jobs WHERE worker = 'Samen.Automation.StepWorker' AND state = 'available' ORDER BY id")
    List.flatten(rows)
  end

  # The run has done step a; the job of step b is in the queue.
  defp between_steps!(ctx, steps \\ nil) do
    workflow = create!(ctx, %{steps: steps || [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]})
    fire!(ctx)
    AutomationDrain.once()
    AutomationDrain.once()
    assert ran() == ["a"]
    [args] = queued()
    %{workflow: workflow, args: args, run: run!(ctx)}
  end

  describe "a run of several steps" do
    test "takes the way its outcomes lead, one job for each step, and records every move", ctx do
      create!(ctx, %{
        steps: [
          condition("urgent", priority("high"), "tell", "end"),
          actions("tell", [probe("tell"), probe("breaks", %{"answer" => "error"})], "end", "repair"),
          actions("repair", [probe("repair")], "end")
        ]
      })

      fire!(ctx)
      capture_log(fn -> AutomationDrain.all() end)

      run = run!(ctx)
      assert %{state: :succeeded, current_step: nil, step_seq: 4, lease_until: nil} = run
      assert moves(run) == [{nil, "start", "urgent", :running}, {"urgent", "true", "tell", :running}, {"tell", "failed", "repair", :running}, {"repair", "ok", nil, :succeeded}]
      # Undo stays inside the step, and what each step did is on the run.
      assert Trace.all() == [{:run, "tell", 0}, {:run, "breaks", 1}, {:undo, "tell", "tell"}, {:run, "repair", 0}]
      assert Enum.map(run.outcome, & &1["status"]) == ["failed", "succeeded"]
    end

    test "goes the other way when the condition does not hold", ctx do
      create!(ctx, %{steps: [condition("urgent", priority("high"), "tell", "end"), actions("tell", [probe("tell")], "end")]})
      fire!(ctx, :low)
      AutomationDrain.all()
      assert ran() == []
      assert %{state: :succeeded} = run = run!(ctx)
      assert [_start, {"urgent", "false", nil, :succeeded}] = moves(run)
    end

    test "a condition step is judged on the record as it is then", ctx do
      steps = [actions("a", [probe("a")], "check"), condition("check", priority("high"), "b", "end"), actions("b", [probe("b")], "end")]
      %{args: args} = between_steps!(ctx, steps)
      TestRepo.query!("UPDATE sat_target SET sat_priority = 'low' WHERE sat_id = $1", [Ecto.UUID.dump!(args["record_id"])])
      AutomationDrain.all()
      assert ran() == ["a"]
      assert run!(ctx).state == :succeeded
    end

    test "a failed step undoes its finished actions, the last one first, and no action of an earlier step", ctx do
      breaks = probe("breaks", %{"answer" => "error"})
      create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [probe("b1"), probe("b2"), breaks], "end")]})
      fire!(ctx)
      capture_log(fn -> AutomationDrain.all() end)
      assert for({:undo, name, _token} <- Trace.all(), do: name) == ["b2", "b1"]
      assert run!(ctx).state == :failed
    end

    test "each step's messages have ids of their own; those of the first step are what they always were", ctx do
      hook = %{"kind" => "webhook", "url" => "https://hooks.example.test/in"}
      email = %{"kind" => "send_email", "to" => "owner", "template_key" => "welcome"}
      create!(ctx, %{steps: [actions("a", [hook, email], "b"), actions("b", [hook, email], "end")]})
      fire!(ctx)
      AutomationDrain.all()

      ids = for {_url, body, _headers} <- Samen.Automation.Actions.WebhookHttpAdapter.Test.calls(), do: Jason.decode!(body)["delivery_id"]
      %{rows: [[args]]} = TestRepo.query!("SELECT args FROM oban_jobs WHERE worker = 'Samen.Automation.StepWorker' AND NOT args ? 'run_id'")
      first = :crypto.hash(:sha256, "#{args["workflow_id"]}:#{args["event_id"]}") |> Base.encode16(case: :lower)
      assert [^first, second] = ids
      refute second == first
      emails = for {:email, id, _to} <- Trace.all(), do: id
      assert length(emails) == 2 and Enum.uniq(emails) == emails
    end

    test "a webhook of a later step is sent once, to the address of the workflow", ctx do
      url = "https://hooks.example.test/in/" <> Ash.UUID.generate()
      create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [%{"kind" => "webhook", "url" => url, "include" => []}], "end")]})
      fire!(ctx)
      AutomationDrain.all()

      assert [{^url, _body, _headers}] = Samen.Automation.Actions.WebhookHttpAdapter.Test.calls()
      assert %{state: :succeeded, definition: definition} = run!(ctx)
      digest = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)
      assert [%{"kind" => "webhook", "url_host" => "hooks.example.test", "url_digest" => digest, "include" => []}] == List.last(definition["steps"])["config"]["actions"]
      for {table, row} <- [{"oban_jobs", "args"}, {"sar_run", "sar_run"}], do: assert(TestRepo.query!("SELECT count(*) FROM #{table} WHERE #{row}::text LIKE $1", ["%#{url}%"]).rows == [[0]])
      # The control of that search: the workflow itself has the address.
      assert TestRepo.query!("SELECT count(*) FROM awf_workflow WHERE awf_workflow::text LIKE $1", ["%#{url}%"]).rows == [[1]]
    end

    test "a webhook step of a workflow that was changed meanwhile fails with its own error kind", ctx do
      [first, second] = for name <- ["one", "two"], do: "https://hooks.example.test/" <> name
      steps = fn url -> [actions("a", [probe("a")], "b"), actions("b", [%{"kind" => "webhook", "url" => url}], "end")] end
      %{workflow: workflow} = between_steps!(ctx, steps.(first))
      update!(workflow, %{steps: steps.(second)})
      capture_log(fn -> AutomationDrain.all() end)
      assert Samen.Automation.Actions.WebhookHttpAdapter.Test.calls() == []
      assert %{state: :failed, error_kind: :webhook_address_gone} = run!(ctx)
    end

    test "a webhook step an earlier release pinned is followed as it stands", ctx do
      url = "https://hooks.example.test/pinned"
      %{run: run} = between_steps!(ctx, [actions("a", [probe("a")], "b"), actions("b", [%{"kind" => "webhook", "url" => url}], "end")])
      definition = put_in(run.definition || run!(ctx).definition, ["steps", Access.at(1), "config", "actions"], [%{"kind" => "webhook", "url" => url}])
      TestRepo.query!("UPDATE sar_run SET sar_definition = $1", [definition])
      TestRepo.query!("UPDATE awf_workflow SET awf_steps = NULL, awf_actions = '[]'")
      AutomationDrain.all()
      assert [{^url, _body, _headers}] = Samen.Automation.Actions.WebhookHttpAdapter.Test.calls()
    end

    test "the definition it follows is the one it started with", ctx do
      %{workflow: workflow} = between_steps!(ctx)
      update!(workflow, %{steps: [actions("a", [probe("new a")], "b"), actions("b", [probe("new b")], "end")]})
      AutomationDrain.all()
      assert ran() == ["a", "b"]
    end

    test "does not go on when the workflow was stopped or its owner lost their membership; it goes on otherwise", ctx do
      for {stop, state, reason} <- [
            {fn %{workflow: workflow} -> update!(workflow, %{status: :paused}) end, :running, nil},
            {fn _ -> AgentMembershipFixture.reset() end, :running, nil},
            {fn %{workflow: workflow} -> TestRepo.query!("DELETE FROM awf_workflow WHERE awf_id = $1", [Ecto.UUID.dump!(workflow.id)]) end, :failed, :killed}
          ] do
        ctx = %{ctx | org: Ash.UUID.generate()}
        AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
        between = between_steps!(ctx)
        stop.(between)
        AutomationDrain.all()
        assert ran() == ["a"]
        # What the first step did stays on the run. It is held while it may still go on, and ended when its workflow is gone.
        assert %{state: ^state, error_kind: ^reason, outcome: [%{"status" => "succeeded"}], held_at: held_at} = run!(ctx)
        assert is_nil(held_at) == (state == :failed)
        Agent.update(Trace, fn _ -> [] end)
      end

      ctx = %{ctx | org: Ash.UUID.generate()}
      AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
      between_steps!(ctx)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
    end
  end

  describe "a condition step" do
    defp judged(ctx, conditions, args) do
      ctx = %{ctx | org: Ash.UUID.generate()}
      AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
      workflow = create!(ctx, %{event: :destroyed, steps: [condition("check", priority("high"), "a", "end"), actions("a", [probe("a")], "end")]})
      # As a definition pinned by a release that knew other operators may hold.
      workflow = %{workflow | steps: [condition("check", conditions, "a", "end"), actions("a", [probe("a")], "end")]}
      envelope = %{"org_id" => ctx.org, "workflow_id" => workflow.id, "event_id" => Ash.UUID.generate(), "trigger_kind" => "resource_event", "resource_key" => @target_key}
      assert :ok = envelope |> Map.merge(args) |> Definition.put_pin(workflow) |> job() |> StepWorker.perform()
      AutomationDrain.all()
      %{state: state, error_kind: error_kind} = run!(ctx)
      {state, error_kind, Trace.all() |> length() |> tap(fn _ -> Agent.update(Trace, fn _ -> [] end) end)}
    end

    test "is not judged on values of a record that was destroyed; it is on what the event says and on a record that is there", ctx do
      gone = %{"event" => "destroyed", "record_id" => Ash.UUID.generate(), "changed" => ["priority"]}
      assert judged(ctx, priority("high"), gone) == {:failed, :no_subject_record, 0}
      assert judged(ctx, [%{"attribute" => "priority", "op" => "changed"}], gone) == {:succeeded, nil, 1}
    end

    test "of an event that has no record and is no destroy is judged", ctx do
      assert judged(ctx, priority("high"), %{"event" => "manual"}) == {:succeeded, nil, 0}
    end

    test "that cannot be read ends the run failed; one that can is judged", ctx do
      assert judged(ctx, [%{"attribute" => "priority", "op" => "resembles"}], %{"event" => "manual"}) == {:failed, :invalid_conditions, 0}
      assert judged(ctx, [%{"attribute" => "priority", "op" => "is_nil"}], %{"event" => "manual"}) == {:succeeded, nil, 1}
    end

    test "of a destroyed record that is still there is judged on its values", ctx do
      create!(ctx, %{event: :destroyed, steps: [condition("check", priority("high"), "a", "end"), actions("a", [probe("a")], "end")]})
      target = fire!(ctx)
      [workflow] = Workflow |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
      args = %{"org_id" => ctx.org, "workflow_id" => workflow.id, "event_id" => Ash.UUID.generate(), "trigger_kind" => "resource_event", "event" => "destroyed", "resource_key" => @target_key, "record_id" => target.id}
      assert :ok = args |> Definition.put_pin(workflow) |> job() |> StepWorker.perform()
      AutomationDrain.all()
      assert ran() == ["a"]
    end
  end

  test "a workflow of several steps that starts too many runs is stopped at the start of the one over the limit, before its next step", ctx do
    before = Application.get_env(:samen_core, :automation_rate_limit)
    Application.put_env(:samen_core, :automation_rate_limit, 2)
    on_exit(fn -> if before, do: Application.put_env(:samen_core, :automation_rate_limit, before), else: Application.delete_env(:samen_core, :automation_rate_limit) end)

    workflow = create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [probe("b", %{"answer" => "error"})], "end")]})
    start = fn ->
      args = %{"org_id" => ctx.org, "workflow_id" => workflow.id, "event_id" => Ash.UUID.generate(), "trigger_kind" => "manual", "event" => "manual"}
      assert :ok = args |> Definition.put_pin(workflow) |> job() |> StepWorker.perform()
    end

    for _ <- 1..2, do: start.()
    assert %{status: :active, disabled_by_operator_at: nil} = reload(workflow)
    start.()
    assert %{disabled_reason: :rate_tripped} = reload(workflow)
    # No run is at its second step yet.
    assert ran() == ["a", "a", "a"]
  end

  test "a job that names no workflow or no organisation does nothing and says so", ctx do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    workflow = create!(ctx, %{actions: [probe("a")]})
    args = Definition.put_pin(%{"org_id" => ctx.org, "workflow_id" => workflow.id, "event_id" => "event-1", "trigger_kind" => "manual"}, workflow)

    for missing <- ["org_id", "workflow_id"] do
      log = capture_log([level: :debug], fn -> assert :ok = StepWorker.perform(job(Map.delete(args, missing))) end)
      assert log =~ "skipped: no_workflow_id"
    end

    assert ran() == []
    assert :ok = StepWorker.perform(job(args))
    assert ran() == ["a"]
  end

  describe "a step job that is delivered again" do
    test "at the first step ends the run when its own earlier attempt had begun it, and leaves a run that has moved on", ctx do
      workflow = create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]})
      fire!(ctx)
      AutomationDrain.once()
      [args] = queued()
      run = RunRecord.open!(workflow, args)
      assert {:ok, %{step_seq: 1}} = Advance.take(run, 0, Advance.start(), :engine, next_job: fn _ -> nil end, waits: %{lease_until: DateTime.add(DateTime.utc_now(), 60)})

      assert :ok = StepWorker.perform(job(args))
      assert run!(ctx).state == :running
      capture_log(fn -> assert :ok = StepWorker.perform(job(args, 2)) end)
      assert %{state: :failed, error_kind: :internal_error} = run!(ctx)
      assert ran() == []

      ctx = %{ctx | org: Ash.UUID.generate()}
      AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
      TestRepo.query!("DELETE FROM oban_jobs")
      between_steps!(ctx)
      %{rows: [[first]]} = TestRepo.query!("SELECT args FROM oban_jobs WHERE worker = 'Samen.Automation.StepWorker' AND NOT args ? 'run_id'")
      assert :ok = StepWorker.perform(job(first, 2))
      assert %{state: :running, step_seq: 2} = run!(ctx)
      assert ran() == ["a"]
    end

    test "repeats nothing once the step has begun: the run ends failed", ctx do
      %{args: args, run: run} = between_steps!(ctx)
      {:ok, _begun} = RunRecord.begin_step(run, DateTime.add(DateTime.utc_now(), 60))

      # Another job at the same step leaves it alone; the job's own later attempt ends the run.
      assert :ok = StepWorker.perform(job(args))
      assert run!(ctx).state == :running
      capture_log(fn -> assert :ok = StepWorker.perform(job(args, 2)) end)
      assert ran() == ["a"]
      assert %{state: :failed, error_kind: :internal_error} = run!(ctx)
    end

    test "of two jobs that saw the step waiting, one begins it", ctx do
      %{run: run} = between_steps!(ctx)
      later = DateTime.add(DateTime.utc_now(), 60)
      assert {:ok, %{lease_until: %DateTime{}}} = RunRecord.begin_step(run, later)
      assert {:error, :already_started} = RunRecord.begin_step(run, later)
    end

    test "after the run has moved on, does nothing", ctx do
      %{args: args} = between_steps!(ctx)
      assert :ok = StepWorker.perform(job(args))
      assert :ok = StepWorker.perform(job(args, 2))
      assert ran() == ["a", "b"]
      assert run!(ctx).state == :succeeded
    end

    test "after a failed read, runs the step; the last attempt ends the run", ctx do
      %{args: args} = between_steps!(ctx)
      unreadable = fn attempt ->
        TestRepo.query!("ALTER TABLE sat_target RENAME TO sat_target_away")
        capture_log(fn -> send(self(), StepWorker.perform(job(args, attempt))) end)
        TestRepo.query!("ALTER TABLE sat_target_away RENAME TO sat_target")
        receive do: (answer -> answer)
      end

      assert unreadable.(1) == {:error, :unavailable}
      assert run!(ctx).state == :running
      assert :ok = StepWorker.perform(job(args, 2))
      assert ran() == ["a", "b"]

      ctx = %{ctx | org: Ash.UUID.generate()}
      AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
      Agent.update(Trace, fn _ -> [] end)
      %{args: args} = between_steps!(ctx)
      TestRepo.query!("ALTER TABLE sat_target RENAME TO sat_target_away")
      capture_log(fn -> assert :ok = StepWorker.perform(job(args, 3)) end)
      TestRepo.query!("ALTER TABLE sat_target_away RENAME TO sat_target")
      assert ran() == ["a"]
      assert %{state: :failed, error_kind: :internal_error} = run!(ctx)
    end

    test "naming another organisation finds no run", ctx do
      %{args: args} = between_steps!(ctx)
      assert :ok = StepWorker.perform(job(%{args | "org_id" => Ash.UUID.generate()}))
      assert ran() == ["a"]
      assert :ok = StepWorker.perform(job(args))
      assert ran() == ["a", "b"]
    end
  end

  describe "the recovery of lost runs" do
    defp age!(run, columns) do
      for {column, seconds} <- columns do
        TestRepo.query!("UPDATE sar_run SET #{column} = $1 WHERE sar_id = $2", [DateTime.add(DateTime.utc_now(), seconds) |> DateTime.to_naive() |> NaiveDateTime.truncate(:second), Ecto.UUID.dump!(run.id)])
      end
    end

    test "judges the step, not the age of the run", ctx do
      %{run: run} = between_steps!(ctx)
      recover = fn -> capture_log(fn -> RunRecoveryWorker.perform(job(%{})) end) && run!(ctx).state end

      # A run that started long ago and whose step is at work, or waits in the queue, is not lost.
      age!(run, sar_started_at: -1_000_000, sar_lease_until: 60)
      assert recover.() == :running
      TestRepo.query!("UPDATE sar_run SET sar_lease_until = NULL")
      age!(run, sar_updated_at: -60_000)
      assert recover.() == :running

      # One that no job has begun for a day is, and so is one whose lease has passed.
      age!(run, sar_updated_at: -100_000)
      assert recover.() == :failed
    end

    test "ends a run whose lease has passed", ctx do
      %{run: run} = between_steps!(ctx)
      age!(run, sar_lease_until: -60)
      capture_log(fn -> RunRecoveryWorker.perform(job(%{})) end)
      assert %{state: :failed, error_kind: :internal_error} = run!(ctx)
    end
  end

  describe "a host" do
    test "without a run log runs every step in one job", ctx do
      Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, repo: TestRepo)
      create!(ctx, %{steps: [actions("a", [probe("a")], "check"), condition("check", priority("high"), "b", "end"), actions("b", [probe("b")], "end")]})
      fire!(ctx)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
      assert runs(ctx) == []
    end

    test "with a run log and no history of moves runs nothing and says so", ctx do
      Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, repo: TestRepo)
      create!(ctx, %{actions: [probe("a")]})
      fire!(ctx)
      AutomationDrain.once()
      [args] = queued()
      assert capture_log(fn -> assert {:error, :unavailable} = StepWorker.perform(job(args)) end) =~ "automation_transition_module"
      capture_log(fn -> assert :ok = StepWorker.perform(job(args, 3)) end)
      assert ran() == []
      assert %{state: :skipped, error_kind: :internal_error} = run!(ctx)
    end
  end

  describe "a save" do
    test "of a list of actions stores the step it is, and a change of either keeps both the same", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      assert [%{"key" => "s1", "config" => %{"actions" => [%{"name" => "a"}]}}] = workflow.steps
      assert workflow.steps_from_digest == Steps.flat_digest(workflow)

      workflow = update!(workflow, %{actions: [probe("a"), probe("b")], conditions: priority("high")})
      assert [%{"config" => %{"actions" => [%{"name" => "a"}, %{"name" => "b"}]}}] = workflow.steps
      assert workflow.steps_from_digest == Steps.flat_digest(workflow)
    end

    test "of one step stores its actions, and a later change of them keeps its key and title", ctx do
      step = %{actions("greet", [probe("a")], "end") | "title" => "Say hello"}
      workflow = create!(ctx, %{steps: [step]})
      assert workflow.actions == [probe("a")]
      assert [%{"key" => "greet", "title" => "Say hello", "config" => %{"actions" => [%{"name" => "b"}]}}] = update!(workflow, %{actions: [probe("b")]}).steps
    end

    test "of several steps stores the action the release before does not know, and refuses a change of the list", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      workflow = create!(ctx, %{steps: steps})
      assert %{steps: ^steps, actions: @mirror} = workflow

      assert {:error, error} = update(workflow, %{actions: [probe("c")]})
      assert Exception.message(error) =~ "several steps"
      # Its trigger and its conditions can be changed, and its steps.
      assert %{steps: ^steps, actions: @mirror} = changed = update!(workflow, %{name: "renamed", conditions: priority("high")})
      assert changed.steps_from_digest == Steps.flat_digest(changed)
      assert %{actions: [%{"name" => "a"}]} = update!(workflow, %{steps: [actions("a", [probe("a")], "end")]})
    end

    test "refuses steps no run could follow; steps of every kind are saved", ctx do
      refused = fn attrs -> ctx |> changeset(attrs) |> Ash.create() |> then(fn {:error, error} -> Exception.message(error) end) end
      good = [actions("a", [probe("a")], "end")]
      assert refused.(%{steps: [actions("a", [], "nowhere")]}) =~ "unknown_target"
      assert refused.(%{steps: [actions("a", [%{"kind" => "gone"}], "end")]}) =~ "action_refused"
      assert refused.(%{steps: [condition("a", [%{"attribute" => "email", "op" => "is_nil"}], "end", "end")]}) =~ "field_not_eligible"
      wait = %{"key" => "a", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 5}, "outcomes" => [to("done", "end")]}
      event = %{wait | "config" => %{"mode" => "event", "event" => "updated", "timeout_minutes" => 5}, "outcomes" => [to("done", "end"), to("timeout", "end")]}
      person = %{wait | "kind" => "person", "config" => %{"role" => "admin"}, "outcomes" => [to("yes", "end")]}
      for step <- [wait, event, person], do: assert({:ok, _} = ctx |> changeset(%{steps: [step]}) |> Ash.create())
      assert {:ok, _} = ctx |> changeset(%{steps: good}) |> Ash.create()
    end

    test "that gives the steps and the actions is refused; either alone is saved", ctx do
      [steps, actions] = [[actions("a", [probe("a")], "end")], [probe("b")]]
      assert {:error, error} = ctx |> changeset(%{steps: steps, actions: actions}) |> Ash.create()
      assert Exception.message(error) =~ "not both"
      assert {:ok, _} = ctx |> changeset(%{steps: steps}) |> Ash.create()
      assert {:ok, _} = ctx |> changeset(%{actions: actions}) |> Ash.create()
    end

    test "is judged again by the operator's check in every step, and the list that stands for the steps is not", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      %{id: id} = workflow = create!(ctx, %{steps: steps})
      assert {:ok, %{checked: 1, refused: []}} = SavedCheck.run()

      TestRepo.query!("UPDATE awf_workflow SET awf_steps = $1 WHERE awf_id = $2", [[hd(steps), actions("b", [%{"kind" => "gone"}], "end")], Ecto.UUID.dump!(workflow.id)])
      assert {:ok, %{refused: [%{id: ^id, position: 2, reason: :unknown_action_kind}]}} = SavedCheck.run()
    end

    test "of more actions than a step may hold keeps the list, and it runs", ctx do
      workflow = create!(ctx, %{actions: for(i <- 1..11, do: probe("p#{i}"))})
      assert %{steps: nil, steps_from_digest: nil} = workflow
      fire!(ctx)
      AutomationDrain.all()
      assert length(ran()) == 11
    end

    test "of the name alone touches neither form", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      saved_by_the_release_before!(workflow, "awf_actions", [probe("b")])
      assert %{steps: steps, actions: [%{"name" => "b"}]} = update!(workflow, %{name: "renamed"})
      assert steps == workflow.steps
    end
  end

  describe "while both releases run" do
    test "a run of this release is in a queue the other does not have; the dispatch is in one it has", ctx do
      before = [:default, :rollups, :webhooks_out, :webhooks_in, :erasure, :maintenance, :audit_verify, :reveal, :automation, :automation_timers]
      create!(ctx, %{actions: [probe("a")]})
      fire!(ctx)
      AutomationDrain.once()
      queue = fn worker -> TestRepo.query!("SELECT DISTINCT queue FROM oban_jobs WHERE worker = $1", [worker]).rows end
      assert [["automation_steps"]] = queue.("Samen.Automation.StepWorker")
      refute :automation_steps in before
      assert [["automation"]] = queue.(inspect(DispatchWorker))
      assert :automation_steps in Keyword.keys(Samen.Jobs.default_queue_config())
    end

    test "the other reads every row this one stores as the same actions, or fails its run", ctx do
      known = ["corpus_probe"]

      for %{actions: actions, conditions: conditions} <- AutomationCorpus.cases(), ctx |> changeset(%{actions: actions, conditions: conditions}) |> Map.fetch!(:valid?) do
        workflow = create!(ctx, %{actions: actions, conditions: conditions})
        named = for %{"kind" => kind} = action <- Definition.flat(%{actions: actions})["actions"], kind != "", do: action
        if not Enum.any?(actions, &(&1["kind"] == "escalate")), do: assert({:ok, [%{"config" => %{"actions" => ^named}}]} = Steps.of_workflow(workflow))
        assert AutomationReleaseBefore.reads(workflow, known) == {:runs, named, Definition.snapshot(workflow)["conditions"]}
      end

      several = create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]})
      assert AutomationReleaseBefore.reads(several, known) == {:fails, :unknown_action_kind}
      branch = create!(ctx, %{steps: [actions("a", [probe("a")], "end", "end")]})
      assert AutomationReleaseBefore.reads(branch, known) == {:fails, :unknown_action_kind}
    end

    test "a list the other saved after the steps is the newer one; an untouched row runs its steps", ctx do
      edited = create!(ctx, %{actions: [probe("old")]})
      create!(ctx, %{actions: [probe("untouched")]})
      saved_by_the_release_before!(edited, "awf_actions", [probe("new")])
      fire!(ctx)
      AutomationDrain.all()
      assert Enum.sort(ran()) == ["new", "untouched"]
    end

    test "conditions the other saved count, and leave the steps standing", ctx do
      workflow = create!(ctx, %{steps: [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]})
      saved_by_the_release_before!(workflow, "awf_conditions", priority("high"))
      fire!(ctx, :low)
      AutomationDrain.all()
      assert ran() == []
      fire!(ctx, :high)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
    end

    test "a row that was never converted runs", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      TestRepo.query!("UPDATE awf_workflow SET awf_steps = NULL, awf_steps_from_digest = NULL WHERE awf_id = $1", [Ecto.UUID.dump!(workflow.id)])
      fire!(ctx)
      AutomationDrain.all()
      assert ran() == ["a"]
    end

    test "an action the other added beside several steps runs neither version, and the steps come back with its removal", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      workflow = create!(ctx, %{steps: steps})
      id = workflow.id
      assert {:ok, %{converts: 1, refused: [], unknown: []}} = Samen.Automation.Convert.dry_run()
      saved_by_the_release_before!(workflow, "awf_actions", @mirror ++ [probe("added")])
      assert {:ok, %{converts: 0, refused: [%{id: ^id, reason: "two_versions"}]}} = Samen.Automation.Convert.dry_run()
      fire!(ctx)
      AutomationDrain.all()
      assert ran() == []
      assert %{state: :skipped, error_kind: :invalid_definition} = run!(ctx)

      assert %{steps: ^steps, actions: @mirror} = update!(workflow, %{actions: @mirror})
      fire!(ctx)
      AutomationDrain.all()
      assert ran() == ["a", "b"]
    end
  end
end
