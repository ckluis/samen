defmodule Samen.Delivery.StoppedAddress.People do
  @moduledoc false
  # The addresses of a person an organization mails, by id alone: a subscriber of a Marketing scope, or a contact an Outreach scope writes to.
  #
  # An unsubscribe knows which scope its email came from. A provider's event and a job of the backfill do not, so the scopes of
  # `config :samen_core, :host_domains` are read as well. An id that is on no such record (a user of the app, who gets sign-in emails) has no
  # address here. A record in the archive counts.

  import Ecto.Query, only: [from: 2]

  alias Samen.Api.PiiResolution
  alias Samen.Identity.MailRecipient
  alias Samen.RowSecurity
  alias Samen.{Marketing, Sequences}
  alias Samen.Observability.Failure

  @doc "Every address of the person, trimmed. `{:error, :unavailable}` when a record or the vault could not be read."
  @spec addresses(module(), String.t(), String.t(), map() | nil) :: {:ok, [String.t()]} | {:error, :unavailable}
  def addresses(repo, org_id, person_id, mount) do
    [mount | mounts()]
    |> Enum.flat_map(&sources/1)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn {resource, field}, {:ok, found} ->
      case read(repo, resource, field, org_id, person_id) do
        {:ok, addresses} -> {:cont, {:ok, found ++ addresses}}
        unavailable -> {:halt, unavailable}
      end
    end)
  rescue
    e ->
      Failure.report(:stopped_address_person, org_id, e)
      {:error, :unavailable}
  end

  @doc "The Marketing and Outreach mounts of the app."
  @spec mounts() :: [map()]
  def mounts do
    for domain <- Samen.HostDomains.registry(), kind <- [Marketing.Mount, Sequences.Mount], {:ok, mount} <- [kind.fetch(domain)], do: mount
  end

  defp sources(nil), do: []
  defp sources(%{subscriber: subscriber}), do: [{subscriber, :email}]
  defp sources(%{contact: nil}), do: []
  defp sources(%{contact: contact}), do: [{contact, :emails}]

  defp read(repo, resource, field, org_id, person_id) do
    # authz-scope: the framework's own work; one record by id, bounded to its organization
    query = from(p in resource, where: p.id == ^person_id and p.org_id == ^org_id)

    case RowSecurity.with_org(org_id, fn -> repo.one(query) end) do
      nil -> {:ok, []}
      person -> person |> List.wrap() |> PiiResolution.resolve(resource, %{plane: :tenant}, repo: repo) |> hd() |> Map.fetch!(field) |> told(person_id, repo)
    end
  end

  # A value that stays masked is either gone for good (an erased person) or not readable now.
  defp told(%Samen.Masked{}, person_id, repo) do
    if Samen.Vault.vault_state(person_id, repo) == :live do
      Failure.report(:stopped_address_person, nil, :vault_unreadable)
      {:error, :unavailable}
    else
      {:ok, []}
    end
  end

  defp told(value, _person_id, _repo) do
    addresses = if is_binary(value) and not String.starts_with?(value, ["{", "["]), do: [value], else: MailRecipient.addresses(value)
    {:ok, addresses |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
  end
end
