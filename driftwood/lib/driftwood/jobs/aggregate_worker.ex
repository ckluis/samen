defmodule Driftwood.Jobs.AggregateWorker do
  @moduledoc """
  Counts the cross-tenant tables of `Driftwood.Aggregate` again every ten minutes (`Driftwood.Aggregate.Rebuild`), next to the
  framework's own `Samen.Jobs.RollupRefreshWorker`. A run replaces the rows, so a failed one is made good by the next.
  """
  use Oban.Worker, queue: :rollups, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    {:ok, _counts} = Driftwood.Aggregate.Rebuild.run()
    :ok
  end

  @doc "The Oban options with this job next to the framework's schedule. An app's own `Oban.Plugins.Cron` replaces that one, so both are named."
  @spec schedule(keyword()) :: keyword()
  def schedule(opts) do
    case opts[:plugins] do
      false -> opts
      plugins -> Keyword.put(opts, :plugins, [{Oban.Plugins.Cron, crontab: Samen.Jobs.default_crontab() ++ [{"*/10 * * * *", __MODULE__}]} | plugins || []])
    end
  end
end
