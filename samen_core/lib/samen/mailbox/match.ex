defmodule Samen.Mailbox.Match do
  @moduledoc """
  CRM matching for the mailbox sync (spec §I1, T74): resolve a message's
  COUNTERPARTY address to the Person (and, through it, the Company) whose timeline
  the message belongs on.

  ## Matching a VAULTED address

  A CRM `Person`'s `emails` is vault-routed (`:pii_email`): there is no plaintext email column anywhere to
  `WHERE` against (INV-1). The person is found by the keyed fingerprint of the address (`Samen.Pii.Lookup`; the
  person resource says `lookup :emails, by: :address`), over every person of the organization and without
  decrypting one. Addresses are compared normalized (trim + NFC + downcase, as
  `Samen.Auth.BlindIndex.normalize/1`), so `" A@Ex.TEST "` matches `a@ex.test`.

  The answer is known only when every person of the organization was looked at. After an upgrade that takes until
  `Samen.Pii.Lookup.backfill/0` ran; until then `ready?/1` is false, and `Samen.Mailbox.Sync` reads and sends nothing.

  A message with no match is still recorded, anchored to nothing; it is never attached to an
  arbitrary record.

  ## Fail-closed on AMBIGUITY (the T160 discipline)

  A match resolves ONLY when there is EXACTLY ONE candidate. Zero candidates is
  honest absence; TWO OR MORE candidates (two people in the org sharing a
  counterparty address, or two companies sharing a domain) is ALSO honest absence —
  an ambiguous match is NEVER resolved by guessing the first row. This mirrors
  `Samen.CRM.AccountLink`'s (T160) fail-closed shape exactly: a vaulted body is
  threaded onto a record only when the org's own data points at ONE unambiguous
  contact/company, never onto an arbitrary-first guess.

  ## Company

  Precedence: the matched person's `company_id` first (the authoritative CRM link),
  then the counterparty address's DOMAIN against `Company.domain` — a plain,
  non-PII column, so the domain fallback is an ordinary org-scoped query.
  """

  require Ash.Query

  alias Samen.Mailbox.Config
  alias Samen.Pii.Lookup

  @doc """
  Normalize an address for comparison: trim + NFC + downcase (identical to
  `Samen.Auth.BlindIndex.normalize/1`).
  """
  @spec normalize(term()) :: String.t() | nil
  def normalize(address) when is_binary(address) do
    address
    |> String.trim()
    |> String.normalize(:nfc)
    |> String.downcase()
  end

  def normalize(_), do: nil

  @doc """
  The domain part of an address, normalized. `nil` when there is no `@`, and `nil` for an address that is
  not `queryable?/1` (a domain that cannot exist cannot match, and it must never reach a query).
  """
  @spec domain(term()) :: String.t() | nil
  def domain(address) do
    with true <- queryable?(address),
         norm when is_binary(norm) <- normalize(address),
         [_local, dom] when dom != "" <- String.split(norm, "@") do
      dom
    else
      _ -> nil
    end
  end

  @doc """
  Whether `value` can be bound as a text parameter of a query: valid UTF-8 with no control character
  (Postgres refuses a NUL byte in a text parameter, `22021`). A sender controls an address and a provider
  an id, so one message must never be able to make its read raise: an unqueryable value is answered
  without a query, never by a rescue.
  """
  @spec queryable?(term()) :: boolean()
  def queryable?(value) when is_binary(value),
    do: String.valid?(value) and not (String.trim(value) =~ ~r/[\x00-\x1f\x7f]/)
  def queryable?(_), do: false

  @doc """
  A stable, NON-REVERSIBLE thread key for a message: SHA-256 of the provider's
  thread id, else the RFC-5322 `In-Reply-To`/root `References` value, else the
  message's own external id. Hashing keeps a Message-ID (which can embed an
  address) out of a plain column while still grouping a conversation.
  """
  @spec thread_key(Samen.Mailbox.Message.t()) :: String.t() | nil
  def thread_key(%Samen.Mailbox.Message{} = msg) do
    seed =
      first_binary([
        msg.thread_id,
        msg.in_reply_to,
        List.first(msg.references || []),
        msg.external_id
      ])

    case seed do
      nil -> nil
      value -> :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
    end
  end

  @doc "Can every address of the organization be matched now? One statement; ask it once for a batch. True when matching is off."
  @spec ready?(Config.t()) :: boolean()
  def ready?(%Config{person_resource: nil}), do: true
  def ready?(%Config{person_resource: person, org_id: org_id}), do: Lookup.ready?(person, :emails, org_id)

  @doc """
  Find the org's CRM `Person` whose vaulted `emails` contains `address`: the person, `:ambiguous` when two or more have it, or `nil`.
  `nil` person resource ⇒ matching disabled ⇒ `nil`. A person in the archive is not a match.

  It answers from the persons that were looked at: ask `ready?/1` first. A read that FAILS raises (it is never `nil`): a message
  threaded onto nothing because the CRM could not be read is recorded unanchored for good.
  """
  @spec person_for_address(term(), Config.t()) :: struct() | :ambiguous | nil
  def person_for_address(_address, %Config{person_resource: nil}), do: nil

  def person_for_address(address, %Config{} = config) do
    case Lookup.find_ready(config.person_resource, :emails, config.org_id, address) do
      {:ok, []} ->
        nil

      {:ok, ids} ->
        # the same posture as every read here: `authorize?: false` with the org boundary from trusted config, never from the message
        config.person_resource
        |> Ash.Query.new()
        |> Ash.Query.ensure_selected([:company_id])
        |> Ash.Query.filter(org_id == ^config.org_id and id in ^ids)
        |> Ash.Query.limit(2)
        |> Ash.read!(authorize?: false)
        |> case do
          [] -> nil
          [one] -> one
          # an address two contacts share is nobody's: a mail body is never put on a record by a guess
          _several -> :ambiguous
        end

      {:error, :unavailable} ->
        raise "the key of the fingerprints could not be read, so no person can be matched"
    end
  end

  @doc """
  Find the CRM `Company` for a message: the matched person's `company_id` first,
  then the address DOMAIN against the non-PII `Company.domain` column.
  """
  @spec company_for(struct() | :ambiguous | nil, term(), Config.t()) :: struct() | nil
  def company_for(_person, _address, %Config{company_resource: nil}), do: nil

  def company_for(person, address, %Config{} = config) do
    company_by_id(person, config) || company_by_domain(address, config)
  end

  # ---------------------------------------------------------------------------
  # Private

  defp company_by_id(%{company_id: company_id}, config) when is_binary(company_id) do
    config.company_resource
    |> Ash.Query.new()
    |> Ash.Query.filter(org_id == ^config.org_id and id == ^company_id)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end

  defp company_by_id(_person, _config), do: nil

  defp company_by_domain(address, config) do
    case domain(address) do
      nil ->
        # An address no query can carry (control bytes / invalid UTF-8) is honest absence, REPORTED once (the
        # message is then recorded, so it is not met again) rather than raised into a sync that halts on it forever.
        if is_binary(address) and not queryable?(address),
          do: Samen.Observability.Failure.report(:mailbox_unqueryable_address, config.org_id, :unqueryable_address)

        nil

      dom ->
        # FAIL-CLOSED on ambiguity (mirrors `Samen.CRM.AccountLink`'s T160 domain path):
        # `limit(2)` is enough to distinguish "exactly one" from "two-or-more" without an
        # unbounded read — EXACTLY ONE company on this domain matches; zero OR 2+ (multiple
        # companies sharing a domain) both resolve to honest absence, never an arbitrary-
        # first guess. (`domain` is a plain SQL predicate, so the DB does the counting.)
        config.company_resource
        |> Ash.Query.new()
        |> Ash.Query.filter(org_id == ^config.org_id and domain == ^dom)
        |> Ash.Query.limit(2)
        |> Ash.read!(authorize?: false)
        |> case do
          [one] -> one
          _ -> nil
        end
    end
  end

  defp first_binary(values) do
    Enum.find(values, fn v -> is_binary(v) and v != "" end)
  end
end
