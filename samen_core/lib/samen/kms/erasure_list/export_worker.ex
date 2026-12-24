defmodule Samen.Kms.ErasureList.ExportWorker do
  @moduledoc """
  Copies the erasure list (`Samen.Kms.ErasureList`) to a place outside the database, on a schedule. OFF until it is configured:

      config :samen_core, :kms_erasure_list_export,
        storage: {MyApp.Bucket, %{bucket: "erasure-lists"}},
        cron: "17 * * * *"

  With the managed key store (ADR-057) a restored database does not know the erasures made since its backup. `kms.after_restore`
  reads them from the database that was in use before; when that one is gone, from a copy this job made:
  `kms.after_restore --from-list FILE`. An erasure made after the last copy is in none, so the interval is how much can be missed.

  `storage` is a module with the `Samen.Files.Storage` behaviour and its configuration. It must not be the database, nor a disk that
  is restored together with it. Each run stores one file, `samen-erasures-<time of the run, UTC>.txt`, and removes none: how long they are
  kept is the storage's setting. A file holds subject ids, outcomes, times and attestation ids, and no other value.

  A storage that is not set up, and one that fails, fail the job: it says that a list was stored only when the storage says so.
  """
  use Oban.Worker, queue: :maintenance, max_attempts: 3

  alias Samen.Kms.ErasureList

  @hourly "17 * * * *"

  @doc "The schedule for `Samen.Jobs.default_crontab/0`: empty until a storage is configured."
  @spec crontab() :: [{String.t(), module()}]
  def crontab, do: if(storage(), do: [{Keyword.get(config(), :cron, @hourly), __MODULE__}], else: [])

  @impl Oban.Worker
  def perform(%Oban.Job{scheduled_at: at}) do
    case storage() do
      nil -> {:cancel, :not_configured}
      {adapter, settings} -> export(adapter, settings, at)
    end
  end

  defp export(adapter, settings, at) do
    with {:ok, source} <- ErasureList.read_database(Application.fetch_env!(:samen_core, :vault_repo)),
         {:ok, _stored} <- adapter.put(name(at), source |> ErasureList.encode() |> IO.iodata_to_binary(), settings),
         do: :ok
  end

  # the time of the run and not of the attempt, so that an attempt after a failure stores the same file
  defp name(at), do: "samen-erasures-" <> Calendar.strftime(at, "%Y%m%dT%H%M%SZ") <> ".txt"

  defp storage, do: Keyword.get(config(), :storage)
  defp config, do: Application.get_env(:samen_core, :kms_erasure_list_export, [])
end
