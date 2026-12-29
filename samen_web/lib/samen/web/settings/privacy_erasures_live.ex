defmodule Samen.Web.Settings.PrivacyErasuresLive do
  @moduledoc false
  # The erasures an organisation asked for, and how far each is: `<settings>/privacy/erasures`, mounted by
  # `samen_settings_routes`. The state comes from the audit chain, the job and the key store each time the page is read
  # (`Samen.Erasure.Requests.states/2`). "Complete" is said only when no backup can hold the key any more.
  use Phoenix.LiveView, log: false
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.PrivacyPage, except: [mount: 4, params: 3, load: 2]

  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.{Privacy, PrivacyPage}

  @blank [rows: [], next: nil, failed: false]

  @impl true
  def mount(params, session, socket), do: {:ok, PrivacyPage.mount(params, session, socket, [cursor: nil] ++ @blank)}

  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, PrivacyPage.params(params, assign(socket, [cursor: params["before"]] ++ @blank), &erasures/1)}

  defp erasures(socket) do
    case Privacy.erasures_result(socket.assigns.samen_mount, socket.assigns.acting_scope, socket.assigns.cursor) do
      {:ok, page} -> assign(socket, rows: page.rows, next: page.next, failed: false)
      {:error, _} -> assign(socket, failed: true)
    end
  end

  @doc false
  def actor_regained(socket), do: PrivacyPage.load(assign(socket, @blank), &erasures/1)
  @doc false
  def actor_lost(socket), do: assign(socket, [notice: nil] ++ @blank)

  @impl true
  def handle_event("retry_load", _params, socket), do: {:noreply, actor_regained(socket)}
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :path, path(assigns.samen_mount))

    ~H"""
    <.frame id="settings-privacy-erasures" title={gettext("Erasures")} page={assigns}>
      <p><a href={link_to(@path, org: @org_id)} id="privacy-back">{gettext("All records")}</a></p>
      <p style="color:var(--muted)">
        {gettext("The erasures asked for on these pages. Those the app makes by itself when a retention period ends are on the audit trail.")}
      </p>
      <table id="privacy-erasures" class="tbl">
        <thead>
          <tr>
            <th scope="col">{gettext("Record")}</th>
            <th scope="col">{gettext("Asked for")}</th>
            <th scope="col">{gettext("By")}</th>
            <th scope="col">{gettext("State")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows} id={"erasure-#{row.seq}"}>
            <td><a href={link_to(@path <> "/" <> row.subject_id, org: @org_id)}>{row.subject_id}</a></td>
            <td>{at(row.requested_at)}</td>
            <td>{if row.who, do: name(%{name: row.who}), else: "—"}</td>
            <td><strong>{elem(Privacy.state_words(row), 0)}</strong><br />{elem(Privacy.state_words(row), 1)}</td>
          </tr>
          <tr :if={@failed} id="privacy-unavailable">
            <td colspan="4"><.error_state body={Guard.message()} retry_event="retry_load" /></td>
          </tr>
          <tr :if={@rows == [] and not @failed}>
            <td colspan="4" id="privacy-empty" style="color:var(--muted)">{gettext("No erasure was asked for.")}</td>
          </tr>
        </tbody>
      </table>
      <p :if={@next} style="margin-top:12px"><a href={link_to(@path <> "/erasures", org: @org_id, before: @next)} class="btn" id="privacy-next">{gettext("Older")}</a></p>
    </.frame>
    """
  end
end
