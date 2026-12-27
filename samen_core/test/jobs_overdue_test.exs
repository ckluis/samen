defmodule Samen.Jobs.OverdueTest do
  @moduledoc """
  What is more than a day late waits for a person (`Samen.Jobs.OverdueHold`), and that person's answer
  (`Samen.Jobs.Overdue`, `mix samen.jobs.overdue`). Real rows, real scans, over every resource that ships a scan.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Ash.Query

  alias Mix.Tasks.Samen.Jobs.Overdue, as: Task
  alias Samen.AI.Agent.Run
  alias Samen.Jobs.{Overdue, OverdueReportWorker, Triggers}
  alias SamenCore.Support.{AutomationFixture, OutreachFixture}
  alias SamenCore.Support.AutomationFixture.{Escalation, Reminder, Workflow}
  alias SamenCore.Support.NotificationFixture.Notification
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence}
  alias SamenCore.TestRepo

  @domains [AutomationFixture, OutreachFixture, Samen.AI.Domain]
  @resources [Workflow, Reminder, Escalation, Enrollment, Run]
  @week 7 * 24 * 3600
  @minute 60

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    previous = Application.get_env(:samen_core, Samen.Notifications.Engine)
    domains = Application.fetch_env!(:samen_core, :host_domains)
    Application.put_env(:samen_core, :host_domains, @domains)

    Application.put_env(:samen_core, Samen.Notifications.Engine,
      notification_module: Notification,
      preference_module: SamenCore.Support.NotificationFixture.NotificationPreference,
      repo: TestRepo
    )

    on_exit(fn ->
      Application.put_env(:samen_core, :host_domains, domains)

      if previous,
        do: Application.put_env(:samen_core, Samen.Notifications.Engine, previous),
        else: Application.delete_env(:samen_core, Samen.Notifications.Engine)
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  defp ago(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.truncate(:second)

  defp create!(resource, action, attrs), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create!(authorize?: false)
  defp update!(record, action, attrs), do: record |> Ash.Changeset.for_update(action, attrs, authorize?: false) |> Ash.update!(authorize?: false)
  defp reload(%resource{id: id}), do: Ash.get!(resource, id, authorize?: false)

  # One row of `resource` that fell due `late` seconds ago.
  defp row!(Workflow, org, late) do
    create!(Workflow, :create, %{
      org_id: org,
      name: "wf-#{System.unique_integer([:positive])}",
      status: :active,
      trigger_kind: :schedule,
      schedule_cron: "0 * * * *",
      next_fire_at: ago(late)
    })
  end

  defp row!(Reminder, org, late) do
    create!(Reminder, :schedule, %{org_id: org, recipient_id: org, subject_ref: "samen:x:1", remind_at: ago(late), note: "n"})
  end

  defp row!(Escalation, org, late) do
    chain = for minutes <- [0, 30], do: %{"after_minutes" => minutes, "recipient" => "org", "channel" => "in_app"}
    key = "k-#{System.unique_integer([:positive])}"
    create!(Escalation, :open, %{org_id: org, kind: "test", dedupe_key: key, subject_ref: "samen:x:1", deadline_at: ago(late), chain: chain})
  end

  defp row!(Enrollment, org, late) do
    sequence = create!(Sequence, :create, %{org_id: org, name: "s", status: :active, steps: [%{"delay_minutes" => 0, "subject" => "a", "body" => "b"}]})

    Enrollment
    |> create!(:enroll, %{org_id: org, sequence_id: sequence.id, person_id: Ash.UUID.generate()})
    |> update!(:system_advance, %{next_send_at: ago(late)})
  end

  defp row!(Run, org, late) do
    create!(Run, :start, %{
      org_id: org,
      agent: "a",
      owner_id: "u",
      transcript: Jason.encode!(%{"goal" => "g", "lines" => []}),
      next_turn_at: ago(late),
      max_turns: 1,
      max_tool_calls: 1,
      max_input_tokens: 1_000,
      max_output_tokens: 1_000,
      deadline_seconds: 60,
      context_cutoff_tokens: 700
    })
  end

  defp due_at(%resource{} = row), do: Map.fetch!(row, Samen.Jobs.OverdueHold.due_attribute(resource))
  defp jobs(resource), do: Enum.filter(TestRepo.all(Oban.Job), &String.starts_with?(&1.worker, inspect(resource) <> "."))
  defp notified(org), do: Notification |> Ash.Query.filter(org_id == ^org) |> Ash.count!(authorize?: false)

  # The scheduler's own pass over one resource, without running what it enqueues.
  defp scan(resource), do: for(%{resource: ^resource, scheduler: scheduler} <- Triggers.scans(@domains), do: scheduler.perform(%Oban.Job{args: %{}}))

  for resource <- @resources do
    test "#{inspect(resource)}: a row a week late is held; one a minute late is picked up", %{org: org} do
      resource = unquote(resource)
      old = row!(resource, org, @week)
      scan(resource)
      assert jobs(resource) == []

      fresh = row!(resource, org, @minute)
      scan(resource)
      assert [%{args: %{"primary_key" => %{"id" => id}}}] = jobs(resource)
      assert id == fresh.id

      assert [%{id: held, org_id: ^org}] = Overdue.held(resource)
      assert held == old.id
    end

    test "#{inspect(resource)}: releasing a held row lets the scan pick it up; dropping it ends it", %{org: org} do
      resource = unquote(resource)
      [released, dropped] = [row!(resource, org, @week), row!(resource, org, @week)]

      assert {:ok, 1} = Overdue.release(resource, [released.id])
      assert {:ok, 1} = Overdue.drop(resource, [dropped.id])
      assert Overdue.held(resource) == []

      scan(resource)
      assert [%{args: %{"primary_key" => %{"id" => id}}}] = jobs(resource)
      assert id == released.id
    end

    test "#{inspect(resource)}: no person of the app releases or drops, the operator does", %{org: org} do
      resource = unquote(resource)
      row = row!(resource, org, @week)

      for action <- [:release_held, :drop_held] do
        actor = %{id: "u", org_id: org, role: :owner, kind: :tenant, plane: :tenant}
        assert {:error, %Ash.Error.Forbidden{}} = row |> Ash.Changeset.for_update(action, %{}, actor: actor) |> Ash.update(actor: actor)
      end

      assert {:ok, 1} = Overdue.release(resource, :all)
    end
  end

  test "a job that waited in the queue until its row was a day late does nothing", %{org: org} do
    reminder = row!(Reminder, org, @minute)
    scan(Reminder)
    held = ago(@week)
    TestRepo.query!("UPDATE arm_reminder SET arm_remind_at = $1 WHERE arm_id = $2", [held, Ecto.UUID.dump!(reminder.id)])
    Oban.drain_queue(queue: :automation_timers)
    assert reload(reminder).state == :scheduled
    assert notified(org) == 0

    {:ok, 1} = Overdue.release(Reminder, [reminder.id])
    scan(Reminder)
    Oban.drain_queue(queue: :automation_timers)
    assert reload(reminder).state == :sent
    assert notified(org) == 1
  end

  test "a released escalation keeps the distance between its steps", %{org: org} do
    escalation = row!(Escalation, org, @week)
    assert {:ok, 1} = Overdue.release(Escalation, [escalation.id])

    released = reload(escalation)
    assert abs(DateTime.diff(released.deadline_at, DateTime.utc_now())) <= 5
    scan(Escalation)
    Oban.drain_queue(queue: :automation_timers)
    advanced = reload(escalation)
    assert advanced.state == :escalating
    assert DateTime.diff(advanced.next_action_at, released.deadline_at) == 30 * 60
  end

  test "a dropped schedule goes on with its next time and a dropped reminder is cancelled, with no notification", %{org: org} do
    [workflow, reminder] = [row!(Workflow, org, @week), row!(Reminder, org, @week)]
    assert {:ok, 1} = Overdue.drop(Workflow, :all)
    assert {:ok, 1} = Overdue.drop(Reminder, :all)

    assert DateTime.compare(reload(workflow).next_fire_at, DateTime.utc_now()) == :gt
    assert reload(workflow).status == :active
    assert reload(reminder).state == :cancelled
    assert notified(org) == 0
  end

  test "an agent's proposal whose deadline lapsed long ago is still ended by the scan, and never counts as held", %{org: org} do
    run = Run |> row!(org, @minute) |> update!(:begin, %{next_turn_at: ago(@minute)}) |> update!(:park, %{next_turn_at: ago(@week)})
    assert Overdue.held(Run) == []
    scan(Run)
    assert [%{worker: "Samen.AI.Agent.Run.AgentProposalExpiryWorker", args: %{"primary_key" => %{"id" => id}}}] = jobs(Run)
    assert id == run.id
  end

  test "an answer to a row that is not held changes nothing and names it", %{org: org} do
    fresh = row!(Reminder, org, @minute)
    old = row!(Reminder, org, @week)
    assert {:error, {1, [refused]}} = Overdue.release(Reminder, [fresh.id, old.id])
    assert refused == fresh.id
    assert due_at(reload(fresh)) == due_at(fresh)

    for action <- [:release_held, :drop_held] do
      assert {:error, error} = fresh |> Ash.Changeset.for_update(action, %{}, authorize?: false) |> Ash.update(authorize?: false)
      assert Exception.message(error) =~ "is not held"
    end

    assert reload(fresh).state == :scheduled

    # The list was read before somebody else answered: the second answer is refused as stale.
    stale = row!(Reminder, org, @week)
    {:ok, 1} = Overdue.release(Reminder, [stale.id])
    assert {:error, _} = stale |> Ash.Changeset.for_update(:drop_held, %{}, authorize?: false) |> Ash.update(authorize?: false)
    assert reload(stale).state == :scheduled
  end

  describe "the report" do
    test "counts what will run and what is held, for each scan, and changes nothing", %{org: org} do
      rows = [row!(Reminder, org, @week), row!(Reminder, org, @week), row!(Reminder, org, @minute)]
      # A read puts a page cursor in the metadata, which is another one each time.
      stored = fn -> Enum.map(rows, &Map.delete(reload(&1), :__metadata__)) end
      before = stored.()

      lines = Task.show(Triggers.scans(), 10)
      assert "#{inspect(Reminder)} reminder_due: 1 due, 2 held" in lines
      assert "#{inspect(Workflow)} schedule_scan: 0 due, 0 held" in lines
      assert Enum.count(lines, &(&1 =~ "held #{inspect(Reminder)} ")) == 2
      assert stored.() == before
    end

    test "the hourly report warns while something is held, with counts and names only; it is silent otherwise", %{org: org} do
      assert capture_log(fn -> assert :ok = OverdueReportWorker.perform(%Oban.Job{}) end) == ""
      row!(Reminder, org, @week)
      log = capture_log(fn -> assert :ok = OverdueReportWorker.perform(%Oban.Job{}) end)
      assert log =~ "1 overdue row(s) held by #{inspect(Reminder)} reminder_due"
      refute log =~ org
    end

    test "an answer names its resource and its rows; anything less is refused" do
      assert Task.request([]) == :show
      assert Task.request(release: true, resource: "R", id: "1", id: "2") == {:release, "R", ["1", "2"]}
      assert Task.request(drop: true, resource: "R", all: true) == {:drop, "R", :all}

      for opts <- [[release: true], [release: true, resource: "R"], [release: true, drop: true, resource: "R", all: true], [release: true, resource: "R", id: "1", all: true], [resource: "R"], [all: true]] do
        assert_raise Mix.Error, ~r/pass --release or --drop/, fn -> Task.request(opts) end
      end
    end
  end
end
