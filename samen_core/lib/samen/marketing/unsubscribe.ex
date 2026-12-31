defmodule Samen.Marketing.Unsubscribe do
  @moduledoc """
  The link by which a person stops the marketing emails of an organization, without signing in (ADR-014 §7).

      config :samen_core, Samen.Marketing.Unsubscribe, paths: %{MyApp.Marketing => "/unsubscribe"}

  The path is where the app mounts `samen_unsubscribe_routes` for that Marketing domain; the address before it is
  `config :samen_core, Samen.Delivery.AuthMailer, base_url:`, which the sign-in emails use too. Without the two there is no link, and an
  email that needs one is not sent: `{:error, :unsubscribe_not_set_up}`. A scope that moved into a suite may stand there under either name.

  ## The link

  It ends in a token: the kind of person (`:subscriber`, or `:contact` for a person of the CRM who is mailed without being one), the ids of
  the organization, the person and the email, and an HMAC-SHA256 over all of it and the domain. The key is
  derived from the system key in the key store (`Samen.Auth.BlindIndex`), so there is no secret to configure, and a link stays valid as
  long as the store. The domain in it is the name the scope had first, so a link sent before the app moved the scope into a suite stays
  valid after it (`Samen.Suite.Names.stored/1`). The token holds no address. Whoever has the link can do one thing with it: stop these emails.

  ## What unsubscribing does

  `confirm/2` writes in one transaction: the subscriber becomes `:unsubscribed` through the resource's own update, which appends the
  withdrawal to the consent ledger, and an entry on the suppression list. A contact has no such row: it goes on the list of the delivery
  layer (`Samen.Delivery.Suppression`), which `Samen.Marketing.Email.may_mail/4` reads. The addresses of the person are stopped for the
  whole organization (`Samen.Delivery.StoppedAddress`), so another record with the same address is not written to either. When
  one of the writes fails none is made, and the answer is `{:error, :unavailable}`. Doing it again changes nothing.
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Auth.BlindIndex
  alias Samen.Delivery.{StoppedAddress, Suppression}
  alias Samen.Marketing.Mount
  alias Samen.Observability.Failure
  alias Samen.RowSecurity
  alias Samen.Suite.Names

  @label "samen.marketing.unsubscribe.v1"
  @gone [:unsubscribed, :bounced, :complained]

  @kinds %{subscriber: 1, contact: 2}

  @type kind :: :subscriber | :contact
  @type claims :: %{org_id: String.t(), kind: kind(), person_id: String.t(), send_id: String.t()}

  @doc "The address the token is appended to for `domain`, a Marketing or an Outreach domain."
  @spec base(module()) :: {:ok, String.t()} | {:error, :unsubscribe_not_set_up}
  def base(domain) do
    paths = :samen_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:paths, %{})
    base_url = Application.get_env(:samen_core, Samen.Delivery.AuthMailer, [])[:base_url]

    with path when is_binary(path) <- Enum.find_value(paths, fn {key, path} -> if Names.stored(key) == Names.stored(domain), do: path end),
         true <- is_binary(base_url) and address?(URI.parse(base_url)) do
      {:ok, String.trim_trailing(base_url, "/") <> "/" <> String.trim(path, "/")}
    else
      _missing -> {:error, :unsubscribe_not_set_up}
    end
  end

  # A mail provider posts to https only (RFC 8058); a development machine has no certificate.
  defp address?(%URI{scheme: "https", host: host}) when is_binary(host) and host != "", do: true
  defp address?(%URI{scheme: "http", host: host}), do: host in ["localhost", "127.0.0.1"]
  defp address?(_uri), do: false

  # A token is 81 bytes, 108 characters: a multiple of three, so it never ends in a padding.
  @doc "The link for one email. `{:error, :unavailable}` when the key store does not answer."
  @spec link(module(), claims()) :: {:ok, String.t()} | {:error, :unsubscribe_not_set_up | :unavailable}
  def link(domain, claims) do
    with {:ok, base} <- base(domain),
         {:ok, key} <- key() do
      ids = <<Map.fetch!(@kinds, claims.kind)>> <> Enum.map_join([claims.org_id, claims.person_id, claims.send_id], &Ecto.UUID.dump!/1)
      {:ok, base <> "/" <> Base.url_encode64(ids <> mac(key, domain, ids))}
    end
  end

  @doc "Whose link it is. `{:error, :invalid_link}` for anything `link/2` did not make for `domain`."
  @spec verify(module(), term()) :: {:ok, claims()} | {:error, :invalid_link | :unavailable}
  def verify(domain, token) when byte_size(token) == 108 do
    with {:ok, <<ids::binary-size(49), mac::binary-size(32)>>} <- Base.url_decode64(token),
         {:ok, key} <- key(),
         true <- :crypto.hash_equals(mac(key, domain, ids), mac) do
      <<number, org::binary-size(16), person::binary-size(16), send::binary-size(16)>> = ids
      [kind] = for {kind, ^number} <- @kinds, do: kind
      {:ok, %{org_id: Ecto.UUID.load!(org), kind: kind, person_id: Ecto.UUID.load!(person), send_id: Ecto.UUID.load!(send)}}
    else
      {:error, :unavailable} = unavailable -> unavailable
      _wrong -> {:error, :invalid_link}
    end
  end

  def verify(_domain, _token), do: {:error, :invalid_link}

  @doc "Record that the person of `claims`, from `verify/2` for the same `domain`, wants no more of these emails."
  @spec confirm(module(), claims()) :: :ok | {:error, :unavailable}
  def confirm(domain, claims) do
    # An email of a sequence: the contact goes on the suppression list.
    case Samen.Sequences.Mount.fetch(domain) do
      {:ok, mount} -> Samen.Sequences.Contact.unsubscribe(mount, claims)
      {:error, :unknown_mount} -> from_marketing(domain, claims)
    end
  end

  defp from_marketing(domain, claims), do: RowSecurity.with_org(claims.org_id, fn -> leave_marketing(domain, claims) end)

  defp leave_marketing(domain, claims) do
    {:ok, mount} = Mount.fetch(domain)
    addresses = StoppedAddress.find(mount.repo, claims.org_id, claims.person_id, mount)
    {:ok, :ok} = mount.repo.transaction(fn -> stop(claims.kind, mount, claims, addresses) end)
    :ok
  rescue
    e ->
      # by name and module only: the message of an exception can carry the values of the query
      Failure.report_write(:marketing_unsubscribe, claims.org_id, e)
      {:error, :unavailable}
  end

  defp stop(:subscriber, mount, claims, addresses) do
    # The row is held, so two requests at the same time make one entry. Read from the table: an archived subscriber counts too.
    person = from(s in mount.subscriber, where: s.id == ^claims.person_id and s.org_id == ^claims.org_id, lock: "FOR UPDATE")

    case mount.repo.one(person) do
      # deleted since: there is nobody left to mail
      nil -> :ok
      subscriber -> leave(subscriber, mount, claims, StoppedAddress.stop(mount.repo, claims.org_id, claims.person_id, addresses, mount))
    end
  end

  defp stop(:contact, mount, claims, addresses) do
    result = StoppedAddress.stop(mount.repo, claims.org_id, claims.person_id, addresses, mount)

    unless Suppression.suppressed?(mount.repo, claims.org_id, claims.person_id) do
      {:ok, %Suppression{}} = Suppression.suppress(mount.repo, %{org_id: claims.org_id, subscriber_id: claims.person_id, reason: "manual"})
      audit(mount, claims, result)
    end

    :ok
  end

  defp leave(subscriber, mount, claims, result) do
    if subscriber.status not in @gone do
      # authz-scope: the person's own signed link; one row by id and organization
      subscriber |> Ash.Changeset.for_update(:update, %{status: :unsubscribed}, authorize?: false) |> Ash.update!()
    end

    entry = from(l in mount.suppression, where: l.org_id == ^claims.org_id and l.subscriber_id == ^claims.person_id and l.active == ^true)

    unless mount.repo.exists?(entry) do
      mount.suppression
      |> Ash.Changeset.for_create(
        :create,
        %{org_id: claims.org_id, subscriber_id: claims.person_id, reason: :unsubscribed, active: true, suppressed_at: DateTime.utc_now()},
        # authz-scope: as above
        authorize?: false
      )
      |> Ash.create!()

      audit(mount, claims, result)
    end

    :ok
  end

  defp audit(mount, claims, result) do
    {:ok, _event} =
      Samen.AuditEvent.insert(mount.repo, %{
        event_type: "system",
        subject_id: claims.person_id,
        correlation_id: claims.org_id,
        detail: "marketing.unsubscribed #{claims.kind} send=#{claims.send_id}#{StoppedAddress.note(result)}"
      })
  end

  defp mac(key, domain, ids), do: :crypto.mac(:hmac, :sha256, key, [inspect(Names.stored(domain)), 0, ids])

  defp key do
    with {:error, reason} <- BlindIndex.derived_key(@label) do
      Failure.report(:marketing_unsubscribe_key, nil, reason)
      {:error, :unavailable}
    end
  end
end
