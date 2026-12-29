defmodule Samen.Mailbox.Sync do
  @moduledoc """
  The **two-way CRM email sync** engine (spec §I1, ruling M8; T74) — the consumer of
  the `Samen.Mailbox.Provider` seam.

  Three operations, all fail-honest, all org-pinned from the CONNECTION row (never
  from a message header):

    * `connect/2` — per-user mailbox connect. The provider's handshake result is
      persisted as a `Mailbox.Connection` whose `address` is 🔒 vault-routed.
    * `sync/2` — pull one bounded page from the connected mailbox and thread each
      message onto the matching CRM Person/Company timeline. Both directions the
      mailbox holds are recorded, so mail the user sent from Gmail/Outlook DIRECTLY
      (never through this product) still lands on the timeline.
    * `send/3` — send AS the connected mailbox and RECORD the send on the same
      timeline. This is the other half of "two-way": an outbound message is a
      first-class timeline entry, not a fire-and-forget.

  ## Fail-honest (ADR-014/024/026)

  Every operation refuses with `{:error, :not_configured}` when
  `Samen.Mailbox.Config.configured?/1` is false, BEFORE any write — and passes the
  provider's own `{:error, :not_configured | :not_implemented}` through verbatim.
  A sync that did not run is never reported as `{:ok, %{synced: 0}}`: "nothing new"
  and "never connected" are different answers and the surfaces render them
  differently.

  While the Mailbox suite is off (`Samen.Suites`) every operation answers `{:error, :suite_off}`, before the provider is called.

  ## The mailbox of a person who is gone

  When the erasure of the person who connected the mailbox was asked for (they deleted their account, or the organization asked), `sync/2` and `send/3` answer
  `{:error, :owner_gone}`: no message is read or sent. The mailbox is released at the provider and the row says `:disconnected`; when the
  provider cannot be reached for that, it is reported and the next call tries again. The messages on the timelines stay.

  ## An address that cannot be matched yet, or is not one person's

  After an upgrade the contacts are found by their address once `Samen.Pii.Lookup.backfill/0` ran. Until then `sync/2` and `send/3`
  answer `{:error, {:match_unavailable, :addresses_not_ready}}` before the provider is called: no message is read or sent, the cursor stays,
  and the next sync after it goes on where this one was.

  An address that two contacts have is matched to neither. The message is recorded (on the company, when its domain names one), and `sync/2`
  counts it in `:ambiguous`.

  ## PII

  `subject` and `body` are persisted vault-routed (`:pii_body`); the counterparty
  address is persisted vault-routed (`:pii_email`). Both are sanitized at rest
  through the shipped `Samen.Support.Inbound.Sanitize` (T111/T59 stored-XSS lineage)
  and byte-capped before the write. No plaintext address, subject, or body column
  exists on the resource (INV-1).
  """

  require Ash.Query

  alias Samen.Erasure.Requests
  alias Samen.Mailbox.{Account, Config, Match, Message}
  alias Samen.Observability.Failure
  alias Samen.Support.Inbound.Sanitize

  @doc """
  Connect a user's mailbox. `params` is host-authoritative: it MUST carry
  `:user_id` and `:org_id` is taken from `config` (the tenant boundary), plus
  whatever handshake input the adapter needs. Returns the persisted Connection.
  """
  @spec connect(map(), Config.t()) :: {:ok, struct()} | {:error, term()}
  def connect(params, %Config{} = config) when is_map(params) do
    with :ok <- ensure_configured(config),
         {:ok, %Account{} = account} <- config.provider.connect(params, config.provider_config) do
      config.connection_resource
      |> Ash.Changeset.for_create(:create, %{
        org_id: config.org_id,
        user_id: Map.get(params, :user_id),
        provider: provider_label(config.provider),
        external_account_id: account.external_account_id,
        cursor: account.cursor,
        status: :connected,
        connected_at: now(),
        # 🔒 vault-routed (:pii_email) — no plaintext address column exists.
        address: account.address
      })
      |> Ash.create(authorize?: false)
    end
  end

  @doc """
  Disconnect a mailbox: release it at the provider, then mark the row
  `:disconnected`. The row is KEPT (its synced messages stay on the timeline);
  only the live connection goes away.
  """
  @spec disconnect(struct(), Config.t()) :: {:ok, struct()} | {:error, term()}
  def disconnect(connection, %Config{} = config) do
    with :ok <- ensure_configured(config),
         :ok <- config.provider.disconnect(connection.external_account_id, config.provider_config) do
      connection
      |> Ash.Changeset.for_update(:update, %{status: :disconnected})
      |> Ash.update(authorize?: false)
    end
  end

  @doc """
  Pull one bounded page from the connected mailbox and thread it onto the CRM.

  When the provider answers that the mailbox cannot be reached (`:auth_failed`, `:unreachable` or `:not_configured`), the connection gets the
  status `:error` and that reason in `last_error`; the next sync that reaches it sets `:connected` again. The caller gets the error either way.

  Returns `{:ok, %{synced: n, skipped: n, failed: n, ambiguous: n, cursor: cursor, messages: [record]}}`.
  `:skipped` counts messages already recorded (deduped on the provider's own
  `external_id`) — a re-sync is idempotent, so a mailbox that is fetched twice does
  not double-post a conversation onto a timeline. `:failed` counts messages whose
  WRITE failed (no duplication risk; counted honestly rather than folded into
  `:skipped`). `:ambiguous` counts the synced messages whose address more than one contact has.

  **Fail-closed dedupe.** If the duplicate LOOKUP itself fails, the batch ABORTS with
  `{:error, {:dedupe_unavailable, reason}}` and the cursor is NOT advanced — the next
  sync re-reads the same page. "I could not check" is never treated as "not a
  duplicate": a missed sync round is recoverable, a duplicated customer-visible
  conversation on a CRM timeline is not. The CRM match reads abort the same way, with
  `{:error, {:match_unavailable, :read_failed}}` (anchoring a message to nothing is just as permanent).

  A failure tied to ONE message is not an outage and never aborts: an address or external id no query can
  carry (a NUL byte, invalid UTF-8) is answered without a query (an address matches no company, and is
  reported; an unqueryable external id is counted in `:failed` and reported), so the rest of the page syncs.
  """
  @spec sync(struct(), Config.t()) :: {:ok, map()} | {:error, term()}
  def sync(connection, %Config{} = config) do
    with :ok <- ensure_configured(config),
         :ok <- ensure_owner(connection, config),
         :ok <- ensure_matchable(config),
         {:ok, %{messages: messages} = page} <- fetch(connection, config) do
      messages
      |> Enum.take(config.max_messages_per_sync)
      |> Enum.reduce_while({[], 0, 0, 0}, fn message, {acc, skipped, failed, ambiguous} ->
        case record(message, connection, config) do
          {:ok, record, :ambiguous} ->
            {:cont, {[record | acc], skipped, failed, ambiguous + 1}}

          {:ok, record, _match} ->
            {:cont, {[record | acc], skipped, failed, ambiguous}}

          :duplicate ->
            {:cont, {acc, skipped + 1, failed, ambiguous}}

          # FAIL-CLOSED (T74 fix round, LOW-2): the dedupe LOOKUP itself failed, so we
          # cannot know whether this message is already on a customer's timeline.
          # ABORT the batch and leave the cursor where it was — a missed sync round is
          # recoverable; a duplicated customer-visible conversation is not.
          {:error, {:dedupe_unavailable, _} = reason} ->
            {:halt, {:error, reason}}

          # Likewise when the CRM match read failed: recording the message now would anchor it to NOTHING for good
          # (its external id then dedupes every later sync). Abort, leave the cursor, re-read the page next time.
          {:error, {:match_unavailable, _} = reason} ->
            {:halt, {:error, reason}}

          # A WRITE failure is not a duplication risk: count it honestly and continue.
          {:error, _reason} ->
            {:cont, {acc, skipped, failed + 1, ambiguous}}
        end
      end)
      |> case do
        {:error, reason} ->
          {:error, reason}

        {recorded, skipped, failed, ambiguous} ->
          cursor = Map.get(page, :cursor)
          {:ok, _} = touch_connection(connection, cursor, config)

          {:ok,
           %{
             synced: length(recorded),
             skipped: skipped,
             failed: failed,
             ambiguous: ambiguous,
             cursor: cursor,
             messages: Enum.reverse(recorded)
           }}
      end
    end
  end

  @doc """
  Send `attrs` AS the connected mailbox and record the send on the CRM timeline.

  `attrs` accepts `:to` (address or list), `:subject`, `:body`. The provider's
  receipt supplies the `external_id` used to dedupe the copy a later `fetch/3`
  returns from the Sent folder. Returns the persisted (outbound) mail record.

  **An error before the provider call means nothing was sent** (`:not_configured`, `:owner_gone`, `{:match_unavailable, :addresses_not_ready}`, a provider
  error).
  **`{:error, {:sent_but_unrecorded, reason}}` means the email WAS sent**: the provider accepted it and only
  recording it on the CRM timeline failed (`reason` is `{:dedupe_unavailable, _}`, `{:match_unavailable, _}` or
  the write error). The caller must NOT resend (the customer would get a duplicate): the copy in the provider's
  Sent folder is recorded and anchored by a later `sync/2`. `{:error, :duplicate_message}` also means it was
  sent, and its record already exists.
  """
  @spec send(map(), struct(), Config.t()) ::
          {:ok, struct()}
          | {:error, {:sent_but_unrecorded, term()}}
          | {:error, :duplicate_message}
          | {:error, term()}
  def send(attrs, connection, %Config{} = config) when is_map(attrs) do
    message = %Message{
      direction: :outbound,
      to_addresses: to_list(Map.get(attrs, :to)),
      subject: Map.get(attrs, :subject),
      body: Map.get(attrs, :body),
      occurred_at: now()
    }

    with :ok <- ensure_configured(config),
         :ok <- ensure_owner(connection, config),
         :ok <- ensure_matchable(config),
         {:ok, receipt} <-
           config.provider.send(message, connection.external_account_id, config.provider_config) do
      message = %Message{message | external_id: Map.get(receipt, :external_id)}

      case record(message, connection, config) do
        {:ok, record, _match} -> {:ok, record}
        :duplicate -> {:error, :duplicate_message}
        {:error, reason} -> {:error, {:sent_but_unrecorded, reason}}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Recording one message

  # An external id no query can carry (NUL byte / invalid UTF-8) can neither be looked up nor stored: the message
  # is counted as failed and REPORTED, and the batch moves on. (Aborting would re-read it first on every run and
  # stall the mailbox behind one provider message: a deterministic failure is not an outage.)
  defp record(%Message{external_id: external_id} = message, connection, %Config{} = config)
       when is_binary(external_id) do
    if Match.queryable?(external_id) do
      do_record(message, connection, config)
    else
      Samen.Observability.Failure.report(:mailbox_unqueryable_external_id, config.org_id, :unqueryable_external_id)
      {:error, :unqueryable_external_id}
    end
  end

  defp record(%Message{} = message, connection, %Config{} = config), do: do_record(message, connection, config)

  defp do_record(%Message{} = message, connection, %Config{} = config) do
    case duplicate?(message, config) do
      {:ok, true} -> :duplicate
      {:ok, false} -> create_record(message, connection, config)
      {:error, reason} -> {:error, {:dedupe_unavailable, reason}}
    end
  end

  defp create_record(%Message{} = message, connection, %Config{} = config) do
    counterparty = Message.counterparty(message)

    with {:ok, person, company} <- match(counterparty, config) do
      {subject_key, subject_id} = anchor(person, company)

      with {:ok, record} <- insert_record(message, connection, config, counterparty, subject_key, subject_id, company),
           do: {:ok, record, if(person == :ambiguous, do: :ambiguous, else: :matched)}
    end
  end

  # Whether the person is gone cannot be guessed, so a failed read stops the call. The caller may hold an older copy of the connection: the row says
  # whether it was released since.
  defp ensure_owner(connection, config) do
    owner = owner(connection, config)

    if owner && Requests.gone?(to_string(owner), to_string(config.org_id), config.repo) do
      row = Ash.get!(config.connection_resource, connection.id, authorize?: false)
      if row.status != :disconnected, do: release(row, config)
      {:error, :owner_gone}
    else
      :ok
    end
  rescue
    e ->
      Failure.report(:mailbox_owner, config.org_id, e)
      {:error, :owner_unreadable}
  end

  defp owner(%{user_id: id}, _config) when is_binary(id), do: id
  defp owner(%_{id: id}, config), do: Ash.get!(config.connection_resource, id, authorize?: false).user_id
  defp owner(_no_row, _config), do: nil

  defp release(row, config) do
    with {:error, reason} <- disconnect(row, config), do: Failure.report_write(:mailbox_release, config.org_id, reason)
  end

  # Asked once for a batch. Without it a message of a contact nobody looked at yet would be recorded on nothing, for good.
  defp ensure_matchable(config) do
    if Match.ready?(config), do: :ok, else: {:error, {:match_unavailable, :addresses_not_ready}}
  rescue
    e ->
      Samen.Observability.Failure.report(:mailbox_match, config.org_id, e)
      {:error, {:match_unavailable, :read_failed}}
  end

  # The CRM match reads. A failed read is `{:error, {:match_unavailable, :read_failed}}` (reported), never "no match".
  defp match(counterparty, config) do
    person = Match.person_for_address(counterparty, config)
    company = Match.company_for(person, counterparty, config)
    {:ok, person, company}
  rescue
    e ->
      Samen.Observability.Failure.report(:mailbox_match, config.org_id, e)
      {:error, {:match_unavailable, :read_failed}}
  end

  defp insert_record(message, connection, config, counterparty, subject_key, subject_id, company) do
    config.message_resource
    |> Ash.Changeset.for_create(:create, %{
      org_id: config.org_id,
      connection_id: connection.id,
      direction: message.direction,
      external_id: message.external_id,
      thread_key: Match.thread_key(message),
      occurred_at: message.occurred_at || now(),
      subject_key: subject_key,
      subject_id: subject_id,
      company_id: company && company.id,
      # 🔒 vault-routed: subject/body → :pii_body, counterparty → :pii_email.
      subject: bounded(message.subject, config.max_subject_bytes),
      body: bounded(message.body, config.max_body_bytes),
      counterparty_address: Match.normalize(counterparty)
    })
    |> Ash.create(authorize?: false)
    |> tap(&tell_the_runs(&1, message, config, subject_key, subject_id))
  end

  # A workflow run may wait for this contact's reply. It is a hint: the run asks again by itself.
  defp tell_the_runs({:ok, _stored}, %{direction: :inbound}, config, "crm.person", person_id), do: Samen.Automation.Emails.reply_came(config.org_id, person_id)
  defp tell_the_runs(_not_stored, _message, _config, _subject_key, _subject_id), do: :ok

  # The provider's own immutable id is the dedupe key (org-pinned). A message with
  # no external id cannot be deduped — it is recorded (never silently dropped).
  #
  # FAIL-CLOSED (T74 fix round, LOW-2): a lookup that RAISES returns `{:error, _}`,
  # never `{:ok, false}`. Treating "I could not check" as "not a duplicate" would
  # re-post a customer-visible conversation onto a CRM timeline on any transient DB
  # blip — the caller aborts the batch instead and retries the same cursor.
  defp duplicate?(%Message{external_id: nil}, _config), do: {:ok, false}

  defp duplicate?(%Message{external_id: external_id}, config) do
    hit? =
      config.message_resource
      |> Ash.Query.new()
      |> Ash.Query.filter(org_id == ^config.org_id and external_id == ^external_id)
      |> Ash.Query.limit(1)
      |> Ash.read!(authorize?: false)
      |> Enum.any?()

    {:ok, hit?}
  rescue
    e -> {:error, Exception.message(e)}
  end

  # Primary anchor precedence: person ▸ company (matching ADR-041 §5.1's CRM
  # precedence). `company_id` rides alongside so a person-anchored message ALSO
  # appears on that company's timeline (zero timeline loss).
  @doc false
  @spec anchor(struct() | :ambiguous | nil, struct() | nil) :: {String.t() | nil, String.t() | nil}
  def anchor(person, nil) when person in [nil, :ambiguous], do: {nil, nil}
  def anchor(person, company) when person in [nil, :ambiguous], do: {"crm.company", company.id}
  def anchor(person, _company), do: {"crm.person", person.id}

  defp fetch(connection, config) do
    with {:error, reason} = error when reason in [:auth_failed, :unreachable, :not_configured] <-
           config.provider.fetch(connection.external_account_id, connection.cursor, config.provider_config) do
      note(connection, reason, config)
      error
    end
  end

  # What the caller holds may be older than the row, so the row says what the state is now. A released mailbox stays released. The caller gets
  # the provider's error also when it could not be written.
  defp note(connection, reason, config) do
    case Ash.get!(config.connection_resource, connection.id, authorize?: false) do
      %{status: :disconnected} -> :ok
      row -> row |> Ash.Changeset.for_update(:update, %{status: :error, last_error: reason}) |> Ash.update!(authorize?: false)
    end
  rescue
    e -> Samen.Observability.Failure.report_write(:mailbox_note_error, config.org_id, e)
  end

  # A page was read: a connection that was in error works again.
  defp works_again(connection, config) do
    case Ash.get!(config.connection_resource, connection.id, authorize?: false) do
      %{status: :error} = row -> {row, %{status: :connected, last_error: nil}}
      _ -> {connection, %{}}
    end
  end

  defp touch_connection(connection, cursor, config) do
    {connection, works} = works_again(connection, config)

    connection
    |> Ash.Changeset.for_update(:update, Map.merge(works, %{cursor: cursor, last_synced_at: now()}))
    |> Ash.update(authorize?: false)
  rescue
    # The cursor did not advance, so the next sync re-reads this page (the dedupe makes that a no-op). Reported, since
    # the `{:ok, connection}` below is the OLD row, not an update.
    e ->
      Samen.Observability.Failure.report_write(:mailbox_touch_connection, config.org_id, e)
      {:ok, connection}
  end

  defp ensure_configured(%Config{} = config) do
    cond do
      not Samen.Suites.on?(:mailbox) -> {:error, :suite_off}
      Config.configured?(config) -> :ok
      true -> {:error, :not_configured}
    end
  end

  defp bounded(nil, _max), do: nil

  defp bounded(value, max) when is_binary(value) do
    value |> binary_part(0, min(byte_size(value), max)) |> Sanitize.plain_text()
  end

  defp bounded(value, max), do: value |> to_string() |> bounded(max)

  defp to_list(nil), do: []
  defp to_list(value) when is_binary(value), do: [value]
  defp to_list(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp to_list(_), do: []

  defp provider_label(module) when is_atom(module),
    do: module |> Module.split() |> List.last() |> Macro.underscore()

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
