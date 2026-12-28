defmodule Samen.Automation.EngineStepsTest do
  @moduledoc """
  The engine that runs steps (ADR-061 §5): a run of several steps, what a step job may do when it is delivered again, what a
  save stores, and a definition that an earlier release pinned.
  """
  use ExUnit.Case, async: false

  require Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Automation.{Advance, Definition, DispatchWorker, RunRecord, RunRecoveryWorker, SavedCheck, StepWorker}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Target, Transition, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"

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
      TestRepo.query!("UPDATE awf_workflow SET awf_steps = NULL")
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
    test "of a list of actions stores the step it is, and a change of the list changes that step", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      assert [%{"key" => "s1", "config" => %{"actions" => [%{"name" => "a"}]}}] = workflow.steps

      workflow = update!(workflow, %{actions: [probe("a"), probe("b")], conditions: priority("high")})
      assert [%{"key" => "s1", "config" => %{"actions" => [%{"name" => "a"}, %{"name" => "b"}]}}] = workflow.steps
      # A list without an action is a step that does nothing, as is a workflow that is made with neither.
      assert [%{"config" => %{"actions" => []}}] = update!(workflow, %{actions: []}).steps
      assert [%{"key" => "s1", "config" => %{"actions" => []}}] = create!(ctx, %{}).steps
    end

    test "of one step keeps its key and title when a later save gives the list of its actions", ctx do
      workflow = create!(ctx, %{steps: [%{actions("greet", [probe("a")], "end") | "title" => "Say hello"}]})
      assert [%{"key" => "greet", "title" => "Say hello", "config" => %{"actions" => [%{"name" => "b"}]}}] = update!(workflow, %{actions: [probe("b")]}).steps
    end

    test "of several steps refuses a list of actions, and takes other steps", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      workflow = create!(ctx, %{steps: steps})
      assert workflow.steps == steps

      assert {:error, error} = update(workflow, %{actions: [probe("c")]})
      assert Exception.message(error) =~ "several steps"
      assert reload(workflow).steps == steps
      assert %{steps: ^steps, name: "renamed"} = update!(workflow, %{name: "renamed", conditions: priority("high")})
      assert [%{"key" => "a"}] = update!(workflow, %{steps: [actions("a", [probe("a")], "end")]}).steps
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

    test "is judged again by the operator's check in every step", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      %{id: id} = workflow = create!(ctx, %{steps: steps})
      assert {:ok, %{checked: 1, refused: []}} = SavedCheck.run()

      TestRepo.query!("UPDATE awf_workflow SET awf_steps = $1 WHERE awf_id = $2", [[hd(steps), actions("b", [%{"kind" => "gone"}], "end")], Ecto.UUID.dump!(workflow.id)])
      assert {:ok, %{refused: [%{id: ^id, position: 2, reason: :unknown_action_kind}]}} = SavedCheck.run()
    end

    test "of more actions than a step may hold is refused; one of as many as it may is saved and runs", ctx do
      list = fn count -> for(i <- 1..count, do: probe("p#{i}")) end
      assert {:error, error} = ctx |> changeset(%{actions: list.(11)}) |> Ash.create()
      assert Exception.message(error) =~ "at most 10 actions"
      create!(ctx, %{actions: list.(10)})
      fire!(ctx)
      AutomationDrain.all()
      assert length(ran()) == 10
    end

    test "of a list that holds something else than actions is refused", ctx do
      assert {:error, _refused} = ctx |> changeset(%{actions: ["ring the bell"]}) |> Ash.create()
    end

    test "of the name alone does not touch the steps", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      assert update!(workflow, %{name: "renamed"}).steps == workflow.steps
    end
  end

  test "the dispatch and the steps of a run have queues of their own, and an app has both", ctx do
    create!(ctx, %{actions: [probe("a")]})
    fire!(ctx)
    AutomationDrain.once()
    queue = fn worker -> TestRepo.query!("SELECT DISTINCT queue FROM oban_jobs WHERE worker = $1", [worker]).rows end
    assert [["automation_steps"]] = queue.("Samen.Automation.StepWorker")
    assert [["automation"]] = queue.(inspect(DispatchWorker))
    assert [] = [:automation, :automation_steps] -- Keyword.keys(Samen.Jobs.default_queue_config())
  end

  describe "a run an earlier release started" do
    test "goes on by the steps it was pinned with, under the name they had there", ctx do
      steps = [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]
      for pinned <- [&%{"v" => 3, "steps_v3" => &1}, &%{"v" => 2, "steps" => &1}] do
        ctx = %{ctx | org: Ash.UUID.generate()}
        AgentMembershipFixture.register(ctx.owner, ctx.org, :admin)
        TestRepo.query!("DELETE FROM oban_jobs")
        %{run: run} = between_steps!(ctx, steps)
        TestRepo.query!("UPDATE sar_run SET sar_definition = $1 WHERE sar_id = $2", [Map.merge(pinned.(steps), %{"conditions" => [], "resource_key" => @target_key}), Ecto.UUID.dump!(run.id)])
        AutomationDrain.all()
        assert ran() == ["a", "b"]
        assert run!(ctx).state == :succeeded
        Agent.update(Trace, fn _ -> [] end)
      end
    end

    test "is not followed by a definition that says nothing it knows", ctx do
      %{run: run} = between_steps!(ctx)
      TestRepo.query!("UPDATE sar_run SET sar_definition = $1 WHERE sar_id = $2", [%{"v" => 9, "steps_v9" => []}, Ecto.UUID.dump!(run.id)])
      capture_log(fn -> AutomationDrain.all() end)
      assert ran() == ["a"]
      assert %{state: :failed} = run!(ctx)
    end
  end
end
