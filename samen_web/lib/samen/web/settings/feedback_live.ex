defmodule Samen.Web.Settings.FeedbackLive do
  @moduledoc false
  # `<settings>/feedback`: tell the people who run the app what is wrong or missing, and read what was sent (`Samen.Web.Feedback`). The form is a plain
  # POST to `Samen.Web.Settings.FeedbackController`. On the operator plane the page is read-only and the text is masked.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1]
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.{CurrentOrg, Feedback, LoadOnce, Outcome, TenantActor}
  alias Samen.Web.Settings.Reads

  @impl true
  def mount(params, session, socket) do
    socket = socket |> Samen.Web.Live.assign_mount(session) |> Reads.assign_principal(params, session) |> Samen.Web.Replay.Recorder.opt_out()
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)
    {:ok, socket |> assign(notice: nil, surface: nil) |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    user_id = Reads.reresolve_user(socket, params, org_id)
    notice = socket |> Outcome.code(:feedback, org_id, params) |> Feedback.message()
    surface = if is_binary(params["about"]), do: String.slice(params["about"], 0, 200)
    {:noreply, socket |> assign(notice: notice, surface: surface) |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @doc false
  def load(socket, org_id, user_id) do
    socket = assign(socket, org_id: org_id, user_id: user_id, sent: [], failed?: false, on?: Feedback.on?())

    if is_nil(org_id) do
      assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    else
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> if socket.assigns.on?, do: read(socket), else: socket
        {:refused, socket} -> socket
      end
    end
  end

  defp read(socket) do
    case Feedback.list(socket.assigns.samen_mount, socket.assigns.acting_scope) do
      {:ok, sent} -> assign(socket, sent: sent)
      {:error, :unavailable} -> assign(socket, failed?: true)
    end
  end

  @doc false
  def actor_regained(socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)
  @doc false
  def actor_lost(socket), do: assign(socket, notice: nil, sent: [], failed?: false)

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="settings-feedback">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:feedback} />
        </:sidebar>

        <.topbar title={gettext("Feedback")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("Feedback")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
          <% is_nil(@org_id) -> %>
            <.no_org_card mount={@samen_mount} />
          <% @actor_state in [:denied, :unavailable] -> %>
            <.actor_refused state={@actor_state} title={gettext("Feedback")} nothing={gettext("there is nothing to show")} />
          <% not @on? -> %>
            <div class="wrap"><p id="feedback-off" style="color:var(--muted)">{gettext("This app keeps no feedback.")}</p></div>
          <% true -> %>
            <div class="wrap" style="max-width:760px">
              <p :if={@notice} id="feedback-notice" role="status" data-kind={elem(@notice, 0)} style={"color:" <> if(elem(@notice, 0) == :info, do: "#26307a", else: "#B91C1C")}>
                {elem(@notice, 1)}
              </p>
              <.write :if={@can_write} to={Feedback.path(@samen_mount)} org_id={@org_id} user_id={@user_id} mount={@samen_mount} surface={@surface} />

              <h3>{if @can_admin, do: gettext("Sent by your organization"), else: gettext("Sent by you")}</h3>
              <.error_state :if={@failed?} body={gettext("The feedback could not be read right now.")} retry_event="retry_load" />
              <p :if={@sent == [] and not @failed?} id="feedback-empty" style="color:var(--muted)">{gettext("Nothing yet.")}</p>
              <article :for={entry <- @sent} class="feedback" id={"feedback-#{entry.id}"} style="border-top:1px solid var(--line);padding:10px 0">
                <div style="color:var(--muted);font-size:12px">
                  {Samen.Format.datetime(entry.inserted_at)} · {Feedback.kind_label(entry.kind)} · <span class="feedback-status">{Feedback.status_label(entry.status)}</span><span :if={entry.surface}> · {entry.surface}</span>
                </div>
                <div class="feedback-body" style="white-space:pre-wrap">{Samen.UI.Value.show(entry.body)}</div>
              </article>
            </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp write(assigns) do
    ~H"""
    <form id="feedback-form" class="card" method="post" action={@to} style="padding:18px 20px;margin-bottom:16px">
      <p style="margin-top:0;color:var(--muted)">
        {gettext("This goes to the people who run this app. They see what it is about; they read your text only after an owner or admin here lets them.")}
      </p>
      <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@to)} />
      <input type="hidden" name="org" value={@org_id} />
      <input :if={CurrentOrg.param_trust_disarmed?(@mount) and @user_id} type="hidden" name="user" value={@user_id} />
      <div class="field">
        <label for="feedback-kind">{gettext("What is it?")}</label>
        <select id="feedback-kind" name="feedback[kind]" required>
          <option :for={kind <- Feedback.kinds()} value={kind}>{Feedback.kind_label(kind)}</option>
        </select>
      </div>
      <div class="field">
        <label for="feedback-surface">{gettext("Which page or tool? (you may leave it empty)")}</label>
        <input type="text" id="feedback-surface" name="feedback[surface]" maxlength="200" value={@surface} />
      </div>
      <div class="field">
        <label for="feedback-body">{gettext("What happened, or what do you need?")}</label>
        <textarea id="feedback-body" name="feedback[body]" rows="4" maxlength="4000" style="width:100%" required></textarea>
      </div>
      <button type="submit" class="btn primary" id="feedback-submit">{gettext("Send")}</button>
    </form>
    """
  end
end
