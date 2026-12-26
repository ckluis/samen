defmodule Samen.Delivery.StoppedAddress.Worker do
  @moduledoc false
  # Stops the addresses of a person that could not be read when the person unsubscribed (`Samen.Delivery.StoppedAddress`).
  #
  # Its arguments are ids and the name of the scope the email came from. An attempt that cannot read them either is a failed attempt, and
  # the row that says the addresses are missing stays, also after the last one. The success is written to the audit log.
  use Oban.Worker, queue: :maintenance, max_attempts: 20

  alias Samen.Delivery.StoppedAddress
  alias Samen.{Marketing, Sequences}

  @doc "The job for a person."
  @spec job(String.t(), String.t(), map() | nil) :: Ecto.Changeset.t()
  def job(org_id, person_id, mount), do: %{"org_id" => org_id, "person_id" => person_id} |> with_mount(mount) |> new()

  defp with_mount(args, nil), do: args
  defp with_mount(args, %{subscriber: _} = mount), do: Map.put(args, "marketing", Marketing.Mount.name(mount))
  defp with_mount(args, mount), do: Map.put(args, "outreach", Sequences.Mount.name(mount))

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"org_id" => org_id, "person_id" => person_id} = args}) do
    repo = StoppedAddress.repo!()

    with {:ok, mount} <- mount(args),
         {:ok, _fingerprints} = found <- StoppedAddress.find(repo, org_id, person_id, mount) do
      {:ok, _result} = repo.transaction(fn -> finish(repo, org_id, person_id, found) end)
      :ok
    end
  end

  defp finish(repo, org_id, person_id, found) do
    result = StoppedAddress.stop(repo, org_id, person_id, found)
    {:ok, _event} = Samen.AuditEvent.insert(repo, %{event_type: "system", subject_id: person_id, correlation_id: org_id, detail: "delivery.stopped_address #{result}"})
  end

  defp mount(%{"marketing" => name}), do: Marketing.Mount.fetch(name)
  defp mount(%{"outreach" => name}), do: Sequences.Mount.fetch(name)
  defp mount(_args), do: {:ok, nil}
end
