defmodule Samen.Marketing.CampaignChange do
  @moduledoc false
  # The four moves a person makes with a campaign (`Samen.Marketing.Campaigns`): `move:` is `:start_sending`, `:pause`, `:continue`
  # or `:cancel`.
  #
  # The row is locked and its stored state decides, so two people who press at the same time make one move. A start and a
  # continue raise `run` and enqueue the job in the same transaction; the job of an earlier run stops when it finds the number
  # changed. Each move is an audit event with the id of the person.
  use Ash.Resource.Change

  require Ash.Query

  alias Samen.Marketing.{CampaignWorker, Mount}

  @from %{
    start_sending: [:draft, :scheduled],
    pause: [:sending],
    continue: [:paused, :failed, :sending],
    cancel: [:draft, :scheduled, :sending, :paused, :failed]
  }

  @impl true
  def change(changeset, opts, context) do
    move = Keyword.fetch!(opts, :move)
    actor = context.actor

    changeset
    |> Ash.Changeset.before_action(&decide(&1, move))
    |> Ash.Changeset.after_action(fn changeset, campaign -> record(campaign, changeset.data.org_id, move, actor) end)
  end

  defp decide(changeset, move) do
    mount = Mount.of(changeset.resource)

    with {:ok, campaign} <- locked(mount, changeset.data.id),
         :ok <- allowed(campaign, move),
         {:ok, attrs} <- attrs(move, campaign, changeset, mount) do
      # the stored row, not the one the caller read: a value somebody else wrote since is compared with, not overwritten
      Ash.Changeset.force_change_attributes(%{changeset | data: campaign}, attrs)
    else
      {:refused, sentence} -> Ash.Changeset.add_error(changeset, field: :status, message: sentence)
    end
  end

  defp locked(mount, id) do
    mount.campaign
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.Query.lock(:for_update)
    # authz-scope: the row the action was already authorized for, read again under a lock
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> {:refused, "This campaign is in the archive."}
      campaign -> {:ok, campaign}
    end
  end

  defp allowed(campaign, move) do
    if campaign.status in @from[move], do: :ok, else: {:refused, refusal(move, campaign.status)}
  end

  defp refusal(:start_sending, :sending), do: "This campaign is already being sent."
  defp refusal(:start_sending, :sent), do: "This campaign was sent."
  defp refusal(:start_sending, :cancelled), do: "This campaign was cancelled."
  defp refusal(:start_sending, _paused_or_failed), do: "This campaign was started before. Continue it instead."
  defp refusal(:pause, _status), do: "Only a campaign that is being sent can be paused."
  defp refusal(:continue, _status), do: "Only a paused or failed campaign can be continued."
  defp refusal(:cancel, _status), do: "This campaign is finished."

  defp attrs(:start_sending, campaign, changeset, mount) do
    template_id = Ash.Changeset.get_argument(changeset, :template_id)
    segment_id = Ash.Changeset.get_argument(changeset, :segment_id)

    with {:ok, template} <- own(mount.template, template_id, campaign.org_id, "This template was not found."),
         :ok <- usable(template),
         {:ok, _segment} <- own(mount.segment, segment_id, campaign.org_id, "This segment was not found.") do
      {:ok, Map.merge(running(campaign), %{template_id: template_id, segment_id: segment_id})}
    end
  end

  # A run that found nobody reads its segment again; any other goes on where it stopped.
  defp attrs(:continue, %{failure_reason: :no_recipients} = campaign, _changeset, _mount),
    do: {:ok, Map.merge(running(campaign), %{audience_after: nil, audience_read_at: nil})}

  defp attrs(:continue, campaign, _changeset, _mount), do: {:ok, running(campaign)}
  defp attrs(:pause, _campaign, _changeset, _mount), do: {:ok, %{status: :paused}}
  defp attrs(:cancel, _campaign, _changeset, _mount), do: {:ok, %{status: :cancelled, failure_reason: nil}}

  defp running(campaign) do
    %{status: :sending, run: campaign.run + 1, started_at: DateTime.truncate(DateTime.utc_now(), :second), failure_reason: nil}
  end

  defp own(resource, id, org_id, sentence) do
    resource
    |> Ash.Query.filter(id == ^id and org_id == ^org_id)
    # authz-scope: one row by id, bounded to the campaign's own organization
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> {:refused, sentence}
      row -> {:ok, row}
    end
  end

  defp usable(%{enabled: false}), do: {:refused, "This template is switched off."}

  defp usable(template) do
    if Enum.any?([template.body_text, template.body_html], &(is_binary(&1) and String.trim(&1) != "")),
      do: :ok,
      else: {:refused, "This template has no text."}
  end

  # `org_id` comes from the locked row: the one an action returns carries the fields the caller selected.
  defp record(campaign, org_id, move, actor) do
    mount = Mount.of(campaign.__struct__)
    actor_id = actor_id(actor)

    with {:ok, _event} <- audit(mount, campaign, org_id, move, actor_id),
         {:ok, _job} <- enqueue(mount, campaign, org_id, move, actor_id),
         do: {:ok, campaign}
  end

  defp audit(mount, campaign, org_id, move, actor_id) do
    Samen.AuditEvent.insert(mount.repo, %{
      event_type: "system",
      subject_id: campaign.id,
      actor_id: actor_id,
      correlation_id: org_id,
      detail: "marketing.campaign.#{move} run=#{campaign.run}"
    })
  end

  defp enqueue(mount, campaign, org_id, move, actor_id) when move in [:start_sending, :continue] do
    %{mount: Mount.name(mount), org_id: org_id, campaign_id: campaign.id, run: campaign.run, step: 0, actor_id: actor_id}
    |> CampaignWorker.new()
    |> Oban.insert()
  end

  defp enqueue(_mount, _campaign, _org_id, _stops, _actor_id), do: {:ok, nil}

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_nobody), do: nil
end
