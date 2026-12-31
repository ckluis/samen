defmodule Samen.Files.ScanWorker do
  @moduledoc """
  Scans one uploaded file (`Samen.Files.promote/3`), as a job on the queue `file_scans`. `Samen.Files.upload/3` enqueues it when the app has a
  scanner, and `Samen.Files.ScanSweepWorker` does for a file that is still waiting.

  A scan that could not run is tried again; when the attempts are used up the file stays locked, and the sweep brings it back. The
  job holds two ids, and of a failure only its name.
  """
  use Oban.Worker,
    queue: :file_scans,
    max_attempts: 8,
    unique: [period: 6 * 3600, keys: [:file_id], states: Oban.Job.states()]

  require Ash.Query
  require Logger

  alias Samen.Files
  alias Samen.RowSecurity

  # what the same file and the same settings answer again
  @final [:too_large, :not_configured, :invalid_argument]

  @doc "Enqueues the scan of `file_id`, a file of `org_id`. `{:ok, job}` or `{:error, reason}`; a file enqueued in the last six hours is not enqueued twice."
  @spec enqueue(String.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(file_id, org_id), do: %{file_id: file_id, org_id: org_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"file_id" => file_id, "org_id" => org_id}}) do
    RowSecurity.with_org(org_id, fn ->
      case waiting(file_id, org_id) do
        {:ok, nil} -> :ok
        {:ok, file} -> %{org_id: org_id} |> Files.promote(file) |> outcome()
        {:error, reason} -> {:error, name(reason)}
      end
    end)
  end

  # nil when it is gone, or was judged already
  defp waiting(file_id, org_id) do
    case Files.file_module() do
      nil -> {:ok, nil}
      file_mod -> file_mod |> Ash.Query.filter(id == ^file_id and org_id == ^org_id and status == :quarantined) |> Ash.read_one(authorize?: false)
    end
  end

  defp outcome({:ok, _active}), do: :ok
  defp outcome({:ok, _verdict, _file}), do: :ok

  defp outcome({:error, {:scan_failed, reason}}) do
    name = name(reason)
    Logger.warning("[Samen.Files] a file could not be scanned and stays locked: #{name}")
    if name in @final, do: {:cancel, name}, else: {:error, name}
  end

  defp outcome({:error, reason}), do: {:error, name(reason)}

  # A reason may carry a path or a server's words; the job keeps its name.
  defp name(reason) when is_atom(reason), do: reason
  defp name(%module{}), do: module
  defp name(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: name(elem(reason, 0))
  defp name(_reason), do: :scan_failed
end
