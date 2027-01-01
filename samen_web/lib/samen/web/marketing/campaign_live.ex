defmodule Samen.Web.Marketing.CampaignLive do
  @moduledoc """
  Framework Marketing / Campaign compose + send (`/marketing/campaigns/:id`), ADR-011 §7.2 and ADR-014 §7.

  An admin picks a **template** and a **segment** and starts the campaign. The page sends nothing itself: it calls
  `Samen.Marketing.Campaigns`, which writes the state and a job, and the job sends in the background, also when nobody has the
  page open. The suppression list, the subscription and the consent ledger are read there, for each person when the email is
  about to go.

  While a campaign is being sent the page reads itself again every few seconds: how many emails are queued, sent, refused and
  failed, for which reasons, and whether the run is stuck. An admin can pause it, continue it, or cancel it for good.

  ## PII / plane posture

  The recipient list resolves `Subscriber.email` through `Samen.Api.PiiResolution`: TENANT plane shows the org's own subscriber
  emails in the CLEAR; OPERATOR / impersonation plane shows `••••`. The counts carry no person. An operator sees them and has no
  control: a tenant's outreach is the tenant's.

  ## MASKING INVARIANT

  This LiveView never calls `Samen.Vault.reveal/3`, never unwraps a `%Masked{}`, and has no
  "show plaintext" branch. A `%Masked{}` recipient email renders `••••` verbatim.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Marketing.Live, only: [assign_mount: 2, marketing_sidebar: 1, marketing_path: 1, marketing_plane_note: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Marketing.Campaigns
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Marketing.Reads
  alias Samen.Web.Reads.Guard

  # While a campaign is being sent, the open page reads itself again after this many milliseconds.
  @refresh_ms 3_000

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    campaign_id = Map.get(params, "id")

    {:ok,
     socket |> assign(org_id: org_id, campaign_id: campaign_id, notice: nil, return_to: nil) |> LoadOnce.mounted(session, {org_id, campaign_id}, &load(&1, org_id, campaign_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    campaign_id = Map.get(params, "id") || socket.assigns.campaign_id
    {:noreply, socket |> assign(org_id: org_id, campaign_id: campaign_id, return_to: return_path(uri)) |> LoadOnce.params({org_id, campaign_id}, &load(&1, org_id, campaign_id))}
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.campaign_id)}

  # The four moves are an admin's. The kernel says so too (they are the campaign's own actions); the page says it first, by name.
  def handle_event(event, params, socket) when event in ~w(send_campaign pause_campaign continue_campaign cancel_campaign) do
    cond do
      not TenantActor.admin?(socket) -> {:noreply, assign(socket, notice: gettext("Only an admin can send a campaign."))}
      is_nil(socket.assigns.campaign) -> {:noreply, socket}
      true -> {:noreply, move(event, params, socket)}
    end
  end

  defp move(event, params, socket) do
    %{samen_mount: mount, org_id: org_id, campaign: campaign, acting_scope: acting} = socket.assigns
    opts = [scope: TenantActor.write_scope(mount, org_id, acting)]

    result =
      Guard.write(:marketing_campaign_move, opts[:scope], fn ->
        case event do
          "send_campaign" -> start(campaign, params["send"] || %{}, opts)
          "pause_campaign" -> Campaigns.pause(campaign, opts)
          "continue_campaign" -> Campaigns.continue(campaign, opts)
          "cancel_campaign" -> Campaigns.cancel(campaign, opts)
        end
      end)

    socket |> assign(notice: said(event, result)) |> load(org_id, campaign.id)
  end

  defp start(campaign, params, opts) do
    case {nz(params["template_id"]), nz(params["segment_id"])} do
      {template_id, segment_id} when is_nil(template_id) or is_nil(segment_id) ->
        {:error, {:refused, gettext("Choose a template and a segment before sending.")}}

      {template_id, segment_id} ->
        Campaigns.start(campaign, template_id, segment_id, opts)
    end
  end

  defp said("send_campaign", {:ok, _campaign}), do: gettext("The campaign is being sent. You can leave this page.")
  defp said("pause_campaign", {:ok, _campaign}), do: gettext("The campaign is paused. An email the mail provider already had may still arrive.")
  defp said("continue_campaign", {:ok, _campaign}), do: gettext("The campaign goes on with the emails that are still queued.")
  defp said("cancel_campaign", {:ok, _campaign}), do: gettext("The campaign is cancelled. No further email is sent.")
  defp said(_event, {:error, {:refused, sentence}}), do: sentence
  defp said(_event, {:error, kind}) when kind in [:forbidden, :unavailable], do: Guard.write_copy(kind, gettext("change this campaign"))
  # Never the error itself: it can carry the values of the write.
  defp said(_event, {:error, _error}), do: gettext("This campaign could not be changed. Load the page again and check its state.")

  # A message of the page's own timer. It loads like a navigation does, so who acts is asked again too.
  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.campaign_id)}
  def handle_info(_message, socket), do: {:noreply, socket}

  # One timer at a time, on the open page only (the first, dead render has nobody to send a message to).
  defp schedule_refresh(socket) do
    if ref = socket.assigns[:refresh_timer], do: Process.cancel_timer(ref)
    sending? = match?(%{status: :sending}, socket.assigns.campaign)
    assign(socket, refresh_timer: if(sending? and connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)))
  end

  @doc false
  def load(socket, nil, _campaign_id) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      campaign_id: nil,
      campaign: nil,
      load_error: nil,
      section_errors: [],
      templates: [],
      segments: [],
      audience: [],
      audience_size: 0,
      progress: nil,
      event_counts: %{},
      notice: Map.get(socket.assigns, :notice)
    )
    |> assign(acting_scope: nil, actor_state: :ok, can_admin: false)
    |> schedule_refresh()
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be sent, and the page is re-resolved on every `handle_params`.
  def load(socket, org_id, campaign_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, campaign_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id, campaign_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: org_id, campaign_id: campaign_id}} = socket), do: load(socket, org_id, campaign_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so the campaign, its audience and its counts are not kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: org_id, campaign_id: campaign_id}} = socket), do: load_refused(socket, org_id, campaign_id)

  defp load_refused(socket, org_id, campaign_id) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      campaign_id: campaign_id,
      campaign: nil,
      load_error: nil,
      section_errors: [],
      templates: [],
      segments: [],
      audience: [],
      audience_size: 0,
      progress: nil,
      event_counts: %{},
      notice: nil
    )
    |> schedule_refresh()
  end

  defp load_for(socket, org_id, campaign_id, scope) do
    mount = socket.assigns.samen_mount

    # A FAILED campaign read is the error state (retry), never "Campaign not found."; each
    # secondary read fails on its own (`section_errors`) and blanks only its own pane.
    {campaign, load_error} =
      if campaign_id do
        case Reads.get_campaign_result(mount, scope, campaign_id) do
          {:ok, c} -> {c, nil}
          {:error, :not_found} -> {nil, nil}
          {:error, :unavailable} -> {nil, Guard.message()}
        end
      else
        {nil, nil}
      end

    segments_result = Reads.segments_result(mount, scope)
    templates_result = Reads.templates_result(mount, scope)
    segments = Guard.value(segments_result, [])

    {audience_result, size_result} =
      case segments do
        [first | _] -> {Reads.segment_audience_result(mount, scope, first), Reads.segment_size_result(mount, scope, first)}
        [] -> {{:ok, []}, {:ok, 0}}
      end

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      campaign_id: campaign_id,
      campaign: campaign,
      load_error: load_error,
      templates: Guard.value(templates_result, []),
      segments: segments,
      audience: Guard.value(audience_result, []),
      audience_size: Guard.value(size_result, 0),
      progress: nil,
      event_counts: %{},
      notice: Map.get(socket.assigns, :notice)
    )
    |> assign(
      section_errors:
        for(
          {key, result} <- [templates: templates_result, segments: segments_result, audience: if(Guard.unavailable?(size_result), do: size_result, else: audience_result)],
          Guard.unavailable?(result),
          do: key
        )
    )
    |> then(fn socket ->
      if campaign, do: assign_delivery(socket, mount, scope, campaign), else: socket
    end)
    |> schedule_refresh()
  end

  # The counts of the emails and of the provider's events read on their own; a failure is an error of that pane, not "No emails yet."
  defp assign_delivery(socket, mount, scope, campaign) do
    progress = Reads.campaign_progress_result(scope, campaign)
    counts = Reads.event_counts_result(mount, scope, campaign.id)
    failed = if Guard.unavailable?(progress) or Guard.unavailable?(counts), do: [:delivery], else: []

    assign(socket,
      progress: Guard.value(progress, nil),
      event_counts: Guard.value(counts, %{}),
      section_errors: socket.assigns.section_errors ++ failed
    )
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mkt-campaign">
      <.app_shell>
        <:sidebar>
          <.marketing_sidebar mount={@samen_mount} org_id={@org_id} active={:marketing_campaigns} return_to={@return_to} />
        </:sidebar>

        <.topbar title={campaign_title(@campaign)} crumbs={crumbs(@samen_mount, @org_id, campaign_title(@campaign))}>
          <:actions>
            <a href={campaigns_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">{gettext("Back to campaigns")}</a>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Campaign")} nothing={gettext("there is no campaign to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Marketing org: %{org_id}", org_id: @org_id)}</span>

          <%= if @campaign == nil do %>
            <div :if={@load_error} class="wrap">
              <.error_state class="campaign-error" body={@load_error} retry_event="retry_load" />
            </div>
            <div :if={is_nil(@load_error)} class="wrap">
              <div class="card" style="padding:22px 20px;color:var(--muted)">{gettext("Campaign not found.")}</div>
            </div>
          <% else %>
            <div class="wrap" style="margin-bottom:0">
              <div class="card" id="campaign-header" style="padding:18px 20px">
                <div style="display:flex;align-items:center;gap:12px;flex-wrap:wrap">
                  <h1 style="font-weight:600;font-size:18px;color:#2a2b35;margin:0">{@campaign.name}</h1>
                  <.pill variant={status_variant(@campaign.status)}>{Samen.UI.Names.name(@campaign.status)}</.pill>
                </div>
                <div :if={@campaign.description} style="font-size:12px;color:var(--muted);margin-top:4px">{@campaign.description}</div>
                <div style="font-size:11px;color:var(--muted);margin-top:6px">{gettext("· suppression and consent are read for each email when it is about to go · %{plane_note}", plane_note: marketing_plane_note(@samen_mount))}</div>
              </div>
            </div>

            <div :if={OperatorFields.fields(Mount.resource(@samen_mount, Campaign)) != []} class="wrap" style="margin-bottom:0;padding-top:8px">
              <div class="card" style="padding:0 20px 18px">
                <OperatorFields.more_fields resource={Mount.resource(@samen_mount, Campaign)} record={@campaign} />
              </div>
            </div>

            <div :if={@campaign.status == :failed} class="wrap" id="campaign-failure" style="margin-bottom:0;padding-top:8px">
              <div class="card" style="padding:12px 16px;font-size:13px;color:#2a2b35">{failure_text(@campaign.failure_reason)}</div>
            </div>

            <%= if composer?(@samen_mount) and @can_admin and @campaign.status in [:draft, :scheduled] do %>
              <div class="wrap" id="compose-pane" style="margin-bottom:0;padding-top:8px">
                <.error_state :if={:templates in @section_errors or :segments in @section_errors} class="compose-error" body={Guard.message()} retry_event="retry_load" />
                <div class="card" style="padding:18px 20px">
                  <div class="gtitle" style="margin-bottom:12px"><h3>{gettext("Compose & send")}</h3></div>
                  <form id="send-campaign-form" phx-submit="send_campaign" style="display:flex;flex-direction:column;gap:10px">
                    <label style="font-size:12px;color:var(--muted)">{gettext("Template")}
                      <select name="send[template_id]" style="display:block;margin-top:4px;padding:7px 10px;border:1px solid var(--border);border-radius:6px;font-size:13px;min-width:280px">
                        <option value="">{gettext("— select a template —")}</option>
                        <option :for={t <- @templates} value={t.id}>{t.name} — {t.subject_line}</option>
                      </select>
                    </label>
                    <label style="font-size:12px;color:var(--muted)">{gettext("Segment (audience)")}
                      <select name="send[segment_id]" style="display:block;margin-top:4px;padding:7px 10px;border:1px solid var(--border);border-radius:6px;font-size:13px;min-width:280px">
                        <option value="">{gettext("— select a segment —")}</option>
                        <option :for={s <- @segments} value={s.id}>{gettext("%{name} (%{audience} subscribers)", name: s.name, audience: s.__audience__)}</option>
                      </select>
                    </label>
                    <.list_cut shown={@templates} />
                    <.list_cut shown={@segments} />
                    <div>
                      <.button variant="primary" type="submit" phx-disable-with={gettext("Starting…")}>{gettext("Send to segment")}</.button>
                    </div>
                  </form>
                </div>
              </div>
            <% end %>

            <div :if={@notice} class="wrap" style="margin-bottom:0;padding-top:8px">
              <div class="card send-notice" style="padding:12px 16px;font-size:13px;color:#2a2b35">{@notice}</div>
            </div>

            <div class="wrap" id="progress-pane" style="margin-bottom:0;padding-top:8px">
              <div class="gtitle"><h3>{gettext("Emails")}</h3></div>
              <.error_state :if={:delivery in @section_errors} class="delivery-error" body={Guard.message()} retry_event="retry_load" />
              <div :if={@progress && :delivery not in @section_errors} class="card" style="padding:14px 16px">
                <%= if total(@progress) == 0 do %>
                  <span style="color:var(--muted);font-size:13px">{empty_text(@campaign.status)}</span>
                <% else %>
                  <div style="display:flex;gap:8px;flex-wrap:wrap" id="campaign-counts">
                    <.pill variant="info">{gettext("queued %{queued}", queued: @progress.queued)}</.pill>
                    <.pill :if={@progress.sending > 0} variant="warn">{gettext("at the mail provider %{sending}", sending: @progress.sending)}</.pill>
                    <.pill variant="ok">{gettext("sent %{sent}", sent: @progress.sent)}</.pill>
                    <.pill variant="mut">{gettext("refused %{refused}", refused: @progress.refused)}</.pill>
                    <.pill variant={if @progress.failed > 0, do: "bad", else: "mut"}>{gettext("failed %{failed}", failed: @progress.failed)}</.pill>
                  </div>
                  <ul :if={@progress.reasons != %{}} id="campaign-reasons" style="margin:10px 0 0;padding-left:18px;font-size:12px;color:var(--muted)">
                    <li :for={{reason, count} <- Enum.sort(@progress.reasons)}>{count} {reason_text(reason)}</li>
                  </ul>
                <% end %>
                <div :if={@campaign.status == :sending and is_nil(@campaign.audience_read_at) and is_nil(@progress.stuck)} style="font-size:12px;color:var(--muted);margin-top:8px">{gettext("The segment is still being read, so the numbers grow.")}</div>
                <div :if={@progress.stuck} id="campaign-stuck" style="font-size:13px;color:#2a2b35;margin-top:10px">{stuck_text(@progress)}</div>
                <div :if={@progress.waiting_until} id="campaign-waiting" style="font-size:12px;color:var(--muted);margin-top:8px">{gettext("The next email goes after %{waiting_until}. The mail provider asked to wait, or an attempt failed and is repeated.", waiting_until: time(@progress.waiting_until))}</div>
                <div :if={composer?(@samen_mount) and @can_admin and moves(@campaign, @progress) != []} id="campaign-controls" style="display:flex;gap:8px;margin-top:12px">
                  <.button :if={:pause in moves(@campaign, @progress)} phx-click="pause_campaign">{gettext("Pause")}</.button>
                  <.button :if={:continue in moves(@campaign, @progress)} variant="primary" phx-click="continue_campaign">{gettext("Continue")}</.button>
                  <.button phx-click="cancel_campaign" confirm={gettext("Cancel this campaign for good? The emails that are still queued are not sent.")}>{gettext("Cancel campaign")}</.button>
                </div>
              </div>
            </div>

            <div class="wrap" id="audience-pane" style="margin-bottom:0;padding-top:8px">
              <div class="gtitle"><h3>{gettext("Recipients (first segment)")}</h3><span class="n">{@audience_size}</span>
                <span class="lane">{gettext("· email via PiiResolution · %{plane_note}", plane_note: marketing_plane_note(@samen_mount))}</span>
              </div>
              <%= if :audience in @section_errors or :segments in @section_errors do %>
                <.error_state class="audience-error" body={Guard.message()} retry_event="retry_load" />
              <% else %>
              <%= if @audience == [] do %>
                <.empty_state
                  class="recipients-empty"
                  icon="◔"
                  title={gettext("No subscribers in the first segment yet.")}
                  body={gettext("Add subscribers to the campaign's segment and they appear here as recipients.")}
                />
              <% else %>
                <p :if={@audience_size > length(@audience)} class="list-cut" style="font-size:12px;color:var(--muted)">{gettext("The %{count} newest of %{audience_size} are listed.", count: length(@audience), audience_size: @audience_size)}</p>
                <.data_table>
                  <:head>
                    <th style="width:50%">{gettext("Email")}</th>
                    <th style="width:25%">{gettext("Status")}</th>
                    <th style="width:25%">{gettext("Source")}</th>
                  </:head>
                  <tr :for={s <- @audience} class="recipient-row" id={"recipient-#{s.id}"}>
                    <td class="recipient-email" style="font-size:12px;color:var(--muted)">{s.email}</td>
                    <td><.pill variant={sub_status_variant(s.status)}>{Samen.UI.Names.name(s.status)}</.pill></td>
                    <td style="font-size:12px;color:var(--muted)">{Samen.UI.Names.name(s.source) || "—"}</td>
                  </tr>
                </.data_table>
              <% end %>
              <% end %>
            </div>

            <div class="wrap" id="events-pane" style="padding-top:8px">
              <div class="gtitle"><h3>{gettext("Delivery events")}</h3></div>
              <div :if={:delivery not in @section_errors} class="card" style="padding:14px 16px;display:flex;gap:8px;flex-wrap:wrap">
                <span :if={@event_counts == %{}} style="color:var(--muted);font-size:13px">{gettext("No events yet.")}</span>
                <.pill :for={{type, count} <- @event_counts} variant={event_variant(type)}>{type} {count}</.pill>
              </div>
            </div>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # The send controls are tenant-plane only (an operator does not dispatch a tenant's outreach).
  defp composer?(%Mount{plane: %{kind: :operator}}), do: false
  defp composer?(_), do: true

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Marketing"), gettext("Campaigns"), leaf]

  defp campaigns_path(mount, org_id), do: "#{marketing_path(mount)}/campaigns?org=#{org_id}"

  defp campaign_title(nil), do: gettext("Campaign")
  defp campaign_title(%{name: name}) when is_binary(name), do: name
  defp campaign_title(_), do: gettext("Campaign")

  # Which moves the page offers. A run that is stuck can be started again; one that is at work cannot need it.
  defp moves(%{status: :sending}, %{stuck: nil}), do: [:pause, :cancel]
  defp moves(%{status: :sending}, _stuck), do: [:pause, :continue, :cancel]
  defp moves(%{status: status}, %{continuable: true}) when status in [:paused, :failed], do: [:continue, :cancel]
  defp moves(%{status: status}, _progress) when status in [:paused, :failed], do: [:cancel]
  defp moves(_campaign, _progress), do: []

  defp total(progress), do: progress.queued + progress.sending + progress.sent + progress.refused + progress.failed

  defp empty_text(:sending), do: gettext("The campaign has started. No email is queued yet.")
  defp empty_text(_status), do: gettext("No emails yet.")

  defp stuck_text(%{stuck: :no_job}), do: gettext("This run is stuck: the campaign is being sent, but no job is left that would do it. Continue it to go on.")

  defp stuck_text(%{stuck: :no_progress, moved_at: at}),
    do: gettext("This run is stuck: nothing has moved since %{at}. Continue it to go on; nobody gets a second email.", at: time(at))

  @doc false
  # One sentence for each reason of `Samen.Marketing.Campaigns.failure_reasons/0`.
  def failure_text(:mail_not_configured), do: gettext("The campaign stopped: no mail provider is set up, so nothing more was sent. Continue it when there is one.")
  def failure_text(:template_missing), do: gettext("The campaign stopped: its template is gone. Restore the template from the archive, then continue.")

  def failure_text(:template_disabled),
    do: gettext("The campaign stopped: its template is switched off. Switch the template on again, then continue.")

  def failure_text(:provider_without_headers),
    do: gettext("The campaign stopped: the mail provider of this app cannot add an unsubscribe button to an email. Continue it when that is changed.")

  def failure_text(:unsubscribe_not_set_up),
    do: gettext("The campaign stopped: the page to unsubscribe is not set up in this app, and no email goes without its link. Continue it when it is.")

  def failure_text(:sender_not_verified),
    do: gettext("The campaign stopped: the sender's address in its template is not verified for your organization. Change it or have it verified, then continue.")

  def failure_text(:sender_invalid),
    do: gettext("The campaign stopped: the sender in its template is not a valid name and address. Correct it, then continue.")

  def failure_text(:segment_missing), do: gettext("The campaign stopped: its segment is gone. Restore the segment from the archive, then continue.")
  def failure_text(:no_recipients), do: gettext("The campaign stopped: nobody is in its segment. Continue it when the segment has subscribers.")
  def failure_text(:nobody_reached), do: gettext("The campaign ended and no email was sent. The reasons are below.")
  def failure_text(:provider_failing), do: gettext("The campaign stopped: the mail provider failed ten times in a row. Continue it when the provider works again.")
  def failure_text(:address_unreadable), do: gettext("The campaign stopped: the addresses could not be read ten times in a row. Continue it when they can.")
  def failure_text(:gave_up), do: gettext("The campaign stopped after its last attempt. The app's log has the cause.")
  def failure_text(_reason), do: gettext("The campaign stopped.")

  @doc false
  # What stands after the number, for each reason of `Samen.Marketing.Campaigns.send_reasons/0`.
  def reason_text(:suppression_list), do: gettext("on the suppression list")
  def reason_text(:unsubscribed), do: gettext("unsubscribed")
  def reason_text(:bounced), do: gettext("bounced before")
  def reason_text(:complained), do: gettext("complained before")
  def reason_text(:consent_withdrawn), do: gettext("withdrew their consent")
  def reason_text(:no_address), do: gettext("without an address")
  def reason_text(:gave_up), do: gettext("not sent after the last attempt")
  def reason_text(:template_missing), do: gettext("without their template")
  def reason_text(:template_disabled), do: gettext("with a template that is switched off")
  def reason_text(:provider_without_headers), do: gettext("not sent: the mail provider cannot add an unsubscribe button")
  def reason_text(:unsubscribe_not_set_up), do: gettext("not sent: the page to unsubscribe is not set up")
  def reason_text(:sender_not_verified), do: gettext("not sent: the sender's address is not verified")
  def reason_text(:sender_invalid), do: gettext("not sent: the sender is not a valid name and address")
  def reason_text(:subscriber_removed), do: gettext("removed from the subscribers")
  def reason_text(:provider_error), do: gettext("refused by the mail provider or without an answer from it; not repeated")
  def reason_text(:address_unreadable), do: gettext("with an address that could not be read")
  def reason_text(:suite_off), do: gettext("not sent: Marketing was switched off")
  def reason_text(:interrupted), do: gettext("interrupted at the mail provider, so nobody knows whether they arrived; not repeated")
  def reason_text(_reason), do: gettext("for another reason")

  defp time(%DateTime{} = at), do: Samen.Format.datetime(at, zone_name: true)

  defp status_variant(:draft), do: "mut"
  defp status_variant(:scheduled), do: "info"
  defp status_variant(:sending), do: "warn"
  defp status_variant(:sent), do: "ok"
  defp status_variant(:paused), do: "warn"
  defp status_variant(:failed), do: "bad"
  defp status_variant(:cancelled), do: "bad"
  defp status_variant(_), do: "mut"

  defp sub_status_variant(:active), do: "ok"
  defp sub_status_variant(:unsubscribed), do: "bad"
  defp sub_status_variant(:bounced), do: "warn"
  defp sub_status_variant(:complained), do: "bad"
  defp sub_status_variant(_), do: "mut"

  defp event_variant(:delivered), do: "ok"
  defp event_variant(:opened), do: "info"
  defp event_variant(:clicked), do: "info"
  defp event_variant(:bounced), do: "bad"
  defp event_variant(:unsubscribed), do: "warn"
  defp event_variant(:complained), do: "bad"
  defp event_variant(_), do: "mut"

  defp nz(nil), do: nil
  defp nz(""), do: nil
  defp nz(s) when is_binary(s), do: s
end
