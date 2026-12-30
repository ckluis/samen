defmodule Samen.Marketing.CampaignRun do
  @moduledoc false
  # What a campaign's job does (ADR-014 §7). `Samen.Marketing.CampaignWorker` calls `step/1` until nothing is queued.
  #
  # First the audience: the subscribers of the segment, in the order of their ids, become queued `Send` rows, one batch in each
  # step. The rows and the place reached are written together, and the database refuses a second row for the same person.
  #
  # Then the sending. For each row, `take/2` does in one transaction what decides whether an email goes: the campaign is still sending
  # in this run (its row is held, so a pause waits for the transaction and comes before the next email), the row is still queued, and
  # the person may be mailed now (`Samen.Marketing.Email`). Only after the commit is the provider called. A row that was taken is never
  # taken again: when the job dies in between, nobody knows whether the email left, and it ends as `:interrupted` instead of leaving
  # twice (`Samen.Delivery.Claim`).
  #
  # A provider's error ends the row as failed for the same reason: a time-out may have been an accepted email. Two answers say that
  # nothing left, and put the row back: the provider asks to wait, or no provider is configured.

  use Gettext, backend: Samen.Gettext

  import Ecto.Query, only: [from: 2]
  require Ash.Query

  alias Samen.Delivery.Claim
  alias Samen.Marketing.{Campaigns, Email, Mount}
  alias Samen.Observability.Failure
  alias Samen.RowSecurity

  # So many emails in a row that did not leave stop the campaign: the next ones would fail as well.
  @streak 10

  # A step ends after this many seconds, and the next one goes on.
  @budget 300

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
         {:ok, content} <- Email.prepare(ref.mount, ref.org_id, campaign.template_id) do
      if campaign.audience_read_at,
        do: send_batch(ref, content, config),
        else: read_audience(ref, config)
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

  defp own(resource, id, org_id) do
    resource
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    # authz-scope: the framework's own job; one row by id, bounded to the campaign's organization
    |> Ash.read_one!(authorize?: false)
  end

  # -- the audience ---------------------------------------------------------------------------------------------------

  defp read_audience(ref, config) do
    case in_transaction(ref, fn -> audience_page(ref, config.batch_size) end) do
      {:ok, _count} -> {:next, 0}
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
    length(ids)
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
      {:ok, {:send, subscriber}} -> ref |> hand_over(id, subscriber, content) |> outcome()
      # refused, or another worker has it
      {:ok, _refused_or_gone} -> :refused
      {:error, :stopped} -> :stopped
      # the lists could not be read, so nobody is mailed on a guess: the row is still queued and the step is tried again
      {:error, :lists_unreadable} -> raise "the suppression list or the consent ledger could not be read"
    end
  end

  @doc false
  # Take one email from the queue, or refuse it. Everything that decides is read here, in one transaction.
  @spec take(ref(), String.t()) ::
          {:ok, {:send, Ash.Resource.Record.t()} | {:refused, atom()} | :gone} | {:error, :stopped | :lists_unreadable}
  def take(ref, id) do
    RowSecurity.with_org(ref.org_id, fn ->
      may_go = fn row ->
        case Email.mailable(ref.mount, ref.org_id, row.subscriber_id) do
          {:ok, subscriber} -> {:send, subscriber}
          {:refuse, reason} -> {:refuse, reason}
          {:error, :unavailable} -> {:stop, :lists_unreadable}
        end
      end

      # the campaign first: whoever pauses it holds its row and then waits for no email
      still_sending = fn -> with {:ok, _campaign} <- running(ref, :share), do: :ok end
      Claim.take(claim(ref), id, may_go, still_sending)
    end)
  end

  # The emails this campaign queued itself. One that somebody queued by hand has no run and a job of its own.
  defp claim(ref) do
    %{
      repo: ref.mount.repo,
      rows: from(s in ref.mount.send, where: s.org_id == ^ref.org_id and s.campaign_id == ^ref.campaign_id and not is_nil(s.run))
    }
  end

  # The row is taken and committed. From here on it is written once more, or stays as it is.
  defp hand_over(ref, id, subscriber, content) do
    case Email.hand_over(ref.mount, ref.org_id, id, subscriber, content) do
      :no_address -> Claim.refuse(claim(ref), id, :no_address)
      :unreadable when ref.last? -> Claim.fail(claim(ref), id, :address_unreadable)
      :unreadable -> Claim.back(claim(ref), id, :unreadable)
      answer -> Claim.settle(claim(ref), id, answer)
    end
  end

  defp outcome(:delivered), do: :moved
  defp outcome({:refused, _reason}), do: :refused
  defp outcome({:failed, _reason}), do: :failed
  defp outcome({:back, back}), do: back

  # -- the end --------------------------------------------------------------------------------------------------------

  # Nothing is queued. An email still in the provider's hands is another worker's; one that has been there for too long is a dead one's.
  defp finish(ref) do
    lost = DateTime.add(Map.get(ref, :now, now()), -Campaigns.interrupted_after())
    sends = from(s in ref.mount.send, where: s.org_id == ^ref.org_id and s.campaign_id == ^ref.campaign_id)

    in_transaction(ref, fn ->
      running!(ref, :update)
      repo = ref.mount.repo
      Claim.interrupted(%{repo: repo, rows: sends}, lost)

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
        rendered_body: fn -> gettext("The sending of a campaign stopped. The campaign's page says why.") end,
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
