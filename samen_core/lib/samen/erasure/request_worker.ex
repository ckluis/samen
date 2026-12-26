defmodule Samen.Erasure.RequestWorker do
  @moduledoc false
  # Does an erasure that was asked for (`Samen.Erasure.Requests.request/4`).
  #
  # The rules about the record are asked again first: between the request and this run somebody may have invited the person
  # back. An erasure that has already started is always finished, because its key may be gone.
  #
  # A failure that a later attempt can cure is retried; `Samen.Erasure.shred/2` resumes from its own marker. One that no attempt
  # can cure, and the last attempt, are written to the audit chain (`erasure_refused`), and the organisation can ask again.
  use Oban.Worker, queue: :erasure, max_attempts: 20

  alias Samen.Erasure
  alias Samen.Erasure.Requests

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"subject_id" => subject_id, "org_id" => org_id, "actor_id" => actor_id}} = job) do
    repo = Samen.Repo.configured!([:non_pii_repo, :reveal_grant_repo, :verify_repo], inspect(__MODULE__))
    opts = [repo: repo]

    result =
      cond do
        # done or refused already: an earlier attempt wrote that and ended before its job did
        not Requests.requested?(subject_id, org_id, repo) -> :ok
        Requests.started?(subject_id, repo) -> shred(subject_id, org_id, actor_id, opts)
        true -> erase_if_eligible(subject_id, org_id, actor_id, opts)
      end

    finish(result, job, opts)
  end

  defp erase_if_eligible(subject_id, org_id, actor_id, opts) do
    case Requests.eligible(subject_id, org_id, opts) do
      :ok -> shred(subject_id, org_id, actor_id, opts)
      {:error, refusal} -> {:final, refusal}
    end
  end

  defp shred(subject_id, org_id, actor_id, opts) do
    case Erasure.shred(subject_id, opts ++ [org_id: org_id, actor_id: actor_id]) do
      {:ok, _erased} -> :ok
      {:error, reason} -> failure(reason)
    end
  end

  # What no later attempt can cure. The operator has to act, and the person who asked sees why.
  defp failure({:kms_key_missing, _rows}), do: {:final, :key_missing}
  defp failure(:key_store_mismatch), do: {:final, :key_store_mismatch}
  defp failure({:blind_index_uncovered, _columns}), do: {:final, :index_not_registered}
  defp failure({:blind_index_no_resources, _options}), do: {:final, :index_not_registered}
  defp failure({:file_hold_invalid, _specs}), do: {:final, :file_hold_invalid}
  defp failure({:shred_reference_lost, _report}), do: {:final, :reference_lost}
  defp failure(reason) when is_atom(reason), do: {:retry, reason}
  defp failure(reason) when is_tuple(reason), do: {:retry, elem(reason, 0)}

  defp finish(:ok, _job, _opts), do: :ok
  defp finish({:final, reason}, job, opts), do: refuse(job, reason, opts)
  defp finish({:retry, _reason}, %{attempt: n, max_attempts: max} = job, opts) when n >= max, do: refuse(job, :attempts_used_up, opts)
  defp finish({:retry, reason}, _job, _opts), do: {:error, reason}

  defp refuse(%Oban.Job{args: args}, reason, opts) do
    with :ok <- Requests.refuse(args["subject_id"], args["org_id"], args["actor_id"], reason, opts), do: {:cancel, reason}
  end
end
