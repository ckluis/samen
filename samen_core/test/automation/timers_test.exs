defmodule Samen.Automation.TimersTest do
  @moduledoc """
  A saved schedule has a next time (`Samen.Automation.ScheduleArm`, ADR-039 §4.1), and a run whose job never came back is
  ended (`Samen.Automation.RunRecoveryWorker`, §4.6).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Automation.{RunRecord, RunRecoveryWorker, ScheduleArm}
  alias SamenCore.Support.AutomationFixture.{Run, Transition, Workflow}
  alias SamenCore.TestRepo

  setup do
    Samen.TestSandbox.shared!(TestRepo)
    previous = Application.get_env(:samen_core, Samen.Automation)
    Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, run_module: Run, transition_module: Transition, repo: TestRepo)

    on_exit(fn ->
      if previous, do: Application.put_env(:samen_core, Samen.Automation, previous), else: Application.delete_env(:samen_core, Samen.Automation)
    end)

    {:ok, org: Ash.UUID.generate()}
  end

  defp attrs(org, more), do: Map.merge(%{org_id: org, name: "w", status: :active, trigger_kind: :schedule, schedule_cron: "0 9 * * *"}, Map.new(more))
  defp create(org, more), do: Workflow |> Ash.Changeset.for_create(:create, attrs(org, more), authorize?: false) |> Ash.create()
  defp create!(org, more \\ []), do: with({:ok, wf} <- create(org, more), do: wf)
  defp update(wf, attrs), do: wf |> Ash.Changeset.for_update(:update, Map.new(attrs), authorize?: false) |> Ash.update()
  defp past, do: DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)

  describe "a saved schedule has a next time" do
    test "it is the next time of the cron expression; a workflow with another trigger has none", %{org: org} do
      wf = create!(org)
      assert wf.next_fire_at == ScheduleArm.next_fire("0 9 * * *", nil)
      assert DateTime.compare(wf.next_fire_at, DateTime.utc_now()) == :gt
      assert {wf.next_fire_at.hour, wf.next_fire_at.minute} == {9, 0}
      assert create!(org, trigger_kind: :manual).next_fire_at == nil
    end

    test "a new expression moves it; a rename keeps it; a caller's own time stands", %{org: org} do
      wf = create!(org)
      {:ok, moved} = update(wf, schedule_cron: "30 10 * * *")
      assert {moved.next_fire_at.hour, moved.next_fire_at.minute} == {10, 30}

      own = past()
      {:ok, set} = update(moved, next_fire_at: own)
      assert set.next_fire_at == own
      {:ok, renamed} = update(set, name: "renamed")
      assert renamed.next_fire_at == own
    end

    test "a stored schedule without a time gets one at the next save", %{org: org} do
      wf = create!(org)
      TestRepo.query!("UPDATE awf_workflow SET awf_next_fire_at = NULL WHERE awf_id = $1", [Ecto.UUID.dump!(wf.id)])
      {:ok, saved} = update(Ash.get!(Workflow, wf.id, authorize?: false), name: "again")
      assert saved.next_fire_at == wf.next_fire_at
    end

    test "resuming skips the times that passed during the pause; a time still ahead is kept", %{org: org} do
      paused = create!(org, status: :paused, next_fire_at: past())
      {:ok, resumed} = update(paused, status: :active)
      assert DateTime.compare(resumed.next_fire_at, DateTime.utc_now()) == :gt

      ahead = DateTime.utc_now() |> DateTime.add(90) |> DateTime.truncate(:second)
      {:ok, kept} = update(create!(org, status: :paused, next_fire_at: ahead), status: :active)
      assert kept.next_fire_at == ahead
    end

    test "an expression that is no schedule is refused, and an active schedule needs one; a draft may wait", %{org: org} do
      for cron <- ["every monday", "99 * * * *", nil] do
        assert {:error, error} = create(org, schedule_cron: cron)
        assert Exception.message(error) =~ "is not a schedule"
      end

      assert %{next_fire_at: nil} = draft = create!(org, status: :draft, schedule_cron: nil)
      assert {:error, _} = update(draft, status: :active)
      assert {:ok, %{next_fire_at: %DateTime{}}} = update(draft, status: :active, schedule_cron: "* * * * *")
    end
  end

  describe "the time zone of a schedule" do
    @july ~U[2026-07-01 12:00:00Z]

    test "a new schedule has one, and a workflow with another trigger gets it when it becomes a schedule", %{org: org} do
      assert create!(org).schedule_time_zone == "Etc/UTC"
      by_hand = create!(org, trigger_kind: :manual, schedule_cron: nil)
      assert by_hand.schedule_time_zone == nil
      {:ok, wf} = update(by_hand, trigger_kind: :schedule, schedule_cron: "0 9 * * *")
      assert wf.schedule_time_zone == "Etc/UTC"
    end

    test "the times are on its clock, and a new zone moves the next one", %{org: org} do
      wf = create!(org, schedule_time_zone: "Asia/Tokyo")
      assert {wf.next_fire_at.hour, wf.next_fire_at.minute} == {0, 0}
      {:ok, moved} = update(wf, schedule_time_zone: "Asia/Kolkata")
      assert {moved.next_fire_at.hour, moved.next_fire_at.minute} == {3, 30}
      {:ok, renamed} = update(moved, name: "renamed")
      assert {renamed.schedule_time_zone, renamed.next_fire_at} == {"Asia/Kolkata", moved.next_fire_at}
    end

    test "the scan goes on in it", %{org: org} do
      wf = create!(org, schedule_time_zone: "Asia/Tokyo", next_fire_at: past())
      Oban.Testing.with_testing_mode(:manual, fn -> wf |> Ash.Changeset.for_update(:dispatch_due, %{}, authorize?: false) |> Ash.update!() end)
      assert %{hour: 0, minute: 0} = Ash.get!(Workflow, wf.id, authorize?: false).next_fire_at
    end

    test "a workflow from before has none and stays in UTC, also after a new expression", %{org: org} do
      wf = create!(org)
      TestRepo.query!("UPDATE awf_workflow SET awf_schedule_time_zone = NULL WHERE awf_id = $1", [Ecto.UUID.dump!(wf.id)])
      {:ok, moved} = update(Ash.get!(Workflow, wf.id, authorize?: false), schedule_cron: "0 10 * * *")
      assert {moved.schedule_time_zone, moved.next_fire_at.hour} == {nil, 10}
    end

    test "a name that is no zone is refused; one the database dropped can be saved, is read as UTC and is reported", %{org: org} do
      assert {:error, error} = create(org, schedule_time_zone: "Mars/Base")
      assert Exception.message(error) =~ "is not a time zone"

      wf = create!(org)
      TestRepo.query!("UPDATE awf_workflow SET awf_schedule_time_zone = 'Mars/Base' WHERE awf_id = $1", [Ecto.UUID.dump!(wf.id)])
      stored = Ash.get!(Workflow, wf.id, authorize?: false)
      assert {:ok, %{name: "renamed"}} = update(stored, name: "renamed")
      log = capture_log(fn -> assert ScheduleArm.next_fire("0 9 * * *", "Mars/Base", @july) == ~U[2026-07-02 09:00:00Z] end)
      assert log =~ "schedule_time_zone"
      assert ScheduleArm.next_fire("0 9 * * *", "Europe/Amsterdam", @july) == ~U[2026-07-02 07:00:00Z]
    end
  end

  describe "a run whose job never came back" do
    defp started!(org, seconds_ago) do
      wf = create!(org)
      run = RunRecord.open!(wf, Samen.Automation.Definition.put_pin(%{"org_id" => org, "event_id" => Ash.UUID.generate()}, wf))
      # A step has a lease of twice the time after which its job is given up.
      SamenCore.Support.AutomationCorpus.started!(run, 2 * div(Samen.Jobs.rescue_after(), 1000) - seconds_ago)
    end

    defp state(run), do: Run |> Ash.get!(run.id, authorize?: false) |> Map.take([:state, :error_kind])

    test "is ended as failed and reported by name; one that may still be at work is left alone", %{org: org} do
      [lost, working] = [started!(org, 3 * 3600), started!(org, 90 * 60)]
      log = capture_log(fn -> assert :ok = RunRecoveryWorker.perform(%Oban.Job{}) end)

      assert log =~ "run_recovery_interrupted"
      assert state(lost) == %{state: :failed, error_kind: :internal_error}
      assert state(working) == %{state: :running, error_kind: nil}
    end

    test "is looked for every ten minutes in every app, and nowhere without a run log", %{org: org} do
      assert {"*/10 * * * *", RunRecoveryWorker} in Samen.Jobs.default_crontab()
      lost = started!(org, 3 * 3600)
      Application.put_env(:samen_core, Samen.Automation, workflow_module: Workflow, repo: TestRepo)
      assert :ok = RunRecoveryWorker.perform(%Oban.Job{})
      assert state(lost).state == :running
    end
  end
end
