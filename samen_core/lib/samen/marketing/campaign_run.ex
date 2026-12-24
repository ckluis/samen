defmodule Samen.Marketing.CampaignRun do
  @moduledoc """
  What a campaign's job does (ADR-014 §7). `Samen.Marketing.CampaignWorker` calls `step/1` until nothing is queued.

  First the audience: the subscribers of the segment, in the order of their ids, become queued `Send` rows, one step's worth at a
  time. The rows and the place reached are written together, and the database refuses a second row for the same person.

  Then the sending. For each row, `take/2` does in one transaction what decides whether an email goes: the campaign is still sending
  in this run (its row is held, so a pause waits for the transaction and comes before the next email), the row is still queued, and
  the person may be mailed now. Only after the commit is the provider called. A row that was taken is never taken again: when the job
  dies in between, nobody knows whether the email left, and it ends as `:interrupted` instead of leaving twice.

  A provider's error ends the row as failed for the same reason: a time-out may have been an accepted email. Two answers say that
  nothing left, and put the row back: the provider asks to wait, or no provider is configured.
  """

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Api.PiiResolution
  alias Samen.Delivery.{Chokepoint, Message, Throttle}
  alias Samen.Marketing.{Campaigns, Consent, Mount}
  alias Samen.Observability.Failure
  alias Samen.Scopes.Marketing.SendWorker

  # So many emails in a row that did not leave stop the campaign: the next ones would fail as well.
  @streak 10

  # A step ends after this many seconds, and the next one goes on.
  @budget 300

  @not_configured [:adapter_unconfigured, :not_configured, :not_implemented]

  @type ref :: %{
          required(:mount) => Mount.t(),
          required(:org_id) => String.t(),
          required(:campaign_id) => String.t(),
          required(:run) => pos_integer(),
          required(:streak) => non_neg_integer(),
          required(:last?) => boolean(),
          optional(:budget) => non_neg_integer(),
          optional(:now) => DateTime.t()
        }

  @doc """
  One step. `{:next, streak}` when another one should follow, `:ok` when the run is over or was stopped, `{:snooze, seconds}` when the
  provider asks to wait, and `{:error, reason}` when the step has to be tried again. `last?` says that it will not be. `budget` is how
  many seconds the step may take, and `now` the time an interrupted email is judged by; both are for tests.
  """
  @spec step(ref()) :: {:next, non_neg_integer()} | :ok | {:snooze, pos_integer()} | {:error, atom()}
  def step(ref) do
    config = Campaigns.config!()

    with {:ok, campaign} <- running(ref),
         :ok <- provider(ref),
         {:ok, content} <- content(ref, campaign) do
      if campaign.audience_read_at,
        do: send_batch(ref, content, config),
        else: read_audience(ref, config, deadline(ref))
    else
      :stopped -> :ok
      {:stop, reason} -> stop(ref, reason)
    end
  rescue
    e ->
      # By name and module only: the message of an exception can carry the values of the query.
      Failure.report_write(:marketing_campaign_step, ref.org_id, e)
      if ref.last?, do: stop(ref, :gave_up)
      {:error, :step_failed}
  end

  defp deadline(ref), do: System.monotonic_time(:second) + Map.get(ref, :budget, @budget)
  defp in_time?(deadline), do: System.monotonic_time(:second) < deadline

  # -- what the run needs ---------------------------------------------------------------------------------------------

  defp running(ref, lock \\ nil) do
    query = from(c in ref.mount.campaign, where: c.id == ^ref.campaign_id and c.org_id == ^ref.org_id)

    query =
      case lock do
        nil -> query
        :share -> from(c in query, lock: "FOR SHARE")
        :update -> from(c in query, lock: "FOR UPDATE")
      end

    case ref.mount.repo.one(query) do
      %{status: :sending, run: run, archived_at: nil} = campaign when run == ref.run -> {:ok, campaign}
      _paused_cancelled_continued_or_archived -> :stopped
    end
  end

  defp provider(ref), do: if(Chokepoint.ready?(ref.org_id, provider_opts()), do: :ok, else: {:stop, :mail_not_configured})

  defp provider_opts do
    [fallback_adapter: SendWorker.resolve_adapter(), fallback_config: SendWorker.adapter_config(), env: SendWorker.env()]
  end

  defp content(ref, campaign) do
    case own(ref.mount.template, campaign.template_id, ref.org_id) do
      nil -> {:stop, :template_missing}
      template -> {:ok, %{subject: template.subject_line, html_body: template.body_html, text_body: plain(template)}}
    end
  end

  defp own(resource, id, org_id) do
    resource
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    # authz-scope: the framework's own job; one row by id, bounded to the campaign's organization
    |> Ash.read_one!(authorize?: false)
  end

  # A provider wants a plain text beside the HTML. A template without one gets the words of its HTML.
  defp plain(%{body_text: text, body_html: html}) do
    if is_binary(html) and String.trim(text || "") == "", do: text(html), else: text
  end

  defp text(html) do
    html
    |> then(&Regex.replace(~r/<(script|style)\b.*?<\/\1\s*>/is, &1, ""))
    |> then(&Regex.replace(~r/<br\s*\/?>|<\/(p|div|h[1-6]|li|tr)\s*>/i, &1, "\n"))
    |> then(&Regex.replace(~r/<[^>]*>/s, &1, ""))
    |> String.replace(["&nbsp;", "&lt;", "&gt;", "&quot;", "&#39;"], &Map.fetch!(%{"&nbsp;" => " ", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&#39;" => "'"}, &1))
    |> String.replace("&amp;", "&")
    |> String.trim()
  end

  # -- the audience ---------------------------------------------------------------------------------------------------

  defp read_audience(ref, config, deadline) do
    case in_transaction(ref, fn -> audience_page(ref, config.batch_size) end) do
      {:ok, :more} -> if in_time?(deadline), do: read_audience(ref, config, deadline), else: {:next, 0}
      {:ok, :done} -> {:next, 0}
      {:error, :stopped} -> :ok
      {:error, {:stop, reason}} -> stop(ref, reason)
    end
  end

  defp audience_page(ref, size) do
    %{repo: repo, segment: segment, subscriber: subscribers, send: sends} = ref.mount
    campaign = running!(ref, :update)
    segment = own(segment, campaign.segment_id, ref.org_id) || repo.rollback({:stop, :segment_missing})

    query =
      from(s in subscribers,
        where: s.org_id == ^ref.org_id and s.status == ^audience_status(segment) and is_nil(s.archived_at),
        order_by: [asc: s.id],
        limit: ^size,
        select: s.id
      )

    ids = repo.all(if(campaign.audience_after, do: from(s in query, where: s.id > ^campaign.audience_after), else: query))
    now = now()

    rows =
      for id <- ids do
        %{
          id: Ash.UUID.generate(),
          org_id: ref.org_id,
          campaign_id: campaign.id,
          template_id: campaign.template_id,
          subscriber_id: id,
          status: :queued,
          run: ref.run,
          queued_at: now,
          inserted_at: now,
          updated_at: now
        }
      end

    # A person who has a row of this campaign already keeps that one.
    repo.insert_all(sends, rows, on_conflict: :nothing, conflict_target: [:campaign_id, :subscriber_id])

    done? = length(ids) < size
    set = [updated_at: now] ++ if(ids == [], do: [], else: [audience_after: List.last(ids)]) ++ if(done?, do: [audience_read_at: now], else: [])
    repo.update_all(from(c in ref.mount.campaign, where: c.id == ^campaign.id), set: set)
    if done?, do: :done, else: :more
  end

  @doc "The state of the subscribers a segment means: its rule, and `:active` when the rule says nothing known."
  @spec audience_status(Ash.Resource.Record.t()) :: atom()
  def audience_status(%{filter_criteria: %{"status" => status}}) when status in ["unsubscribed", "bounced", "complained"],
    do: String.to_existing_atom(status)

  def audience_status(_segment), do: :active

  # -- the sending ----------------------------------------------------------------------------------------------------

  defp send_batch(ref, content, config) do
    interval = div(60_000, config.per_minute)
    until = deadline(ref)

    queued =
      from(s in ref.mount.send,
        where: s.org_id == ^ref.org_id and s.campaign_id == ^ref.campaign_id and s.status == ^:queued and not is_nil(s.run),
        order_by: [asc: s.id],
        limit: ^config.batch_size,
        select: s.id
      )

    case ref.mount.repo.all(queued) do
      [] ->
        finish(ref)

      ids ->
        ids
        |> Enum.reduce_while({ref.streak, 0}, fn id, {streak, moved} ->
          if in_time?(until), do: ref |> paced(id, content, interval) |> tally(ref, streak, moved), else: {:halt, {streak, moved + 1}}
        end)
        |> case do
          {:over, result} -> result
          # every email of this step stays queued because its address could not be read: wait and try again
          {_streak, 0} -> {:error, :address_unreadable}
          {streak, _moved} -> {:next, streak}
        end
    end
  end

  defp tally(:moved, _ref, _streak, moved), do: {:cont, {0, moved + 1}}
  defp tally(:refused, _ref, streak, moved), do: {:cont, {streak, moved + 1}}
  defp tally(:failed, ref, streak, moved), do: unlucky(ref, streak + 1, moved + 1, :provider_failing)
  defp tally(:unreadable, ref, streak, moved), do: unlucky(ref, streak + 1, moved, :address_unreadable)
  defp tally(:stopped, _ref, _streak, _moved), do: {:halt, {:over, :ok}}
  defp tally({:wait, seconds}, _ref, _streak, _moved), do: {:halt, {:over, {:snooze, seconds}}}
  defp tally(:not_configured, ref, _streak, _moved), do: {:halt, {:over, stop(ref, :mail_not_configured)}}

  defp unlucky(ref, streak, _moved, reason) when streak >= @streak, do: {:halt, {:over, stop(ref, reason)}}
  defp unlucky(_ref, streak, moved, _reason), do: {:cont, {streak, moved}}

  # An email that went to the provider takes its share of the minute; one that was refused before takes none.
  defp paced(ref, id, content, interval) do
    started = System.monotonic_time(:millisecond)
    result = send_one(ref, id, content)
    left = started + interval - System.monotonic_time(:millisecond)
    if result in [:moved, :failed], do: Process.sleep(max(left, 0))
    result
  end

  defp send_one(ref, id, content) do
    case take(ref, id) do
      {:ok, {:send, subscriber}} -> hand_over(ref, id, subscriber, content)
      {:ok, :refused} -> :refused
      # another worker has it
      {:ok, :gone} -> :refused
      {:error, :stopped} -> :stopped
      # the lists could not be read, so nobody is mailed on a guess: the row is still queued and the step is tried again
      {:error, :lists_unreadable} -> raise "the suppression list or the consent ledger could not be read"
    end
  end

  @doc false
  # Take one email from the queue, or refuse it. Everything that decides is read here, in one transaction.
  @spec take(ref(), String.t()) :: {:ok, {:send, Ash.Resource.Record.t()} | :refused | :gone} | {:error, :stopped | :lists_unreadable}
  def take(ref, id) do
    in_transaction(ref, fn ->
      running!(ref, :share)
      %{repo: repo, send: sends} = ref.mount

      row =
        repo.one(
          from(s in sends,
            where: s.id == ^id and s.org_id == ^ref.org_id and s.status == ^:queued and not is_nil(s.run),
            lock: "FOR UPDATE SKIP LOCKED"
          )
        )

      with %{} <- row,
           {:ok, subscriber} <- mailable(ref, row.subscriber_id) do
        write(ref, id, {:send, subscriber}, status: :sending, taken_at: now())
      else
        nil -> :gone
        {:refused, reason} -> write(ref, id, :refused, status: :suppressed, reason: reason)
        {:error, :unavailable} -> repo.rollback(:lists_unreadable)
      end
    end)
  end

  # May this person be mailed now?
  defp mailable(ref, subscriber_id) do
    subscriber =
      ref.mount.subscriber
      |> Ash.Query.filter(id == ^subscriber_id and org_id == ^ref.org_id)
      |> Ash.Query.ensure_selected([:email, :status])
      # authz-scope: the framework's own job; one subscriber by id, bounded to the campaign's organization
      |> Ash.read_one!(authorize?: false)

    with {:ok, subscriber} <- subscribed(subscriber),
         {:ok, false} <- on_list(ref, subscriber_id),
         {:ok, false} <- Chokepoint.suppression(ref.org_id, subscriber_id),
         {:ok, consent} when consent != :withdrawn <- Consent.state_result(ref.mount.consent_event, ref.org_id, subscriber_id) do
      {:ok, subscriber}
    else
      {:ok, true} -> {:refused, :suppression_list}
      {:ok, :withdrawn} -> {:refused, :consent_withdrawn}
      other -> other
    end
  end

  defp subscribed(nil), do: {:refused, :subscriber_removed}
  defp subscribed(%{status: :active} = subscriber), do: {:ok, subscriber}
  defp subscribed(%{status: status}), do: {:refused, status}

  defp on_list(ref, subscriber_id) do
    {:ok,
     ref.mount.repo.exists?(
       from(l in ref.mount.suppression, where: l.org_id == ^ref.org_id and l.subscriber_id == ^subscriber_id and l.active == ^true)
     )}
  end

  # The row is taken and committed. From here on it is written once more, or stays as it is.
  defp hand_over(ref, id, subscriber, content) do
    case address(ref, subscriber) do
      {:ok, address} -> ref |> deliver(id, subscriber, content, address) |> settle(ref, id)
      :gone -> write(ref, id, :refused, status: :suppressed, reason: :no_address)
      :unreadable when ref.last? -> write(ref, id, :failed, status: :failed, reason: :address_unreadable)
      :unreadable -> back(ref, id, :unreadable)
    end
  end

  defp address(ref, subscriber) do
    [resolved] = PiiResolution.resolve([subscriber], ref.mount.subscriber, %{plane: :tenant}, repo: ref.mount.repo)

    case resolved.email do
      email when is_binary(email) -> if String.trim(email) == "", do: :gone, else: {:ok, String.trim(email)}
      nil -> :gone
      _masked -> if Samen.Vault.vault_state(subscriber.id, ref.mount.repo) == :live, do: :unreadable, else: :gone
    end
  end

  defp deliver(ref, id, subscriber, content, address) do
    message = %Message{send_id: id, org_id: ref.org_id, to_subscriber_id: subscriber.id}
    content = Map.put(content, :resolve_recipient, fn %Message{} -> {:ok, address} end)
    Chokepoint.send(message, [content: content] ++ provider_opts())
  rescue
    e ->
      Failure.report_write(:marketing_campaign_deliver, ref.org_id, e)
      {:error, :raised}
  end

  defp settle({:ok, receipt}, ref, id) do
    write(ref, id, :moved, status: :delivered, reason: nil, sent_at: now(), provider_message_id: provider_id(receipt))
  end

  defp settle({:error, :suppressed}, ref, id), do: write(ref, id, :refused, status: :suppressed, reason: :suppression_list)
  defp settle({:error, reason}, ref, id) when reason in @not_configured, do: back(ref, id, :not_configured)

  defp settle({:error, {:throttled, _}} = throttled, ref, id) do
    {:snooze, seconds} = Throttle.oban_result(throttled)
    back(ref, id, {:wait, seconds})
  end

  defp settle({:error, _reason}, ref, id), do: write(ref, id, :failed, status: :failed, reason: :provider_error)

  defp provider_id(%{provider_message_id: id}) when not is_nil(id), do: to_string(id)
  defp provider_id(_receipt), do: nil

  # Nothing left, so the email is as it was before it was taken.
  defp back(ref, id, result), do: write(ref, id, result, status: :queued, taken_at: nil)

  defp write(ref, id, result, set) do
    {1, _} = ref.mount.repo.update_all(from(s in ref.mount.send, where: s.id == ^id and s.org_id == ^ref.org_id), set: [updated_at: now()] ++ set)
    result
  end

  # -- the end --------------------------------------------------------------------------------------------------------

  # Nothing is queued. An email still in the provider's hands is another worker's; one that has been there for too long is a dead one's.
  defp finish(ref) do
    lost = DateTime.add(Map.get(ref, :now, now()), -Campaigns.interrupted_after())
    sends = from(s in ref.mount.send, where: s.org_id == ^ref.org_id and s.campaign_id == ^ref.campaign_id)

    in_transaction(ref, fn ->
      running!(ref, :update)
      repo = ref.mount.repo
      repo.update_all(from(s in sends, where: s.status == ^:sending and s.taken_at < ^lost), set: [status: :failed, reason: :interrupted, updated_at: now()])

      cond do
        repo.exists?(from(s in sends, where: s.status == ^:sending)) -> :wait
        repo.exists?(from(s in sends, where: not is_nil(s.sent_at))) -> close(ref, status: :sent, sent_at: now()) && :sent
        repo.exists?(sends) -> repo.rollback({:stop, :nobody_reached})
        true -> repo.rollback({:stop, :no_recipients})
      end
    end)
    |> case do
      {:ok, :wait} -> {:snooze, 60}
      {:ok, :sent} -> :ok
      {:error, :stopped} -> :ok
      {:error, {:stop, reason}} -> stop(ref, reason)
    end
  end

  # The campaign ends as failed, with the reason, and the organization is told once.
  defp stop(ref, reason) do
    if close(ref, status: :failed, failure_reason: reason) do
      Samen.AuditEvent.insert(ref.mount.repo, %{
        event_type: "system",
        subject_id: ref.campaign_id,
        correlation_id: ref.org_id,
        detail: "marketing.campaign.failed run=#{ref.run} reason=#{reason}"
      })

      Samen.Notifications.Engine.emit(%{
        org_id: ref.org_id,
        recipient_id: ref.org_id,
        event_type: "marketing.campaign.failed",
        channel: :in_app,
        rendered_body: "The sending of a campaign stopped. The campaign's page says why.",
        metadata: %{"campaign_id" => ref.campaign_id, "reason" => to_string(reason)}
      })
    end

    :ok
  end

  defp close(ref, set) do
    query = from(c in ref.mount.campaign, where: c.id == ^ref.campaign_id and c.org_id == ^ref.org_id and c.status == ^:sending and c.run == ^ref.run)
    {count, _} = ref.mount.repo.update_all(query, set: [updated_at: now()] ++ set)
    count == 1
  end

  defp running!(ref, lock) do
    case running(ref, lock) do
      {:ok, campaign} -> campaign
      :stopped -> ref.mount.repo.rollback(:stopped)
    end
  end

  defp in_transaction(ref, fun), do: ref.mount.repo.transaction(fun)

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)
end
