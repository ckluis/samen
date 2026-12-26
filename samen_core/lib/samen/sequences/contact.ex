defmodule Samen.Sequences.Contact do
  @moduledoc false
  # The person a sequence writes to: whether they may be mailed now, at which address, and what their link to unsubscribe does.
  #
  # A contact is a row of the resource the host names with `contact:`, its CRM `Person`. It has no consent ledger of its own: it may be
  # mailed until it is on the delivery layer's suppression list (`Samen.Delivery.Suppression`), where an unsubscribe, a bounce, a complaint and
  # an operator put it, or the host's own check says no (`Samen.Delivery.Chokepoint`). The list is read here whatever that check is, so an
  # unsubscribe counts in every app. The same address on another record is refused by `Samen.Delivery.StoppedAddress`.

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Delivery.{StoppedAddress, Suppression}
  alias Samen.Identity.MailRecipient
  alias Samen.Marketing.{Email, Unsubscribe}
  alias Samen.Observability.Failure
  alias Samen.Sequences.Mount

  @open [:active, :blocked, :paused]

  @doc "May this contact be mailed now? The row, `{:refuse, reason}`, or `{:error, :unavailable}` when a list cannot be read."
  @spec mailable(Mount.t(), String.t(), String.t()) :: {:ok, Ash.Resource.Record.t()} | {:refuse, atom()} | {:error, :unavailable}
  def mailable(mount, org_id, person_id) do
    with %{} = contact <- read(mount, org_id, person_id),
         :ok <- Email.may_mail(mount.repo, org_id, :contact, person_id) do
      {:ok, contact}
    else
      nil -> {:refuse, :contact_removed}
      refused_or_unavailable -> refused_or_unavailable
    end
  end

  defp read(mount, org_id, person_id) do
    mount.contact
    |> Ash.Query.filter(id == ^person_id and org_id == ^org_id)
    |> Ash.Query.ensure_selected([:emails])
    # authz-scope: the framework's own job; one contact by id, bounded to the organization of the email
    |> Ash.read_one!(authorize?: false)
  end

  @doc "The contact's first address. `:no_address` when there is none or it was erased, `:unreadable` when the vault does not answer."
  @spec address(Mount.t(), Ash.Resource.Record.t()) :: {:ok, String.t()} | :no_address | :unreadable
  def address(mount, contact) do
    [resolved] = PiiResolution.resolve([contact], mount.contact, %{plane: :tenant}, repo: mount.repo)

    case resolved.emails do
      %Samen.Masked{} ->
        if Samen.Vault.vault_state(contact.id, mount.repo) == :live, do: :unreadable, else: :no_address

      emails ->
        case emails |> MailRecipient.addresses() |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != "")) do
          nil -> :no_address
          address -> {:ok, address}
        end
    end
  end

  @doc """
  Record that a contact wants no more of these emails (`Samen.Marketing.Unsubscribe`, with the claims of the link): an entry on the
  suppression list, their addresses are stopped (`Samen.Delivery.StoppedAddress`), and their open enrollments end, in one transaction. Doing it again changes nothing.
  """
  @spec unsubscribe(Mount.t(), Unsubscribe.claims()) :: :ok | {:error, :unavailable}
  def unsubscribe(mount, %{org_id: org_id, person_id: person_id} = claims) do
    addresses = StoppedAddress.find(mount.repo, org_id, person_id, mount)

    {:ok, :ok} =
      mount.repo.transaction(fn ->
        # Locked in one order, and before the list is written: an email that is about to be taken waits, and then reads the entry.
        enrollments =
          mount.repo.all(from(e in mount.enrollment, where: e.org_id == ^org_id and e.person_id == ^person_id and e.status in ^@open, order_by: e.id, lock: "FOR UPDATE"))

        result = StoppedAddress.stop(mount.repo, org_id, person_id, addresses, mount)

        unless Suppression.suppressed?(mount.repo, org_id, person_id) do
          {:ok, %Suppression{}} = Suppression.suppress(mount.repo, %{org_id: org_id, subscriber_id: person_id, reason: "manual"})

          {:ok, _event} =
            Samen.AuditEvent.insert(mount.repo, %{
              event_type: "system",
              subject_id: person_id,
              correlation_id: org_id,
              detail: "outreach.unsubscribed send=#{claims.send_id}#{StoppedAddress.note(result)}"
            })
        end

        Enum.each(enrollments, &Samen.Sequences.transition!(&1, %{status: :stopped, paused_reason: :suppressed, next_send_at: nil}))
      end)

    :ok
  rescue
    e ->
      # by name and module only: the message of an exception can carry the values of the query
      Failure.report_write(:outreach_unsubscribe, org_id, e)
      {:error, :unavailable}
  end
end
