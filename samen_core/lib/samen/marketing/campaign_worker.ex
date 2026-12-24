defmodule Samen.Marketing.CampaignWorker do
  @moduledoc """
  One step of a campaign's sending (`Samen.Marketing.CampaignRun`), on the queue `:campaigns`.

  The arguments are names and ids: the host's Marketing domain, the organisation, the campaign, the number of the run, the step
  and who started it. There is one job for each step of a run, so a job that is run twice does not make two chains.
  """
  use Oban.Worker,
    queue: :campaigns,
    max_attempts: 10,
    unique: [keys: [:campaign_id, :run, :step], period: :infinity, states: Oban.Job.states()]

  alias Samen.Marketing.{CampaignRun, Mount}

  # Below the hour after which `Oban.Plugins.Lifeline` takes a job for lost, and above what a step takes.
  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mount" => name, "org_id" => org_id, "campaign_id" => id, "run" => run} = args} = job) do
    with {:ok, mount} <- Mount.fetch(name) do
      ref = %{mount: mount, org_id: org_id, campaign_id: id, run: run, streak: args["streak"] || 0, last?: job.attempt >= job.max_attempts}

      case CampaignRun.step(ref) do
        {:next, streak} -> args |> Map.merge(%{"step" => (args["step"] || 0) + 1, "streak" => streak}) |> new() |> enqueue()
        other -> other
      end
    end
  end

  defp enqueue(job), do: with({:ok, _job} <- Oban.insert(job), do: :ok)
end
