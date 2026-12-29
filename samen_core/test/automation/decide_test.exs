defmodule Samen.Automation.DecideTest do
  @moduledoc """
  A person takes the decision a workflow run waits for (ADR-061 §6): who may, what happens when two do, a choice that needs two
  persons, and the note. Real rows, the real scan and the real queues; every refusal has a control beside it: the right person
  succeeds on the same run.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  require Ash.Query
  import ExUnit.CaptureLog

  alias Samen.Approvals
  alias Samen.Automation.{Decide, Runs}
  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{AgentMembershipFixture, ApprovalsFixture, AutomationCorpus, AutomationDrain, AutomationFixture}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Run, Target, Transition, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"
  @note "Dana Whitfield asked for this"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    {:ok, someone(:owner)}
  end

  defp someone(role, org \\ Ash.UUID.generate()) do
    id = Ash.UUID.generate()
    AgentMembershipFixture.register(id, org, role)
    %{org: org, id: id, scope: Samen.Scope.new(%{id: id, org_id: org, role: role})}
  end

  # ── steps ───────────────────────────────────────────────────────────────────────────────────────────────────────

  defp out(key, to, more \\ %{}), do: Map.merge(%{"key" => key, "label" => nil, "to" => to}, more)
  defp step(key, kind, config, outcomes), do: %{"key" => key, "kind" => kind, "title" => nil, "config" => config, "outcomes" => outcomes}
  defp probe(key, to \\ "end"), do: step(key, "actions", %{"actions" => [%{"kind" => "corpus_probe", "name" => key}]}, [out("ok", to), out("failed", "end_failed")])
  defp ask(config, outcomes), do: step("ask", "person", config, outcomes)
  defp yes_no(config \\ %{"role" => "admin"}), do: [ask(config, [out("yes", "go"), out("no", "end")]), probe("go")]
  defp limited(config), do: [ask(Map.put(config, "timeout_minutes", 60), [out("yes", "go"), out("timeout", "late")]), probe("go"), probe("late")]
  defp by_two(more \\ []), do: [ask(%{"role" => "admin"}, [out("yes", "go", %{"second_person" => true}), out("no", "end")] ++ more), probe("go")]

  # ── rows ────────────────────────────────────────────────────────────────────────────────────────────────────────

  defp save(ctx, steps) do
    attrs = %{org_id: ctx.org, owner_id: ctx.id, name: "wf", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key, steps: steps}
    Workflow |> Ash.Changeset.for_create(:create, attrs, authorize?: false) |> Ash.create()
  end

  defp waiting!(ctx, steps) do
    {:ok, workflow} = save(ctx, steps)
    Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
    AutomationDrain.all()
    run = Run |> Ash.Query.filter(workflow_id == ^workflow.id) |> Ash.read_one!(authorize?: false)
    assert %{state: :waiting, current_step: "ask", step_seq: 1, lease_until: nil} = run
    Map.put(run, :workflow, workflow)
  end

  defp now(run), do: Run |> Ash.Query.filter(id == ^run.id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp moves(run), do: Transition |> Ash.Query.filter(run_id == ^run.id) |> Ash.Query.sort(:seq) |> Ash.read!(authorize?: false)
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)
  defp edit!(run, attrs), do: Workflow |> Ash.get!(run.workflow.id, authorize?: false) |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update!()
  defp in_seconds(seconds), do: DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.truncate(:second)
  defp due!(run), do: TestRepo.query!("UPDATE sar_run SET sar_wake_at = $1 WHERE sar_id = $2", [in_seconds(-60), Ecto.UUID.dump!(run.id)])
  defp approvals, do: ApprovalsFixture.Approval |> Ash.Query.filter(kind == "workflow_decision") |> Ash.read!(authorize?: false) |> Enum.map(&{&1.state, &1.requested_by, &1.decided_by}) |> Enum.sort()
  defp decide(who, run, choice \\ "yes", opts \\ []), do: Decide.decide(Map.get(who, :scope, who), run.id, 1, choice, opts)

  defp minute do
    for %{resource: Run, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), do: :ok = scheduler.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :automation_timers)
    AutomationDrain.all()
  end

  # Nothing of the refused decision is there, and the run still waits for the right person, who then succeeds.
  defp refused_then_decided!(run, answer, right) do
    assert %{state: :waiting, current_step: "ask", step_seq: 1} = now(run)
    assert length(moves(run)) == 1
    assert {:ok, :decided} = decide(right, run)
    AutomationDrain.all()
    assert %{state: :succeeded} = now(run)
    answer
  end

  describe "the person who is asked" do
    test "picks the path, and what follows runs as the owner of the workflow", ctx do
      run = waiting!(ctx, yes_no())
      assert %{assignee_role: :admin, assignee_id: nil, wake_at: nil} = run
      admin = someone(:admin, ctx.org)
      assert {:ok, :decided} = decide(admin, run)
      assert %{state: :running, current_step: "go", assignee_role: nil} = now(run)
      AutomationDrain.all()
      assert ran() == ["go"]
      assert %{state: :succeeded} = now(run)
      assert [_start, %{from_step: "ask", outcome: "yes", to_step: "go", cause: :click, actor_id: actor}, %{cause: :engine, actor_id: nil}] = moves(run)
      assert actor == admin.id
    end

    test "may choose the other path, which ends the run", ctx do
      run = waiting!(ctx, yes_no())
      assert {:ok, :decided} = decide(someone(:admin, ctx.org), run, "no")
      assert %{state: :succeeded, step_seq: 2} = now(run)
      AutomationDrain.all()
      assert ran() == []
    end

    test "is one with at least the named role", ctx do
      admin = someone(:admin, ctx.org)

      for low <- [:viewer, :member] do
        run = waiting!(ctx, yes_no())
        assert {:error, :forbidden} = low |> someone(ctx.org) |> decide(run)
        refused_then_decided!(run, :ok, admin)
      end

      run = waiting!(ctx, yes_no())
      assert {:ok, :decided} = decide(ctx, run)
    end

    test "is judged by the role they hold when they decide, not by the one their request carries", ctx do
      run = waiting!(ctx, yes_no())
      admin = someone(:admin, ctx.org)
      AgentMembershipFixture.register(admin.id, ctx.org, :member)
      assert {:error, :forbidden} = decide(admin, run)

      member = someone(:member, ctx.org)
      AgentMembershipFixture.register(member.id, ctx.org, :admin)
      refused_then_decided!(run, :ok, member)
    end

    test "is the named person and nobody else, whatever their role", ctx do
      named = someone(:viewer, ctx.org)
      run = waiting!(ctx, yes_no(%{"user_id" => named.id}))
      assert run.assignee_id == named.id
      assert {:error, :forbidden} = decide(ctx, run)
      refused_then_decided!(run, :ok, named)
    end

    test "of another organisation finds no run", ctx do
      run = waiting!(ctx, yes_no())
      assert {:error, :not_found} = :owner |> someone() |> decide(run)
      assert {:error, :not_found} = Decide.decide(ctx.scope, "no id", 1, "yes")
      refused_then_decided!(run, :ok, ctx)
    end

    test "who is no active member any more is refused", ctx do
      run = waiting!(ctx, yes_no())
      stranger = %{scope: Samen.Scope.new(%{id: Ash.UUID.generate(), org_id: ctx.org, role: :owner})}
      assert {:error, :forbidden} = decide(stranger, run)
      refused_then_decided!(run, :ok, ctx)
    end

    test "is no operator, no impersonation, no API key and no read-only page, although the person of it could decide", ctx do
      run = waiting!(ctx, yes_no())

      for mark <- [%{plane: :operator}, %{kind: :operator}, %{impersonation: %{operator_id: "o"}}, %{api_key: %{scopes: %{}}}, %{read_only: true}] do
        assert {:error, :forbidden} = decide(%Samen.Scope{actor: Map.merge(ctx.scope.actor, mark)}, run)
      end

      for nobody <- [nil, %{}, %Samen.Scope{actor: %{ctx.scope.actor | id: "broker:#{ctx.org}"}}], do: assert({:error, :forbidden} = decide(%{scope: nobody}, run))
      refused_then_decided!(run, :ok, %Samen.Scope{actor: Map.merge(ctx.scope.actor, %{kind: :tenant, plane: :tenant})})
    end

    test "whose membership cannot be looked up decides nothing", ctx do
      run = waiting!(ctx, yes_no())
      seam = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, [])
      assert {:error, :unavailable} = decide(ctx, run)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, seam)
      refused_then_decided!(run, :ok, ctx)
    end
  end

  describe "a decision" do
    test "is taken once: of two people the second is told that it was decided", ctx do
      run = waiting!(ctx, yes_no())
      assert {:ok, :decided} = decide(ctx, run)
      assert {:error, :already_decided} = :admin |> someone(ctx.org) |> decide(run, "no")
      assert {:error, :already_decided} = decide(ctx, run)
      assert [_start, %{outcome: "yes"}] = moves(run)
    end

    test "of somebody who saw the run before another one decided changes nothing", ctx do
      run = waiting!(ctx, yes_no())
      seen = now(run) |> Ash.load!([:definition, :outcome], authorize?: false)
      assert {:ok, :decided} = decide(ctx, run)
      assert {:error, :stale_step} = Samen.Automation.Engine.click(seen, "no", actor_id: ctx.id)
      assert [_start, %{outcome: "yes"}] = moves(run)
    end

    test "is for the visit the person saw", ctx do
      again = [ask(%{"role" => "admin"}, [out("again", "ask"), out("done", "end")])]
      run = waiting!(ctx, again)
      assert {:ok, :decided} = decide(ctx, run, "again")
      assert %{state: :waiting, current_step: "ask", step_seq: 2} = now(run)
      assert {:error, :already_decided} = decide(ctx, run, "done")
      assert {:ok, :decided} = Decide.decide(ctx.scope, run.id, 2, "done")
    end

    test "for a visit the run has not come to yet is refused", ctx do
      run = waiting!(ctx, yes_no())
      assert {:error, :already_decided} = Decide.decide(ctx.scope, run.id, 2, "yes")
      assert %{state: :waiting, current_step: "ask", step_seq: 1} = now(run)
      refused_then_decided!(run, :ok, ctx)
    end

    test "is a number and the key of a choice", ctx do
      run = waiting!(ctx, yes_no())
      for {seq, choice} <- [{"1", "yes"}, {1, :yes}, {nil, nil}], do: assert_raise(FunctionClauseError, fn -> Decide.decide(ctx.scope, run.id, seq, choice) end)
      refused_then_decided!(run, :ok, ctx)
    end

    test "names a choice of the step", ctx do
      run = waiting!(ctx, limited(%{"role" => "admin"}))
      for none <- ["maybe", "timeout", "start", "cancel", ""], do: assert({:error, :unknown_choice} = decide(ctx, run, none))
      refused_then_decided!(run, :ok, ctx)
    end

    test "is not asked of a run that waits for something else", ctx do
      {:ok, workflow} = save(ctx, [step("w", "wait", %{"mode" => "for", "minutes" => 60}, [out("done", "end")])])
      Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
      AutomationDrain.all()
      run = Run |> Ash.Query.filter(workflow_id == ^workflow.id) |> Ash.read_one!(authorize?: false)
      assert {:error, :unknown_choice} = decide(ctx, run, "done")
      assert %{state: :waiting} = now(run)
    end

    test "is not taken while the workflow is stopped or the run is held", ctx do
      run = waiting!(ctx, limited(%{"role" => "admin"}))
      edit!(run, %{status: :paused})
      assert {:error, :held} = decide(ctx, run)
      edit!(run, %{status: :active})

      TestRepo.query!("UPDATE sar_run SET sar_held_at = now()")
      assert {:error, :held} = decide(ctx, run)
      assert {:ok, 1} = Runs.release(ctx.scope, run.workflow.id)
      refused_then_decided!(run, :ok, ctx)
    end

    test "leads to a wait like any other step, and to a wait the record cannot give only to a failed run", ctx do
      wait = &step("w", "wait", &1, [out("done", "end")])
      asked = ask(%{"role" => "admin"}, [out("yes", "w")])
      run = waiting!(ctx, [asked, wait.(%{"mode" => "for", "minutes" => 60})])
      assert {:ok, :decided} = decide(ctx, run)
      assert %{state: :waiting, current_step: "w", wake_at: %DateTime{}} = now(run)

      run = waiting!(ctx, [asked, wait.(%{"mode" => "until", "attribute" => "updated_at"})])
      TestRepo.query!("DELETE FROM sat_target")
      assert {:ok, :decided} = decide(ctx, run)
      assert %{state: :failed, error_kind: :no_subject_record} = now(run)
      assert [_start, %{outcome: "yes", to_state: :failed, actor_id: actor}] = moves(run)
      assert actor == ctx.id
    end
  end

  describe "the time limit" do
    test "takes the timeout when nobody decided, and the decision after it is refused", ctx do
      run = waiting!(ctx, limited(%{"role" => "admin"}))
      assert abs(DateTime.diff(run.wake_at, in_seconds(3600))) <= 5
      minute()
      assert %{state: :waiting} = now(run)

      due!(run)
      assert {:error, :too_late} = decide(ctx, run)
      minute()
      assert ran() == ["late"]
      assert [_start, %{outcome: "timeout", cause: :clock, actor_id: nil} | _] = moves(run)
      assert {:error, :already_decided} = decide(ctx, run)
    end

    test "is over once somebody decided", ctx do
      run = waiting!(ctx, limited(%{"role" => "admin"}))
      assert {:ok, :decided} = decide(ctx, run)
      minute()
      assert ran() == ["go"]
    end
  end

  describe "a choice for two persons" do
    test "waits for the second one, who is somebody else", ctx do
      run = waiting!(ctx, by_two())
      [first, second] = for _ <- 1..2, do: someone(:admin, ctx.org)
      assert {:ok, :second_person_needed} = decide(first, run)
      assert %{state: :waiting, step_seq: 1} = now(run)
      assert approvals() == [{:pending, first.id, nil}]

      assert {:error, :second_person} = decide(first, run)
      assert %{state: :waiting, step_seq: 1} = now(run)

      assert {:ok, :decided} = decide(second, run)
      assert approvals() == [{:approved, first.id, second.id}]
      assert [_start, %{outcome: "yes", cause: :click, actor_id: actor}] = moves(run)
      assert actor == second.id
      AutomationDrain.all()
      assert ran() == ["go"]
      assert {:error, :already_decided} = decide(second, run)
    end

    test "is confirmed only by somebody who may take it", ctx do
      run = waiting!(ctx, by_two())
      assert {:ok, :second_person_needed} = decide(ctx, run)
      assert {:error, :forbidden} = :member |> someone(ctx.org) |> decide(run)

      # The handler judges by itself, whoever calls the approvals engine.
      [approval] = Ash.read!(ApprovalsFixture.Approval, authorize?: false)
      kinds = [kinds: %{Decide.kind() => {:tenant, Decide}}]
      member = someone(:member, ctx.org)
      outsider = someone(:owner)
      assert {:error, :forbidden} = Approvals.approve(approval.id, member.id, kinds)
      assert {:error, :forbidden} = Approvals.approve(approval.id, outsider.id, kinds)
      assert {:error, :self_approval} = Approvals.approve(approval.id, String.upcase(ctx.id), kinds)
      assert approvals() == [{:pending, ctx.id, nil}]
      refused_then_decided!(run, :ok, someone(:admin, ctx.org))
    end

    test "is confirmed only in the organisation of the approval", ctx do
      run = waiting!(ctx, by_two())
      kinds = [kinds: %{Decide.kind() => {:tenant, Decide}}]
      ref = "samen:workflow_run:#{run.id}:1:yes"

      # Two admins elsewhere, with an approval of their own that names this run.
      first = someone(:admin)
      second = someone(:admin, first.org)
      {:ok, foreign} = Approvals.request(%{org_id: first.org, kind: Decide.kind(), subject_ref: ref, requested_by: first.id}, kinds)
      assert {:error, :not_found} = Approvals.approve(foreign.id, second.id, kinds)
      assert %{state: :waiting} = now(run)

      admin = someone(:admin, ctx.org)
      {:ok, own} = Approvals.request(%{org_id: ctx.org, kind: Decide.kind(), subject_ref: ref, requested_by: ctx.id}, kinds)
      assert {:ok, _approved, %{run_id: id, seq: 1}} = Approvals.approve(own.id, admin.id, kinds)
      assert id == run.id
      assert %{state: :running, current_step: "go"} = now(run)
    end

    test "starts anew when the first one may not decide any more", ctx do
      run = waiting!(ctx, by_two())
      first = someone(:admin, ctx.org)
      [second, third] = for _ <- 1..2, do: someone(:admin, ctx.org)
      assert {:ok, :second_person_needed} = decide(first, run)
      AgentMembershipFixture.register(first.id, ctx.org, :member)

      assert {:ok, :second_person_needed} = decide(second, run)
      assert approvals() == Enum.sort([{:cancelled, first.id, nil}, {:pending, second.id, nil}])
      assert %{state: :waiting, step_seq: 1} = now(run)
      refused_then_decided!(run, :ok, third)
    end

    test "leaves the other choices to one person, and is withdrawn with the step", ctx do
      first = someone(:admin, ctx.org)
      run = waiting!(ctx, by_two())
      assert {:ok, :second_person_needed} = decide(first, run)
      assert {:ok, :decided} = decide(ctx, run, "no")
      assert approvals() == [{:cancelled, first.id, nil}]
      assert withdrawn_by() == [ctx.id]

      cancelled = waiting!(ctx, by_two())
      assert {:ok, :second_person_needed} = decide(first, cancelled)
      assert {:ok, _run} = Runs.cancel(ctx.scope, cancelled.id)
      assert approvals() == List.duplicate({:cancelled, first.id, nil}, 2)
    end

    # Who the audit log says withdrew an approval.
    defp withdrawn_by, do: TestRepo.query!("SELECT aud_actor_id FROM aud_event WHERE aud_event_type = 'approval_cancelled'").rows |> List.flatten()

    test "has the time limit of the step", ctx do
      [asked, go] = by_two([out("timeout", "end")])
      run = waiting!(ctx, [put_in(asked, ["config", "timeout_minutes"], 60), go])
      assert {:ok, :second_person_needed} = decide(ctx, run)
      [approval] = Ash.read!(ApprovalsFixture.Approval, authorize?: false)
      assert DateTime.compare(DateTime.truncate(approval.deadline_at, :second), run.wake_at) == :eq
      due!(run)
      assert {:error, :too_late} = :admin |> someone(ctx.org) |> decide(run)
      minute()
      assert %{state: :succeeded} = now(run)
      assert approvals() == [{:cancelled, ctx.id, nil}]
    end

    test "cannot be saved for a named person, for the time limit, or without approvals", ctx do
      two = %{"second_person" => true}
      message = fn steps -> ctx |> save(steps) |> then(fn {:error, error} -> Exception.message(error) end) end
      assert message.([ask(%{"user_id" => ctx.id}, [out("yes", "end", two)])]) =~ "step 1 is refused: invalid_second_person"
      assert message.([ask(%{"role" => "admin", "timeout_minutes" => 5}, [out("yes", "end"), out("timeout", "end", two)])]) =~ "invalid_second_person"
      assert message.([step("w", "wait", %{"mode" => "for", "minutes" => 5}, [out("done", "end", two)])]) =~ "invalid_second_person"
      assert message.([ask(%{"role" => "admin"}, [out("yes", "end", %{"second_person" => "true"})])]) =~ "invalid_outcome"

      wired = Application.get_env(:samen_core, Approvals)
      Application.put_env(:samen_core, Approvals, [])
      refusal = message.(by_two())
      one_person = save(ctx, yes_no())
      Application.put_env(:samen_core, Approvals, wired)
      assert refusal =~ "step 1 is refused: approvals_not_configured"
      assert {:ok, _} = one_person
      assert {:ok, _} = save(ctx, by_two())
    end
  end

  describe "the question" do
    defp question(who, run), do: Decide.question(Map.get(who, :scope, who), run.id)

    test "holds the choices, the limit and the move number, and asking changes nothing", ctx do
      outcomes = [out("yes", "go", %{"label" => "Go ahead"}), out("no", "end"), out("timeout", "end")]
      run = waiting!(ctx, [%{ask(%{"role" => "admin", "timeout_minutes" => 60}, outcomes) | "title" => "May we?"}, probe("go")])
      admin = someone(:admin, ctx.org)

      assert {:ok, %{seq: 1, step: "ask", title: "May we?", until: until, choices: choices}} = question(admin, run)
      assert until == now(run).wake_at
      assert choices == [%{key: "yes", label: "Go ahead", second_person: false, first: nil}, %{key: "no", label: nil, second_person: false, first: nil}]
      refused_then_decided!(run, :ok, admin)
    end

    test "is refused as the decision is: a member, another organisation, a stopped workflow, a run that has moved on", ctx do
      run = waiting!(ctx, yes_no())
      admin = someone(:admin, ctx.org)
      assert {:error, :forbidden} = question(someone(:member, ctx.org), run)
      assert {:error, :not_found} = question(someone(:admin), run)
      edit!(run, %{status: :paused})
      assert {:error, :held} = question(admin, run)
      edit!(run, %{status: :active})
      assert {:ok, _question} = question(admin, run)
      assert {:ok, :decided} = decide(admin, run)
      assert {:error, :already_decided} = question(admin, run)
    end

    test "names the person who has made a choice of two", ctx do
      run = waiting!(ctx, by_two())
      [first, second] = for _ <- 1..2, do: someone(:admin, ctx.org)
      assert {:ok, %{choices: [%{key: "yes", second_person: true, first: nil}, %{key: "no", second_person: false}]}} = question(second, run)
      assert {:ok, :second_person_needed} = decide(first, run)
      assert {:ok, %{choices: [%{key: "yes", first: chosen_by}, %{key: "no", first: nil}]}} = question(second, run)
      assert chosen_by == first.id
    end

    test "is one a holder of a higher role answers as well" do
      assert Enum.sort(Decide.answers_to(:owner)) == [:admin, :member, :owner]
      assert Enum.sort(Decide.answers_to(:admin)) == [:admin, :member]
      assert Decide.answers_to(:member) == [:member]
      assert Decide.answers_to(:viewer) == []
      assert Decide.answers_to(nil) == []
    end
  end

  # The memberships of an app as a resource, which nobody reads without the framework's own right.
  defmodule Member do
    use Ash.Resource, domain: Samen.Automation.DecideTest.Members, data_layer: Ash.DataLayer.Ets, authorizers: [Ash.Policy.Authorizer]

    attributes do
      uuid_primary_key(:id)
      attribute(:org_id, :uuid, public?: true)
      attribute(:user_id, :uuid, public?: true)
      attribute(:role, :atom, public?: true)
      attribute(:status, :string, public?: true, default: "active")
      attribute(:inserted_at, :utc_datetime, public?: true, default: &DateTime.utc_now/0)
    end

    actions do
      defaults([:read, create: :*])
    end

    policies do
      policy always() do
        forbid_if(always())
      end
    end
  end

  defmodule Members do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Samen.Automation.DecideTest.Member)
    end
  end

  # The seam of most of these tests is a function, which cannot be asked for a list; more about the memberships of a resource is in samen_web
  # (`Samen.Web.AutomationRunsTest`).
  describe "the notification" do
    alias SamenCore.Support.NotificationFixture.{Notification, NotificationPreference}

    setup do
      before = Application.get_env(:samen_core, Samen.Notifications.Engine)
      Application.put_env(:samen_core, Samen.Notifications.Engine, notification_module: Notification, preference_module: NotificationPreference, repo: TestRepo)
      on_exit(fn -> if before, do: Application.put_env(:samen_core, Samen.Notifications.Engine, before), else: Application.delete_env(:samen_core, Samen.Notifications.Engine) end)
    end

    defp told(ctx) do
      Notification
      |> Ash.Query.filter(org_id == ^ctx.org and event_type == "workflow_decision")
      |> Ash.Query.ensure_selected([:rendered_body])
      |> Ash.read!(authorize?: false)
    end

    test "goes to the named person, with the ids of the run and nothing of its content", ctx do
      named = someone(:viewer, ctx.org)
      run = waiting!(ctx, [%{ask(%{"user_id" => named.id}, [out("yes", "end")]) | "title" => "Secret title"}])
      assert [%{recipient_id: recipient, metadata: metadata} = told] = told(ctx)
      assert recipient == named.id
      assert %{"run_id" => run_id, "workflow_id" => workflow_id} = metadata
      assert {run_id, workflow_id} == {run.id, run.workflow.id}
      refute inspect(metadata) =~ "Secret"
      assert to_string(told.channel) == "in_app"
    end

    test "comes also when the run gets to the step later on", ctx do
      named = someone(:member, ctx.org)
      {:ok, _workflow} = save(ctx, [probe("before", "ask"), ask(%{"user_id" => named.id}, [out("yes", "end")])])
      Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
      AutomationDrain.all()
      assert [%{recipient_id: recipient}] = told(ctx)
      assert recipient == named.id
    end

    test "goes to the owner when the app cannot list its members, and only when the owner can decide", ctx do
      waiting!(ctx, yes_no())
      assert [%{recipient_id: recipient}] = told(ctx)
      assert recipient == ctx.id

      low = someone(:member)
      waiting!(low, yes_no())
      assert told(low) == []
    end

    test "goes to every active member who holds the role, in the organization of the run and nowhere else", ctx do
      wired = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      on_exit(fn -> Application.put_env(:samen_core, Samen.Identity.ActiveMember, wired) end)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, membership: Member)
      member = fn role, more -> Member |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: ctx.org, user_id: Ash.UUID.generate(), role: role}, more), authorize?: false) |> Ash.create!() end

      member.(:owner, %{user_id: ctx.id})
      admin = member.(:admin, %{})
      member.(:member, %{})
      member.(:admin, %{status: "suspended"})
      member.(:admin, %{org_id: Ash.UUID.generate()})

      waiting!(ctx, yes_no())
      assert ctx |> told() |> Enum.map(& &1.recipient_id) |> Enum.sort() == Enum.sort([ctx.id, admin.user_id])
    end

    test "goes to the owner of this workflow, not of another one of the organization", ctx do
      {:ok, other} = save(%{ctx | id: someone(:admin, ctx.org).id}, yes_no())
      other |> Ash.Changeset.for_update(:update, %{status: :paused}, authorize?: false) |> Ash.update!()
      waiting!(ctx, yes_no())
      assert [%{recipient_id: recipient}] = told(ctx)
      assert recipient == ctx.id
    end

    test "is no failure in an app without notifications; one that cannot be written is", ctx do
      run = waiting!(ctx, yes_no())
      job = %Oban.Job{args: %{"run_id" => run.id, "org_id" => ctx.org, "seq" => 1}}
      ask = fn engine ->
        Application.put_env(:samen_core, Samen.Notifications.Engine, engine)
        capture_log(fn -> assert :ok = Samen.Automation.AskWorker.perform(job) end)
      end

      refute ask.([]) =~ "automation_notice"
      assert ask.(notification_module: __MODULE__.NoTable, repo: TestRepo) =~ "automation_notice"
    end

    test "is not sent for a run that has moved on, nor for a wait nobody ends", ctx do
      run = waiting!(ctx, yes_no())
      assert [_told] = told(ctx)
      assert {:ok, :decided} = decide(ctx, run)
      assert :ok = Samen.Automation.AskWorker.perform(%Oban.Job{args: %{"run_id" => run.id, "org_id" => ctx.org, "seq" => 1}})
      assert [_same] = told(ctx)

      edit!(run, %{status: :paused})
      {:ok, _workflow} = save(ctx, [step("pause", "wait", %{"mode" => "for", "minutes" => 5}, [out("done", "end")])])
      Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "t", priority: :high}, authorize?: false) |> Ash.create!()
      %{rows: [[before]]} = TestRepo.query!("SELECT count(*) FROM oban_jobs WHERE worker = 'Samen.Automation.AskWorker'")
      AutomationDrain.all()
      assert %{rows: [[^before]]} = TestRepo.query!("SELECT count(*) FROM oban_jobs WHERE worker = 'Samen.Automation.AskWorker'")
    end

    test "is tried again when the people could not be looked up", ctx do
      named = someone(:member, ctx.org)
      run = waiting!(ctx, [ask(%{"user_id" => named.id}, [out("yes", "end")])])
      job = %Oban.Job{args: %{"run_id" => run.id, "org_id" => ctx.org, "seq" => 1}}
      wired = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, membership: {__MODULE__, :down})
      capture_log(fn -> assert {:error, :unavailable} = Samen.Automation.AskWorker.perform(job) end)
      assert length(told(ctx)) == 1
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, wired)
      assert :ok = Samen.Automation.AskWorker.perform(job)
      assert length(told(ctx)) == 2
    end

    def down(_person, _org), do: raise("down")
  end

  describe "the save" do
    test "takes a named person who is an active member of the organisation", ctx do
      elsewhere = someone(:owner)
      assert {:error, error} = save(ctx, yes_no(%{"user_id" => elsewhere.id}))
      assert Exception.message(error) =~ "step 1 is refused: not_a_member"
      assert {:ok, workflow} = save(ctx, yes_no(%{"user_id" => ctx.id}))

      # A later save knows the organisation of the row, also when the row was read without it.
      workflow = Workflow |> Ash.Query.filter(id == ^workflow.id) |> Ash.read_one!(authorize?: false)
      change = &(workflow |> Ash.Changeset.for_update(:update, %{steps: yes_no(%{"user_id" => &1})}, authorize?: false) |> Ash.update())
      assert {:error, _not_a_member} = change.(elsewhere.id)
      assert {:ok, _} = change.(someone(:viewer, ctx.org).id)
    end

    test "is refused when the membership cannot be looked up", ctx do
      seam = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, [])
      answer = save(ctx, yes_no(%{"user_id" => ctx.id}))
      Application.put_env(:samen_core, Samen.Identity.ActiveMember, seam)
      assert {:error, error} = answer
      assert Exception.message(error) =~ "member_not_checked"
    end
  end

  describe "the note" do
    defmodule DenyAllGrant do
      @moduledoc "A grant checker that never approves."
      @behaviour Samen.Reveal.Grant
      @impl true
      def granted?(_ctx), do: false
    end

    defp noted!(ctx, steps \\ yes_no()) do
      run = waiting!(ctx, steps)
      assert {:ok, :decided} = decide(ctx, run, "yes", note: "  #{@note} ")
      Transition |> Ash.Query.filter(run_id == ^run.id and seq == 2) |> Ash.Query.select([:id, :org_id, :note]) |> Ash.read_one!(authorize?: false)
    end

    test "GREEN: the tenant plane reads it", ctx do
      assert_plane_clear!(resolve_on_plane(noted!(ctx), Transition, :tenant, repo: TestRepo).note, @note)
    end

    test "RED: the operator plane without a grant sees the mask", ctx do
      assert_plane_masked!(resolve_on_plane(noted!(ctx), Transition, :operator, repo: TestRepo, grant: DenyAllGrant).note, @note)
    end

    test "SABOTAGE TWIN: the same row on the tenant plane is found as a leak", ctx do
      move = noted!(ctx)
      refute to_string(resolve_on_plane(move, Transition, :operator, repo: TestRepo, grant: DenyAllGrant).note) == @note
      assert_leak_detected!(resolve_on_plane(move, Transition, :tenant, repo: TestRepo).note, @note)
    end

    test "is in the vault and nowhere else: no row, job, audit entry or log line has its text", ctx do
      log = capture_log([level: :debug], fn -> noted!(ctx) end)
      refute log =~ @note

      for {table, column} <- [{"atr_transition", "atr_transition"}, {"sar_run", "sar_run"}, {"oban_jobs", "oban_jobs"}, {"aud_event", "aud_event"}, {"aud_chain", "aud_chain"}, {"apv_approval", "apv_approval"}] do
        assert TestRepo.query!("SELECT count(*) FROM #{table} WHERE #{column}::text LIKE $1", ["%#{@note}%"]).rows == [[0]], table
      end

      # The control: the row holds a token, so there is a note to find.
      assert [["vt_" <> _]] = TestRepo.query!("SELECT pii_atr_note FROM atr_transition WHERE pii_atr_note IS NOT NULL").rows
    end

    test "belongs to the click that moves the run", ctx do
      run = waiting!(ctx, by_two())
      assert {:error, :note_too_early} = decide(ctx, run, "yes", note: @note)
      assert approvals() == []
      assert {:ok, :second_person_needed} = decide(ctx, run)
      assert {:ok, :decided} = :admin |> someone(ctx.org) |> decide(run, "yes", note: @note)
      move = Transition |> Ash.Query.filter(run_id == ^run.id and seq == 2) |> Ash.Query.select([:id, :org_id, :note]) |> Ash.read_one!(authorize?: false)
      assert_plane_clear!(resolve_on_plane(move, Transition, :tenant, repo: TestRepo).note, @note)
    end

    test "is text of at most 2,000 characters, or there is none", ctx do
      run = waiting!(ctx, yes_no())
      for bad <- [String.duplicate("a", 2_001), <<255>>, 7], do: assert({:error, :invalid_note} = decide(ctx, run, "yes", note: bad))
      assert {:ok, :decided} = decide(ctx, run, "yes", note: String.duplicate("a", 2_000))
      run = waiting!(ctx, yes_no())
      assert {:ok, :decided} = decide(ctx, run, "yes", note: "  ")
      assert TestRepo.query!("SELECT count(*) FROM atr_transition WHERE pii_atr_note IS NOT NULL").rows == [[1]]
    end
  end
end
