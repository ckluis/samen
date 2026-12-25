defmodule Samen.Marketing.Campaigns do
  @moduledoc """
  A campaign is sent in the background (ADR-014 §7). This module is what a page calls: start, pause, continue, cancel, and how
  far a campaign is.

      Samen.Marketing.Campaigns.start(campaign, template_id, segment_id, scope: scope)
      Samen.Marketing.Campaigns.progress(campaign)

  The four moves are actions of the host's `Campaign`, so its policies decide who may run them (an admin), and
  `Samen.Marketing.CampaignChange` says from which state. The state, the audit event and the job are written in one
  transaction. `Samen.Marketing.CampaignWorker` does the rest through `Samen.Marketing.CampaignRun`.

  ## What holds

    * A person gets at most one email of a campaign. The database holds one row per campaign and subscriber, and a row that
      left the queue is not sent again, also when nobody knows whether its email arrived (`:interrupted`).
    * The suppression list, the subscription and the consent ledger are read when the email is about to be sent.
    * A pause or a cancel stops the next email. An email the provider is taking at that moment still goes.
    * Without a configured mail provider the campaign ends as `:failed` with `:mail_not_configured`, never as `:sent`.
    * A template that is switched off is not sent: the start is refused, and a campaign that is being sent stops.
    * Every email has a link to unsubscribe, in its text and in the headers a mail program reads
      (`Samen.Marketing.Unsubscribe`). A campaign without a working link does not send.
    * An email has the sender its template names, or does not leave (`Samen.Delivery.Senders`).

  ## Configuration

      config :samen_core, Samen.Marketing.Campaigns,
        batch_size: 100,
        per_minute: 600

  `batch_size` is how many subscribers one step reads and how many emails one job sends; `per_minute` is how many emails of one
  campaign leave in a minute at most. Two campaigns at the same time have it each. Both are whole numbers from 1; another value
  stops the start of the app (`config!/0`).
  """

  import Ecto.Query, only: [from: 2]

  alias Samen.Marketing.{CampaignWorker, Mount}

  @defaults %{batch_size: 100, per_minute: 600}
  @limits %{batch_size: 10_000, per_minute: 60_000}

  # Nothing moved for this long although a job should be at work.
  @stuck_after 600

  # An email that has been in the provider's hands for longer than this belongs to a job that died.
  @interrupted_after 600

  @live ["available", "scheduled", "executing", "retryable"]

  @failure_reasons [
    :mail_not_configured,
    :provider_without_headers,
    :template_missing,
    :template_disabled,
    :unsubscribe_not_set_up,
    :sender_not_verified,
    :sender_invalid,
    :segment_missing,
    :no_recipients,
    :nobody_reached,
    :provider_failing,
    :address_unreadable,
    :gave_up
  ]

  @refusals [:suppression_list, :unsubscribed, :bounced, :complained, :consent_withdrawn, :no_address, :subscriber_removed]
  # An email of a campaign knows the first three. The others end a single email; a campaign stops with them before it takes one.
  @send_reasons @refusals ++
                  [:provider_error, :address_unreadable, :interrupted] ++
                  [
                    :gave_up,
                    :suite_off,
                    :provider_without_headers,
                    :template_missing,
                    :template_disabled,
                    :unsubscribe_not_set_up,
                    :sender_not_verified,
                    :sender_invalid
                  ]

  @type progress :: %{
          queued: non_neg_integer(),
          sending: non_neg_integer(),
          sent: non_neg_integer(),
          refused: non_neg_integer(),
          failed: non_neg_integer(),
          reasons: %{atom() => pos_integer()},
          stuck: :no_job | :no_progress | nil,
          waiting_until: DateTime.t() | nil,
          moved_at: DateTime.t() | nil,
          continuable: boolean()
        }

  @doc "Why a campaign can stop by itself."
  @spec failure_reasons() :: [atom()]
  def failure_reasons, do: @failure_reasons

  @doc "Why an email, of a campaign or a single one, can be refused or fail."
  @spec send_reasons() :: [atom()]
  def send_reasons, do: @send_reasons

  @doc false
  def interrupted_after, do: @interrupted_after

  @doc "The configuration. Raises on a value that is not a whole number within its limits."
  @spec config!() :: %{batch_size: pos_integer(), per_minute: pos_integer()}
  def config! do
    given = Application.get_env(:samen_core, __MODULE__, [])

    for {key, default} <- @defaults, into: %{} do
      value = Keyword.get(given, key, default)

      unless is_integer(value) and value in 1..@limits[key] do
        raise ArgumentError,
              "config :samen_core, Samen.Marketing.Campaigns, #{key}: must be a whole number from 1 to #{@limits[key]}, got: #{inspect(value)}"
      end

      {key, value}
    end
  end

  @doc """
  Send `campaign` to a segment. `opts` are Ash's: `scope:`, or `authorize?: false` for the app's own work.

  `{:error, {:refused, sentence}}` when the state, the template or the segment do not allow it; the sentence is for the person.
  """
  @spec start(Ash.Resource.Record.t(), String.t(), String.t(), keyword()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def start(campaign, template_id, segment_id, opts),
    do: move(campaign, :start_sending, %{template_id: template_id, segment_id: segment_id}, opts)

  @doc "Stop `campaign` before its next email. It can be continued."
  @spec pause(Ash.Resource.Record.t(), keyword()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def pause(campaign, opts), do: move(campaign, :pause, %{}, opts)

  @doc "Go on with what is still queued: after a pause, a failure, or when a run got stuck."
  @spec continue(Ash.Resource.Record.t(), keyword()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def continue(campaign, opts), do: move(campaign, :continue, %{}, opts)

  @doc "Stop `campaign` before its next email, for good."
  @spec cancel(Ash.Resource.Record.t(), keyword()) :: {:ok, Ash.Resource.Record.t()} | {:error, term()}
  def cancel(campaign, opts), do: move(campaign, :cancel, %{}, opts)

  defp move(campaign, action, args, opts) do
    campaign
    |> Ash.Changeset.for_update(action, args, opts)
    |> Ash.update()
    |> case do
      {:ok, campaign} -> {:ok, campaign}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, %{errors: errors} = error} -> refusal(errors) || {:error, error}
      {:error, error} -> {:error, error}
    end
  end

  defp refusal(errors) do
    Enum.find_value(errors, fn error ->
      if Map.get(error, :field) == :status and is_binary(Map.get(error, :message)), do: {:error, {:refused, error.message}}
    end)
  end

  @doc """
  How far `campaign` is, counted from its rows. `opts`: `:now`.

    * `queued`, `sending`, `sent`, `refused`, `failed`: how many emails are in each state. `sending` is in the provider's hands;
      one that has been for ten minutes belongs to a job that died, and counts as failed with `:interrupted`.
    * `reasons`: how many refused and failed emails have each reason.
    * `stuck`: `:no_job` when the campaign is sending and no job is left that would do it, `:no_progress` when nothing has moved for
      ten minutes although a job should be at work, `nil` otherwise.
    * `waiting_until`: when the job goes on, if it waits: the provider asked for it, or an attempt failed.
    * `continuable`: whether `continue/2` has something to do.
  """
  @spec progress(Ash.Resource.Record.t(), keyword()) :: progress()
  def progress(campaign, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    mount = Mount.of(campaign.__struct__)
    %{org_id: org_id} = row = mount.repo.get!(mount.campaign, campaign.id)
    lost = DateTime.add(now, -@interrupted_after)

    sends = from(s in mount.send, where: s.org_id == ^org_id and s.campaign_id == ^row.id)

    counted = mount.repo.all(from(s in sends, group_by: [s.status, s.reason], select: {s.status, s.reason, count(s.id), max(s.taken_at)}))
    interrupted = mount.repo.aggregate(from(s in sends, where: s.status == ^:sending and s.taken_at < ^lost), :count)

    counts =
      for {status, reason, count, _at} <- counted, reduce: %{queued: 0, sending: 0, sent: 0, refused: 0, failed: 0, reasons: %{}} do
        acc -> acc |> Map.update!(bucket(status), &(&1 + count)) |> because(reason, count)
      end

    counts = %{counts | sending: counts.sending - interrupted, failed: counts.failed + interrupted} |> because(:interrupted, interrupted)
    moved_at = Enum.reduce([row.updated_at | Enum.map(counted, &elem(&1, 3))], row.started_at, &latest/2)

    counts
    |> Map.merge(state(row, moved_at, now, mount))
    |> Map.merge(%{moved_at: moved_at, continuable: continuable?(row, counts)})
  end

  defp bucket(:queued), do: :queued
  defp bucket(:sending), do: :sending
  defp bucket(status) when status in [:delivered, :bounced], do: :sent
  defp bucket(:suppressed), do: :refused
  defp bucket(status) when status in [:failed, :blocked], do: :failed

  defp because(counts, reason, count) when is_nil(reason) or count == 0, do: counts
  defp because(counts, reason, count), do: %{counts | reasons: Map.update(counts.reasons, reason, count, &(&1 + count))}

  defp latest(nil, at), do: at
  defp latest(at, nil), do: at
  defp latest(a, b), do: Enum.max([a, b], DateTime)

  defp continuable?(%{status: status}, _counts) when status in [:paused, :sending], do: true
  defp continuable?(%{status: :failed, failure_reason: :no_recipients}, _counts), do: true
  defp continuable?(%{status: :failed} = row, counts), do: counts.queued > 0 or is_nil(row.audience_read_at)
  defp continuable?(_row, _counts), do: false

  defp state(%{status: :sending} = row, moved_at, now, mount) do
    case live_job(row, mount.repo) do
      nil ->
        %{stuck: :no_job, waiting_until: nil}

      %{state: state, scheduled_at: at} when state in ["scheduled", "retryable"] ->
        if DateTime.after?(at, now), do: %{stuck: nil, waiting_until: at}, else: %{stuck: standing(latest(moved_at, at), now), waiting_until: nil}

      _at_work ->
        %{stuck: standing(moved_at, now), waiting_until: nil}
    end
  end

  defp state(_row, _moved_at, _now, _mount), do: %{stuck: nil, waiting_until: nil}

  defp standing(moved_at, now), do: if(DateTime.diff(now, moved_at) > @stuck_after, do: :no_progress)

  defp live_job(row, repo) do
    worker = inspect(CampaignWorker)

    repo.one(
      from(j in Oban.Job,
        where: j.worker == ^worker and j.state in @live,
        where: fragment("?->>'campaign_id' = ? and ?->>'run' = ?", j.args, ^row.id, j.args, ^to_string(row.run)),
        order_by: [desc: j.id],
        limit: 1
      )
    )
  end
end
