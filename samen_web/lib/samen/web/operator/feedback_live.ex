defmodule Samen.Web.Operator.FeedbackLive do
  @moduledoc false
  # `/operator/feedback`: what the organizations say about the app (`Samen.Web.Feedback`), newest first, by status. The text is another organization's
  # personal data, so it is masked here unless a grant opens it. The status is set by a plain form to `Samen.Web.Operator.FeedbackController`.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Operator.Live

  alias Samen.Web.{Feedback, LoadOnce, Outcome}
  alias Samen.Web.Operator.{Accounts, Authz}

  @impl true
  def mount(params, session, socket) do
    socket = socket |> assign_mount(session) |> Samen.Web.Replay.Recorder.opt_out()
    notice = socket |> Outcome.code(:operator_feedback, nil, params) |> Feedback.message()
    socket = assign(socket, notice: notice, operator_id: Accounts.operator_id(socket.assigns.samen_mount, session))
    {:ok, LoadOnce.mounted(socket, session, status(params), &load(&1, status(params)))}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, LoadOnce.params(socket, status(params), &load(&1, status(params)))}

  # without a choice the page shows what nobody has looked at yet
  defp status(%{"show" => show}) when show in ["seen", "done", "all"], do: show
  defp status(_params), do: "new"

  @doc false
  def load(socket, status) do
    socket = assign(socket, show: status, on?: Feedback.on?(), rows: [], failed?: false, writes?: Authz.write_role?(socket.assigns[:samen_operator_role]))

    with true <- socket.assigns.on?,
         {:ok, rows} <- Feedback.all(socket.assigns.samen_mount, socket.assigns.operator_id, if(status != "all", do: status)) do
      assign(socket, rows: rows)
    else
      false -> socket
      {:error, :unavailable} -> assign(socket, failed?: true)
    end
  end

  defp masked?(%Samen.Masked{}), do: true
  defp masked?(_text), do: false

  defp account_path(mount, org_id), do: "#{Samen.Web.Mount.label(mount, :operator_path, "/operator")}/accounts/#{org_id}"

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.show)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="operator-feedback">
      <.app_shell>
        <:sidebar>
          <.operator_sidebar mount={@samen_mount} active={:feedback} />
        </:sidebar>

        <.topbar title={gettext("Feedback")} crumbs={[gettext("Feedback")]}><:actions></:actions></.topbar>

        <div class="wrap" style="max-width:860px">
          <p :if={@notice} id="operator-feedback-notice" role="status" style={"color:" <> if(elem(@notice, 0) == :info, do: "#26307a", else: "#B91C1C")}>{elem(@notice, 1)}</p>
          <%= cond do %>
            <% not @on? -> %>
              <p id="operator-feedback-off" style="color:var(--muted)">{gettext("This app keeps no feedback.")}</p>
            <% @failed? -> %>
              <.error_state body={gettext("The feedback could not be read right now.")} retry_event="retry_load" />
            <% true -> %>
              <p style="color:var(--muted)">{gettext("The newest 100. The text belongs to the organization that wrote it, so it is masked until that organization lets you read it.")}</p>
              <nav id="operator-feedback-filter" aria-label={gettext("Status")} style="display:flex;gap:12px;margin-bottom:12px">
                <a :for={status <- Feedback.statuses()} href={"#{Feedback.operator_path(@samen_mount)}?show=#{status}"} aria-current={if @show == status, do: "page"}>{Feedback.status_label(status)}</a>
                <a href={"#{Feedback.operator_path(@samen_mount)}?show=all"} aria-current={if @show == "all", do: "page"}>{gettext("All")}</a>
              </nav>
              <p :if={@rows == []} id="operator-feedback-empty" style="color:var(--muted)">{gettext("Nothing here.")}</p>
              <article :for={row <- @rows} class="feedback card" id={"feedback-#{row.feedback.id}"} style="padding:12px 16px;margin-bottom:12px">
                <strong>{row.organization || gettext("An organization without a name")}</strong>
                <div style="color:var(--muted);font-size:12px">
                  {Samen.Format.datetime(row.feedback.inserted_at)} · {Feedback.kind_label(row.feedback.kind)} · {Feedback.source_label(row.feedback.source)}<span :if={row.feedback.surface}> · {row.feedback.surface}</span>
                </div>
                <div class="feedback-body" style="white-space:pre-wrap;margin:6px 0">{Samen.UI.Value.show(row.feedback.body)}</div>
                <span class="feedback-status">{Feedback.status_label(row.feedback.status)}</span>
                <form :for={status <- Feedback.statuses()} :if={@writes? and status != to_string(row.feedback.status)} id={"feedback-#{status}-#{row.feedback.id}"} method="post" action={"#{Feedback.operator_path(@samen_mount)}/#{row.feedback.id}"} style="display:inline">
                  <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for("#{Feedback.operator_path(@samen_mount)}/#{row.feedback.id}")} />
                  <input type="hidden" name="status" value={status} />
                  <input type="hidden" name="show" value={@show} />
                  <button type="submit" class="btn">{gettext("Set to: %{status}", status: Feedback.status_label(status))}</button>
                </form>
                <form :if={@writes? and masked?(row.feedback.body)} id={"feedback-ask-#{row.feedback.id}"} method="post" action={"#{Feedback.operator_path(@samen_mount)}/#{row.feedback.id}/ask"} style="margin-top:8px">
                  <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for("#{Feedback.operator_path(@samen_mount)}/#{row.feedback.id}/ask")} />
                  <input type="hidden" name="show" value={@show} />
                  <label for={"feedback-reason-#{row.feedback.id}"}>{gettext("Why you want to read it")}</label>
                  <input type="text" id={"feedback-reason-#{row.feedback.id}"} name="reason" maxlength="200" required />
                  <button type="submit" class="btn">{gettext("Ask the organization")}</button>
                  <a href={account_path(@samen_mount, row.feedback.org_id)}>{gettext("Account")}</a>
                </form>
              </article>
          <% end %>
        </div>
      </.app_shell>
    </div>
    """
  end
end
