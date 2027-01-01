defmodule Samen.Files.ScanSweepWorker do
  @moduledoc """
  Enqueues the scan of every file that is still waiting for one (cron, every 15 minutes; `Samen.Jobs.default_crontab/0`): files from before
  the app had a scanner, files whose scanner was away for longer than the attempts of `Samen.Files.ScanWorker` last, and files that
  were put on hold. It does nothing in an app without a scanner.

  A file is enqueued at most once in six hours, however often this runs. It leaves out a file of the last ten minutes, whose own job is
  still on its way.
  """
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 900, states: [:scheduled, :available, :executing, :retryable, :suspended]]

  require Ash.Query

  alias Samen.Files
  alias Samen.Files.ScanWorker
  alias Samen.RowSecurity

  @batch 500
  @fresh_s 600

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    file_mod = Files.file_module()

    if file_mod && Files.scanner_set_up?() do
      RowSecurity.across("the files of every organization that wait for a scan", fn ->
        sweep(file_mod, DateTime.add(DateTime.utc_now(), -@fresh_s, :second), nil)
      end)
    else
      :ok
    end
  end

  defp sweep(file_mod, before, last_id) do
    query =
      file_mod
      |> Ash.Query.filter(status == :quarantined and inserted_at < ^before)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(@batch)
      |> Ash.Query.select([:id, :org_id])

    query = if last_id, do: Ash.Query.filter(query, id > ^last_id), else: query

    with {:ok, files} <- Ash.read(query, authorize?: false),
         :ok <- enqueue_all(files) do
      if length(files) < @batch, do: :ok, else: sweep(file_mod, before, List.last(files).id)
    end
  end

  defp enqueue_all(files) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case ScanWorker.enqueue(file.id, file.org_id) do
        {:ok, _job} -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :not_enqueued}}
      end
    end)
  end
end
