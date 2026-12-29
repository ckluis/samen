defmodule Samen.Suites.ScansWhileOffTest do
  @moduledoc """
  The scans of a suite that is off (`Samen.Suites`, ADR-059 §6): nothing is enqueued, a job that was waiting in the queue ends without an
  error and without touching its row, and the row is found again when the suite is on. Real rows, the real schedulers and workers.
  """
  use ExUnit.Case, async: false

  alias Samen.Jobs.Triggers
  alias SamenCore.Support.{ApprovalsFixture, AutomationFixture, SuiteSwitch}
  alias SamenCore.Support.AutomationFixture.{Escalation, Reminder, Workflow}
  alias SamenCore.Support.NotificationFixture
  alias SamenCore.TestRepo

  @domains [AutomationFixture, ApprovalsFixture]

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    before = for key <- [:host_domains, Samen.Notifications.Engine], do: {key, Application.fetch_env(:samen_core, key)}
    Application.put_env(:samen_core, :host_domains, @domains)

    Application.put_env(:samen_core, Samen.Notifications.Engine,
      notification_module: NotificationFixture.Notification,
      preference_module: NotificationFixture.NotificationPreference,
      repo: TestRepo
    )

    on_exit(fn ->
      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:samen_core, key, value)
          :error -> Application.delete_env(:samen_core, key)
        end
      end
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  defp due, do: DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)
  defp create!(resource, action, attrs), do: resource |> Ash.Changeset.for_create(action, attrs, authorize?: false) |> Ash.create!(authorize?: false)

  defp row!(Workflow, org),
    do: create!(Workflow, :create, %{org_id: org, name: "w", status: :active, trigger_kind: :schedule, schedule_cron: "0 * * * *", next_fire_at: due()})

  defp row!(Reminder, org), do: create!(Reminder, :schedule, %{org_id: org, recipient_id: org, subject_ref: "samen:x:1", remind_at: due(), note: "n"})

  defp row!(Escalation, org) do
    chain = for minutes <- [0, 30], do: %{"after_minutes" => minutes, "recipient" => "org", "channel" => "in_app"}
    create!(Escalation, :open, %{org_id: org, kind: "test", dedupe_key: "k", subject_ref: "samen:x:1", deadline_at: due(), chain: chain})
  end

  # the row as the database holds it
  defp stored(%resource{id: id}), do: TestRepo.get!(resource, id) |> Map.take(Enum.map(Ash.Resource.Info.attributes(resource), & &1.name))
  defp jobs(resource), do: Enum.filter(TestRepo.all(Oban.Job), &String.starts_with?(&1.worker, inspect(resource) <> "."))

  defp scan(resource) do
    for %{resource: ^resource, scheduler: scheduler} <- Triggers.scans(@domains), do: assert(:ok = scheduler.perform(%Oban.Job{args: %{}}))
  end

  defp drain(resource), do: Oban.drain_queue(queue: AshOban.Info.oban_triggers(resource) |> hd() |> Map.fetch!(:queue))

  test "a job that waited ends with no error and its row as it was; the row is found when the suite is on, for each scan of a suite", %{org: org} do
    for {resource, suite} <- [{Workflow, :automation}, {Reminder, :automation}, {Escalation, :automation}] do
      row = row!(resource, org)
      scan(resource)
      assert [%{state: "available"}] = jobs(resource)
      before = stored(row)

      SuiteSwitch.off!([suite])
      assert %{cancelled: 1, success: 0, failure: 0, discard: 0} = drain(resource)
      # cancelled is an end: it is not tried again, and the `on_error` action of the scan does not run
      assert [%{state: "cancelled", attempt: 1}] = jobs(resource)
      assert stored(row) == before

      # the scan itself finds nothing, also in a crontab the app wrote
      scan(resource)
      assert [_the_first] = jobs(resource)

      # CONTROL: on again, the same scan finds the row, and its job does its work
      SuiteSwitch.on!()
      scan(resource)
      assert [_first, _second] = jobs(resource)
      assert %{success: 1, failure: 0} = drain(resource)
      assert stored(row) != before
    end
  end

  test "only the scan finds nothing: a read of the framework's own finds the rows of a suite that is off", %{org: org} do
    %{id: id} = row!(Reminder, org)
    scanned = fn -> Reminder |> Ash.Query.set_context(%{private: %{ash_oban?: true}}) |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) end
    SuiteSwitch.off!([:automation])
    assert [%{id: ^id}] = Ash.read!(Reminder, authorize?: false)
    assert scanned.() == []
    # CONTROL
    SuiteSwitch.on!()
    assert scanned.() == [id]
  end

  test "the crontab has no scan of a suite that is off; the others stay, and all of them do while another suite is off" do
    schedulers = fn -> for {Oban.Plugins.Cron, opts} <- Samen.Jobs.install_defaults(plugins: [Oban.Plugins.Cron])[:plugins], {_cron, worker} <- opts[:crontab], do: worker end
    assert Reminder.ReminderDueScheduler in schedulers.()

    SuiteSwitch.off!([:automation])
    refute Reminder.ReminderDueScheduler in schedulers.()
    assert ApprovalsFixture.Approval.ExpireScanScheduler in schedulers.()

    SuiteSwitch.off!([:outreach])
    assert Reminder.ReminderDueScheduler in schedulers.()
  end
end
