defmodule Samen.Jobs.OverdueReportWorker do
  @moduledoc false
  # Says, once an hour, that scans hold overdue work (`Samen.Jobs.OverdueHold`), so held work is never silent: one warning for
  # each scan with held rows, and the event `[:samen, :jobs, :overdue_held]` with `%{count: n}` and the scan's resource and
  # name. Counts and module names only. `Samen.Jobs.install_defaults/1` schedules it when a mounted resource holds anything.
  use Oban.Worker, queue: :maintenance, max_attempts: 3, unique: [period: 60]

  require Logger

  alias Samen.RowSecurity

  @impl Oban.Worker
  def perform(_job) do
    RowSecurity.across("the overdue rows of every organization", fn ->
      for %{held: held} = scan when held > 0 <- Samen.Jobs.Overdue.report() do
        metadata = %{resource: inspect(scan.resource), trigger: scan.trigger}
        :telemetry.execute([:samen, :jobs, :overdue_held], %{count: held}, metadata)

        Logger.warning(
          "[Samen.Jobs] #{held} overdue row(s) held by #{metadata.resource} #{scan.trigger}: " <>
            "release or drop them with mix samen.jobs.overdue"
        )
      end

      :ok
    end)
  end
end
