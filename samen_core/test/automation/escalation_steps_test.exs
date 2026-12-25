defmodule Samen.Automation.EscalationStepsTest do
  @moduledoc """
  A tenant's escalation as a wait and a notice (ADR-061 D37): what the steps are, what a run of them does, and how a stored
  workflow gets them while the release before still reads its list of actions. Every refusal has a control beside it.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Samen.Automation.{Action, Convert, Steps}
  alias Samen.Automation.Steps.{Unfold, Validate}
  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{AgentMembershipFixture, AutomationCorpus, AutomationDrain, AutomationFixture, AutomationReleaseBefore}
  alias SamenCore.Support.AutomationCorpus.Trace
  alias SamenCore.Support.AutomationFixture.{Escalation, Run, Target, Workflow}
  alias SamenCore.TestRepo

  @target_key "SamenCore.Support.AutomationFixture.Target"

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    AutomationCorpus.setup!()
    [org, owner] = [Ash.UUID.generate(), Ash.UUID.generate()]
    AgentMembershipFixture.register(owner, org, :admin)
    %{org: org, owner: owner}
  end

  defp probe(name), do: %{"kind" => "corpus_probe", "name" => name}
  defp escalate(more \\ %{}), do: Map.merge(%{"kind" => "escalate", "deadline_minutes" => 60}, more)
  defp notice(recipient \\ "org"), do: %{"kind" => "notify", "recipient" => recipient, "event_type" => "escalation_step"}
  defp unfold(actions), do: with({:ok, %{steps: steps}} <- Steps.from_flat(%{actions: actions}), do: Unfold.steps(steps))

  # Each step as its key, what it does and where it leads.
  defp shown({:ok, steps}), do: Enum.map(steps, &{&1["key"], &1["config"]["minutes"] || &1["config"]["actions"], Map.new(&1["outcomes"], fn way -> {way["key"], way["to"]} end)})

  defp create!(ctx, attrs) do
    base = %{org_id: ctx.org, owner_id: ctx.owner, name: "Follow up", status: :active, trigger_kind: :resource_event, event: :created, resource_key: @target_key}
    Workflow |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), authorize?: false) |> Ash.create!() |> reload()
  end

  # As the release before stored it.
  defp from_before!(ctx, actions) do
    workflow = create!(ctx, %{})
    TestRepo.query!("UPDATE awf_workflow SET awf_actions = $1, awf_steps = NULL, awf_steps_from_digest = NULL WHERE awf_id = $2", [actions, Ecto.UUID.dump!(workflow.id)])
    reload(workflow)
  end

  defp reload(%resource{id: id}), do: resource |> Ash.Query.filter(id == ^id) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read_one!(authorize?: false)
  defp target!(ctx), do: Target |> Ash.Changeset.for_create(:create, %{org_id: ctx.org, title: "a private title", priority: :high}, authorize?: false) |> Ash.create!()
  defp fire!(ctx), do: ctx |> target!() |> tap(fn _ -> AutomationDrain.all() end)
  defp rows(resource, ctx), do: resource |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false)
  defp ran, do: for({:run, name, _index} <- Trace.all(), do: name)
  defp notices(ctx) do
    module = Application.get_env(:samen_core, Samen.Notifications.Engine)[:notification_module]
    module |> Ash.Query.filter(org_id == ^ctx.org) |> Ash.Query.ensure_selected([:rendered_body]) |> Ash.read!(authorize?: false)
  end

  # One minute of the clock, at which every wait is due.
  defp due! do
    TestRepo.query!("UPDATE sar_run SET sar_wake_at = $1 WHERE sar_wake_at IS NOT NULL", [DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)])
    minute()
  end

  defp minute do
    for %{resource: resource, scheduler: scheduler} <- Triggers.scans([AutomationFixture]), resource in [Run, Escalation], do: :ok = scheduler.perform(%Oban.Job{args: %{}})
    Oban.drain_queue(queue: :automation_timers)
    AutomationDrain.all()
  end

  describe "the steps of an escalation" do
    test "are the other actions at once, a wait until the deadline, and a notice" do
      assert shown(unfold([escalate()])) == [{"s1", 60, %{"done" => "notice_1"}}, {"notice_1", [notice()], %{"ok" => "end", "failed" => "end_failed"}}]

      assert shown(unfold([probe("a"), escalate(), probe("b")])) == [
               {"s1", [probe("a"), probe("b")], %{"ok" => "wait_1", "failed" => "end_failed"}},
               {"wait_1", 60, %{"done" => "notice_1"}},
               {"notice_1", [notice()], %{"ok" => "end", "failed" => "end_failed"}}
             ]

      # No wait for a deadline that is now; without an escalation nothing changes.
      assert shown(unfold([escalate(%{"deadline_minutes" => 0})])) == [{"s1", [notice()], %{"ok" => "end", "failed" => "end_failed"}}]
      assert {:ok, [%{"key" => "s1"}]} = unfold([probe("a")])
    end

    test "tell each person of the chain at their time after the deadline, and go on when one cannot be told" do
      someone = Ash.UUID.generate()
      chain = [%{"after_minutes" => 5, "recipient" => "owner"}, %{"after_minutes" => 30, "recipient" => someone, "channel" => "email"}, %{"after_minutes" => 30}]

      assert shown(unfold([escalate(%{"chain" => chain})])) == [
               {"s1", 60, %{"done" => "notice_1"}},
               {"notice_1", [notice("owner")], %{"ok" => "wait_1", "failed" => "wait_1"}},
               {"wait_1", 30, %{"done" => "notice_2"}},
               {"notice_2", [Map.put(notice(someone), "channel", "email")], %{"ok" => "notice_3", "failed" => "notice_3"}},
               {"notice_3", [notice()], %{"ok" => "end", "failed" => "end_failed"}}
             ]

      # Two in one list were one: the people of the first, at the deadline of the last.
      assert unfold([escalate(%{"chain" => chain}), escalate(%{"deadline_minutes" => 10})]) == unfold([escalate(%{"chain" => chain, "deadline_minutes" => 10})])
    end

    test "are steps that a save accepts; settings no escalation runs with, and a wait of more than a year, give none" do
      for actions <- [[escalate()], [probe("a"), escalate(%{"chain" => [%{}, %{"after_minutes" => 1.5}]})]],
          {:ok, steps} = unfold(actions),
          do: assert(Validate.check(steps, @target_key) == :ok)

      for config <- [%{"deadline_minutes" => nil}, %{"deadline_minutes" => -1}, %{"chain" => ["owner"]}, %{"chain" => %{}}], do: assert(unfold([escalate(config)]) == {:error, :invalid_escalation})
      assert {:ok, _} = unfold([escalate(%{"deadline_minutes" => 365 * 24 * 60})])
      assert unfold([escalate(%{"deadline_minutes" => 365 * 24 * 60 + 1})]) == {:error, :wait_too_long}
    end

    test "take the place of the last step of a workflow; one that goes on beside its escalation keeps it" do
      {:ok, %{steps: [last]}} = Steps.from_flat(%{actions: [probe("b"), escalate()]})
      first = %{"key" => "wait_1", "kind" => "wait", "title" => nil, "config" => %{"mode" => "for", "minutes" => 5}, "outcomes" => [%{"key" => "done", "label" => nil, "to" => "s1"}]}
      assert {:ok, steps} = Unfold.steps([first, last])
      assert Enum.map(steps, & &1["key"]) == ["wait_1", "s1", "wait_2", "notice_1"]

      goes_on = put_in(last, ["outcomes", Access.at(0), "to"], "wait_1")
      assert Unfold.steps([goes_on, %{first | "outcomes" => [%{"key" => "done", "label" => nil, "to" => "end"}]}]) == {:error, :goes_on}
    end
  end

  describe "a run" do
    test "does the other actions at once and tells after the deadline, once, with a text that holds no id and nothing of the record", ctx do
      workflow = create!(ctx, %{actions: [probe("a"), escalate(%{"chain" => [%{"recipient" => "owner"}]})]})
      target = fire!(ctx)
      assert ran() == ["a"]
      assert [%{state: :waiting, current_step: "wait_1", wake_at: wake_at} = run] = rows(Run, ctx)
      assert_in_delta DateTime.diff(wake_at, DateTime.utc_now()), 3600, 5
      minute()
      assert notices(ctx) == []

      due!()
      minute()
      assert [%{event_type: "escalation_step", recipient_id: recipient, channel: :in_app, metadata: metadata, rendered_body: masked}] = notices(ctx)
      assert recipient == ctx.owner
      assert %{"run_id" => run_id, "workflow_id" => workflow_id} = metadata
      assert {run_id, workflow_id} == {run.id, workflow.id}
      assert [%{state: :succeeded}] = rows(Run, ctx)
      assert rows(Escalation, ctx) == []

      {:ok, text} = Samen.Vault.reveal(masked, TestRepo)
      assert text == ~s(The workflow "Follow up" reached the step "Escalation".)
      for hidden <- [run.id, workflow.id, target.id, ctx.org, "a private title", "vt_"], do: refute(text =~ hidden)
    end

    test "of a chain tells the next person when one has left the organisation", ctx do
      create!(ctx, %{actions: [escalate(%{"chain" => [%{"recipient" => Ash.UUID.generate()}, %{"after_minutes" => 10, "recipient" => "owner"}]})]})
      fire!(ctx)
      due!()
      assert notices(ctx) == []
      due!()
      assert [%{recipient_id: recipient}] = notices(ctx)
      assert recipient == ctx.owner
    end

    test "waits once for a record: another start in the meantime is skipped; another record waits for itself", ctx do
      workflow = create!(ctx, %{actions: [escalate()]})
      target = fire!(ctx)
      {:ok, _} = Samen.Automation.trigger_manual(%{workflow_id: workflow.id, org_id: ctx.org, record_id: target.id, resource_key: @target_key})
      AutomationDrain.all()
      assert Enum.sort(Enum.map(rows(Run, ctx), &{&1.state, &1.error_kind})) == [skipped: :already_open, waiting: nil]
      fire!(ctx)
      due!()
      assert length(notices(ctx)) == 2
    end
  end

  describe "a save" do
    test "of a list keeps the escalation for the release before and stores its steps; a new list gets new ones", ctx do
      list = [probe("a"), escalate()]
      workflow = create!(ctx, %{actions: list})
      assert {:ok, workflow.steps} == unfold(list)
      assert Steps.of_workflow(workflow) == {:ok, workflow.steps}
      assert AutomationReleaseBefore.reads(workflow, ["corpus_probe"]) == {:runs, list, []}

      workflow = workflow |> Ash.Changeset.for_update(:update, %{conditions: [%{"attribute" => "priority", "op" => "eq", "values" => ["high"]}]}, authorize?: false) |> Ash.update!() |> reload()
      assert {:ok, workflow.steps} == unfold(list)
      workflow = workflow |> Ash.Changeset.for_update(:update, %{actions: [probe("b")]}, authorize?: false) |> Ash.update!() |> reload()
      assert {:ok, workflow.steps} == unfold([probe("b")])
    end

    test "of steps refuses an escalation; its wait and its notice are accepted, and authors are not offered the kind", ctx do
      {:ok, %{steps: held}} = Steps.from_flat(%{actions: [escalate()]})
      assert Validate.check(held, @target_key) == {:error, [%{step: 1, reason: :escalation_in_steps}]}
      assert_raise Ash.Error.Invalid, ~r/escalation_in_steps/, fn -> create!(ctx, %{steps: held}) end
      {:ok, steps} = Unfold.steps(held)
      assert create!(ctx, %{steps: steps}).steps == steps
      assert Action.kinds() -- Action.offered_kinds() == ["escalate"]
    end

    test "where no run log is kept leaves the escalation as it was, because no run can wait there", ctx do
      config = Application.get_env(:samen_core, Samen.Automation)
      Application.put_env(:samen_core, Samen.Automation, Keyword.delete(config, :run_module))
      assert [%{"key" => "s1", "config" => %{"actions" => [%{"kind" => "escalate"}]}}] = create!(ctx, %{actions: [escalate()]}).steps
      Application.put_env(:samen_core, Samen.Automation, config)
      assert [_wait, _notice] = create!(ctx, %{actions: [escalate()]}).steps
    end
  end

  describe "a stored workflow" do
    test "opens an escalation as before until it is converted; then its runs wait, and the release before still reads its list", ctx do
      list = [probe("a"), escalate()]
      %{id: id} = workflow = from_before!(ctx, list)
      fire!(ctx)
      assert [%{state: :open}] = rows(Escalation, ctx)

      assert {:ok, %{converts: 1, current: 0, escalations: [%{id: ^id, reason: reason}]}} = Convert.dry_run()
      assert reason =~ "becomes a wait and a notice" and reason =~ "is skipped"
      assert {:ok, %{converted: 1, failed: []}} = Convert.convert()
      assert {:ok, %{current: 1, escalations: []}} = Convert.dry_run()
      assert {:ok, %{converted: 0}} = Convert.convert()

      fire!(ctx)
      assert [_the_one_from_before] = rows(Escalation, ctx)
      assert [:waiting] = for(%{state: :waiting} = run <- rows(Run, ctx), do: run.state)
      assert AutomationReleaseBefore.reads(reload(workflow), ["corpus_probe"]) == {:runs, list, []}
      assert {:ok, %{pauses: [], parks: 1}} = Convert.back_dry_run()
    end

    test "whose steps go on beside the escalation keeps it and is listed; one with nothing else is told apart", ctx do
      {:ok, [first]} = unfold([probe("a")])
      steps = [put_in(first, ["outcomes", Access.at(0), "to"], "s2"), %{first | "key" => "s2"}]
      beside = create!(ctx, %{steps: steps})
      held = put_in(steps, [Access.at(0), "config", "actions"], [escalate()])
      TestRepo.query!("UPDATE awf_workflow SET awf_steps = $1 WHERE awf_id = $2", [held, Ecto.UUID.dump!(beside.id)])
      alone = from_before!(ctx, [escalate()])

      assert {:ok, %{converted: 1, report: %{escalations: rows}}} = Convert.convert()
      reasons = Map.new(rows, &{&1.id, &1.reason})
      assert reasons[beside.id] =~ "stays; an admin replaces it"
      assert reasons[alone.id] == "its escalation becomes a wait and a notice"
      assert reload(beside).steps == held
    end
  end
end
