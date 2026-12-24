defmodule Samen.Automation.ConvertTest do
  @moduledoc """
  The conversion of stored workflows and the way back (ADR-061 §4): what each changes, what it leaves alone, and the
  rehearsal of an upgrade from the rows of the release before to that release's own reader and forward again.
  """
  use ExUnit.Case, async: false

  require Ash.Query
  import ExUnit.CaptureLog

  alias Mix.Tasks.Samen.Automation.Convert, as: Task
  alias Samen.Automation.{Advance, Convert, RunRecord, Steps}
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain, AutomationReleaseBefore}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Target, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @known ["corpus_probe"]
  @before "SELECT awf_id, awf_name, awf_status, awf_trigger_kind, awf_resource_key, awf_event, awf_schedule_cron, awf_next_fire_at, " <>
            "awf_conditions::text, awf_actions::text, awf_owner_id, awf_webhook_secret, awf_inserted_at, awf_updated_at FROM awf_workflow ORDER BY awf_id"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    [org, owner] = [Ash.UUID.generate(), Ash.UUID.generate()]
    AgentMembershipFixture.register(owner, org, :admin)
    %{org: org, owner: owner}
  end

  defp probe(name, more \\ %{}), do: Map.merge(%{"kind" => "corpus_probe", "name" => name}, more)

  defp actions(key, actions, ok),
    do: %{"key" => key, "kind" => "actions", "title" => nil, "config" => %{"actions" => actions}, "outcomes" => for({k, to} <- [{"ok", ok}, {"failed", "end_failed"}], do: %{"key" => k, "label" => nil, "to" => to})}

  defp several, do: [actions("a", [probe("a")], "b"), actions("b", [probe("b")], "end")]

  defp create!(ctx, attrs) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "wf", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key}
    Workflow |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), authorize?: false) |> Ash.create!() |> reload()
  end

  # As the release before stored it: a list of actions, and nothing in the columns it does not know.
  defp from_before!(ctx, attrs) do
    workflow = create!(ctx, Map.delete(attrs, :actions))
    sql!(workflow, "awf_actions = $1, awf_steps = NULL, awf_steps_from_digest = NULL, awf_updated_at = '2026-01-01'", [attrs.actions])
    reload(workflow)
  end

  defp sql!(%Workflow{id: id}, set, values), do: TestRepo.query!("UPDATE awf_workflow SET #{set} WHERE awf_id = $#{length(values) + 1}", values ++ [Ecto.UUID.dump!(id)])
  defp sql!(%Run{id: id}, set, values), do: TestRepo.query!("UPDATE sar_run SET #{set} WHERE sar_id = $#{length(values) + 1}", values ++ [Ecto.UUID.dump!(id)])

  defp reload(%resource{id: id}), do: resource |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp stored(sql), do: TestRepo.query!(sql).rows
  defp fire!(ctx), do: Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)

  # A run at a step that waits, as the engine moves it there.
  defp waiting!(ctx) do
    wait = %{"key" => "w", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 60}, "outcomes" => [%{"key" => "done", "label" => nil, "to" => "b"}]}
    workflow = create!(ctx, %{steps: several()})
    definition = %{"v" => 2, "steps" => [wait, actions("b", [probe("b")], "end")], "conditions" => [], "resource_key" => nil}
    run = RunRecord.open!(workflow, %{"org_id" => ctx.org, "event_id" => Ash.UUID.generate(), "trigger_kind" => "manual", "definition" => definition})
    wake_at = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
    {:ok, run} = Advance.take(run, 0, Advance.start(), :engine, next_job: fn _ -> nil end, waits: %{wake_at: wake_at})
    run
  end

  describe "converting" do
    test "stores the steps of every workflow and changes no column the release before reads", ctx do
      workflows = for %{actions: actions, conditions: conditions} <- AutomationCorpus.cases(), do: from_before!(ctx, %{actions: actions, conditions: conditions, status: :paused})
      before = stored(@before)
      n = length(workflows)

      assert {:ok, %{converts: ^n, current: 0}} = Convert.dry_run()
      assert stored("SELECT count(*) FROM awf_workflow WHERE awf_steps IS NOT NULL") == [[0]]
      assert {:ok, %{converted: ^n, restored: 0, failed: [], report: %{current: 0}}} = Convert.convert()

      assert stored(@before) == before
      for workflow <- workflows, stored = reload(workflow) do
        {:ok, steps} = Steps.of_workflow(workflow)
        # An escalation becomes a wait and a notice, where its settings are ones it can run with.
        assert stored.steps == (case Steps.Unfold.steps(steps), do: ({:ok, unfolded} -> unfolded; {:error, :invalid_escalation} -> steps))
        assert stored.steps_from_digest == Steps.flat_digest(stored)
      end

      # Again changes nothing.
      all = stored("SELECT * FROM awf_workflow ORDER BY awf_id")
      assert {:ok, %{converted: 0, report: %{current: ^n}}} = Convert.convert()
      assert stored("SELECT * FROM awf_workflow ORDER BY awf_id") == all
    end

    test "converts a list that was saved after the steps again, and keeps the key and the title of the step", ctx do
      workflow = create!(ctx, %{steps: [%{actions("greet", [probe("old")], "end") | "title" => "Say hello"}]})
      sql!(workflow, "awf_actions = $1", [[probe("new")]])
      assert {:ok, %{converted: 1}} = Convert.convert()
      assert [%{"key" => "greet", "title" => "Say hello", "config" => %{"actions" => [%{"name" => "new"}]}}] = reload(workflow).steps
    end

    test "leaves a row that has no step form as it is and lists it; the next one is converted", ctx do
      long = from_before!(ctx, %{actions: for(i <- 1..11, do: probe("p#{i}"))})
      from_before!(ctx, %{actions: [probe("a")]})
      two = create!(ctx, %{steps: several()})
      sql!(two, "awf_actions = $1", [[%{"kind" => "steps"}, probe("added")]])
      rows = fn -> stored("SELECT * FROM awf_workflow WHERE awf_steps IS NULL OR jsonb_array_length(to_jsonb(awf_actions)) > 1 ORDER BY awf_id") |> Enum.filter(&(hd(&1) in [Ecto.UUID.dump!(long.id), Ecto.UUID.dump!(two.id)])) end
      before = rows.()

      assert {:ok, %{converted: 1, report: %{checked: 3, refused: refused}}} = Convert.convert()
      assert Enum.sort(Enum.map(refused, & &1.id)) == Enum.sort([long.id, two.id])
      assert rows.() == before
    end
  end

  test "a workflow somebody saves while the conversion runs keeps what they saved, and the next call converts the rest", ctx do
    for name <- ["a", "b"], do: from_before!(ctx, %{actions: [probe(name)]})

    # The first row that is converted has the other one saved in the same moment.
    TestRepo.query!("CREATE FUNCTION save_other() RETURNS TRIGGER LANGUAGE plpgsql AS $$ BEGIN " <>
      "IF pg_trigger_depth() = 1 THEN UPDATE awf_workflow SET awf_steps_from_digest = 'saved' WHERE awf_id <> NEW.awf_id; END IF; RETURN NEW; END $$")
    TestRepo.query!("CREATE TRIGGER save_other AFTER UPDATE ON awf_workflow FOR EACH ROW EXECUTE FUNCTION save_other()")

    capture_log(fn -> assert {:ok, %{converted: 1, failed: [%{id: id}]}} = Convert.convert(); send(self(), id) end)
    assert_received id
    assert [[nil, "saved"]] = TestRepo.query!("SELECT awf_steps, awf_steps_from_digest FROM awf_workflow WHERE awf_id = $1", [Ecto.UUID.dump!(id)]).rows

    TestRepo.query!("DROP TRIGGER save_other ON awf_workflow")
    assert {:ok, %{converted: 1, failed: []}} = Convert.convert()
  end

  describe "the way back" do
    test "pauses the active workflows the release before cannot run, and no other", ctx do
      [one, two, draft] = [create!(ctx, %{actions: [probe("a")]}), create!(ctx, %{steps: several()}), create!(ctx, %{steps: several(), status: :draft})]
      before = stored("SELECT * FROM awf_workflow ORDER BY awf_id")
      id = two.id

      assert {:ok, %{pauses: [%{id: ^id}], parks: 0, at_work: 0}} = Convert.back_dry_run()
      assert stored("SELECT * FROM awf_workflow ORDER BY awf_id") == before
      assert {:ok, %{pauses: [%{id: ^id}], failed: []}} = Convert.back()
      assert Enum.map([one, two, draft], &reload(&1).status) == [:active, :paused, :draft]
      assert reload(two).steps == two.steps
      assert [%{detail: "automation.workflow.paused_for_release_before"}] = Samen.AuditEvent.for_subject(TestRepo, id)
      assert {:ok, %{pauses: []}} = Convert.back()
    end

    test "parks a waiting run as one that release reads, and brings it back held, with nothing lost", ctx do
      %{id: id} = run = waiting!(ctx)
      done = RunRecord.open!(%Workflow{id: run.workflow_id}, %{"org_id" => ctx.org, "event_id" => "e", "trigger_kind" => "manual"})
      RunRecord.skip!(done, :killed)

      assert {:ok, %{parks: 1}} = Convert.back_dry_run()
      assert reload(run).state == :waiting
      assert {:ok, %{parks: 1, failed: []}} = Convert.back()
      assert %{state: :skipped, error_kind: :killed, parked_state: :waiting} = reload(run)
      assert %{parked_state: nil} = reload(done)

      assert {:ok, %{restored: 1}} = Convert.convert()
      restored = reload(run)
      assert %{state: :waiting, error_kind: nil, parked_state: nil, current_step: "w", step_seq: 1, held_at: %DateTime{}} = restored
      assert restored.wake_at == run.wake_at
      assert reload(done).state == :skipped
      assert Enum.sort(Enum.map(Samen.AuditEvent.for_subject(TestRepo, id), & &1.detail)) |> Enum.take(-2) == ["automation.run.parked", "automation.run.unparked"]
      assert {:ok, %{restored: 0}} = Convert.convert()
    end

    test "shows an error kind that release has no name for as a failed action, and brings the kind back", ctx do
      workflow = create!(ctx, %{actions: [probe("a")]})
      runs = for kind <- [:invalid_definition, :recipient_unresolved, :write_failed], do: {kind, workflow |> RunRecord.open!(%{"org_id" => ctx.org, "event_id" => "#{kind}", "trigger_kind" => "manual"})}
      for {kind, run} <- runs, do: sql!(run, "sar_state = 'failed', sar_error_kind = $1, sar_outcome = $2", [Atom.to_string(kind), [%{"status" => "failed"}]])

      assert {:ok, %{parks: 2}} = Convert.back()
      assert Enum.map(runs, fn {_kind, run} -> reload(run).error_kind end) == [:action_failed, :action_failed, :write_failed]
      assert {:ok, %{restored: 2}} = Convert.convert()
      for {kind, run} <- runs, do: assert(%{error_kind: ^kind, state: :failed, outcome: [%{"status" => "failed"}], parked_state: nil} = reload(run))
    end

    test "says how many jobs are still to finish, and leaves the run to them", ctx do
      create!(ctx, %{actions: [probe("a")]})
      fire!(ctx)
      AutomationDrain.once()
      assert {:ok, %{at_work: 1}} = Convert.back()
      AutomationDrain.all()
      assert ran() == ["a"]
      assert {:ok, %{at_work: 0}} = Convert.back()
    end

    test "a run or a workflow that somebody changed in the meantime is not overwritten", ctx do
      run = waiting!(ctx)
      {:ok, _moved} = Advance.take(run, 1, "done", :clock, next_job: fn _ -> nil end)
      assert {:error, _stale} = run |> Ash.Changeset.for_update(:park, %{}, authorize?: false) |> Ash.update()
      assert reload(run).state == :running

      parked = waiting!(ctx)
      assert {:ok, _} = parked |> Ash.Changeset.for_update(:park, %{}, authorize?: false) |> Ash.update()
      stale = reload(parked)
      assert {:ok, _} = stale |> Ash.Changeset.for_update(:unpark, %{}, authorize?: false) |> Ash.update()
      assert {:error, _stale} = stale |> Ash.Changeset.for_update(:unpark, %{}, authorize?: false) |> Ash.update()
    end

    test "a run with nothing to park, and one that is not parked, are refused", ctx do
      done = %{waiting!(ctx) | state: :succeeded}

      for {action, message} <- [park: "can read this run as it is", unpark: "is not parked"] do
        assert {:error, %Ash.Error.Invalid{} = error} = done |> Ash.Changeset.for_update(action, %{}, authorize?: false) |> Ash.update()
        assert Exception.message(error) =~ message
      end
    end
  end

  test "the rehearsal: the rows of the release before, convert, run, back, that release's reader, convert again", ctx do
    list = [probe("one"), probe("two")]
    flat = from_before!(ctx, %{actions: list})
    before = stored(@before)
    assert {:ok, %{converts: 1, refused: []}} = Convert.dry_run()
    assert {:ok, %{converted: 1}} = Convert.convert()

    # The new release runs it, and a workflow of several steps is made and used.
    fire!(ctx)
    AutomationDrain.all()
    assert ran() == ["one", "two"]
    new = create!(ctx, %{steps: several()})
    run = waiting!(ctx)

    # The way back. The row of one step is byte for byte what the release before left, and it runs the same actions.
    assert {:ok, %{pauses: pauses, parks: 1, at_work: 0, failed: []}} = Convert.back()
    assert Enum.sort(Enum.map(pauses, & &1.id)) == Enum.sort([new.id, run.workflow_id])
    assert Enum.filter(stored(@before), &(hd(&1) == Ecto.UUID.dump!(flat.id))) == before
    assert AutomationReleaseBefore.reads(reload(flat), @known) == {:runs, list, []}
    assert AutomationReleaseBefore.reads(reload(new), @known) == {:fails, :unknown_action_kind}
    assert stored("SELECT DISTINCT sar_state FROM sar_run ORDER BY 1") == [["skipped"], ["succeeded"]]

    # There an author edits it, and the new release comes back.
    sql!(flat, "awf_actions = $1", [[probe("edited")]])
    assert {:ok, %{converted: 1, restored: 1, failed: []}} = Convert.convert()
    assert %{state: :waiting, held_at: %DateTime{}} = reload(run)
    Agent.update(Trace, fn _ -> [] end)
    fire!(ctx)
    AutomationDrain.all()
    assert ran() == ["edited"]
  end

  describe "the task" do
    test "changes nothing unless it is told to, and refuses both directions at once" do
      assert Task.request([]) == :dry_run
      assert Task.request(dry_run: true) == :dry_run
      assert Task.request(apply: true, dry_run: true) == :dry_run
      assert Task.request(apply: true) == :convert
      assert Task.request(back: true) == :back
      assert Task.request(back: true, dry_run: true) == :back_dry_run
      assert_raise Mix.Error, ~r/not both/, fn -> Task.request(apply: true, back: true) end
    end

    test "prints counts, ids and reasons, and no name or configuration", ctx do
      workflow = create!(ctx, %{name: "secret plan", steps: several()})
      {:ok, dry} = Convert.back_dry_run()
      {:ok, back} = Convert.back()
      {:ok, done} = Convert.convert()
      text = Enum.map_join([back_dry_run: dry, back: back, convert: done], "\n", fn {request, answer} -> Enum.join(Task.lines(request, answer), "\n") end)
      assert text =~ "nothing was changed; --back would pause and park:"
      assert text =~ "1 workflow(s) to stay paused, 0 run(s) parked, 0 job(s) of runs still to finish"
      assert text =~ "paused workflow #{workflow.id} org #{ctx.org}: the release before cannot run its steps"
      assert text =~ "1 workflow(s) checked, 0 converted, 0 refused; 0 parked run(s) restored, held"
      for hidden <- ["secret plan", "corpus_probe"], do: refute(text =~ hidden)
    end

    test "an app without Automation gets an answer from each function" do
      Application.delete_env(:samen_core, Samen.Automation)
      for function <- [:dry_run, :convert, :back_dry_run, :back], do: assert(apply(Convert, function, [[workflow_module: nil]]) == {:error, :no_automation_module})
    end

    test "a row that could not be written is listed, reported by name, and converted by the next call", ctx do
      %{id: id} = from_before!(ctx, %{actions: [probe("a")]})
      TestRepo.query!("CREATE FUNCTION no_change() RETURNS TRIGGER LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$")
      TestRepo.query!("CREATE TRIGGER no_change BEFORE UPDATE ON awf_workflow FOR EACH ROW EXECUTE FUNCTION no_change()")
      log = capture_log(fn -> assert {:ok, %{converted: 0, failed: [%{id: ^id}]}} = Convert.convert() end)
      assert log =~ "automation_convert"
      TestRepo.query!("DROP TRIGGER no_change ON awf_workflow")
      assert {:ok, %{converted: 1, failed: []}} = Convert.convert()
    end
  end
end
