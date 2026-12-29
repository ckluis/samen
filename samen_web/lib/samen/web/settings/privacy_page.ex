defmodule Samen.Web.Settings.PrivacyPage do
  @moduledoc false
  # What the three pages under `/settings/privacy` share: who may see them, how they load for the person who acts, and the
  # frame around them. None of them is recorded for a session replay.
  use Phoenix.Component
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1]
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.{CurrentOrg, Mount, TenantActor}
  alias Samen.Web.Operator.Live, as: Render
  alias Samen.Web.Settings.{Privacy, Reads}

  @doc "The common `mount/3`: `blank` is what the page shows before it loads, and again when its person no longer acts."
  def mount(params, session, socket, blank) do
    socket = socket |> Samen.Web.Live.assign_mount(session) |> Reads.assign_principal(params, session) |> Samen.Web.Replay.Recorder.opt_out()
    mount = socket.assigns[:samen_mount]

    socket
    |> assign(notice: nil, org_id: CurrentOrg.resolve(mount, params, session), user_id: Reads.current_user_id(mount, params, session))
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(blank)
  end

  @doc "The common part of `handle_params/3`; `load` reads the page for somebody who may see it."
  def params(params, socket, load) do
    org_id = CurrentOrg.reresolve(socket, params)

    socket
    |> assign(notice: Privacy.message(Samen.Web.Outcome.code(socket, :privacy, org_id, params)), org_id: org_id, user_id: Reads.reresolve_user(socket, params, org_id))
    |> load(load)
  end

  @doc "Resolve who acts and run `load` for an admin, or for the operator plane. Anybody else reads nothing."
  def load(%{assigns: %{org_id: nil}} = socket, _load), do: assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)

  def load(socket, load) do
    case TenantActor.assign_actor(socket, socket.assigns.org_id) do
      {:ok, socket} -> if shown?(socket.assigns), do: load.(socket), else: socket
      {:refused, socket} -> socket
    end
  end

  defp shown?(assigns), do: assigns.can_admin or operator_plane?(assigns.samen_mount)

  @doc "The base path of the pages."
  def path(mount), do: "#{Mount.label(mount, :settings_path, "/settings")}/privacy"

  @doc "`path` with the query `params`, those without a value left out."
  def link_to(path, params) do
    case Enum.reject(params, fn {_k, v} -> is_nil(v) end) do
      [] -> path
      params -> "#{path}?#{URI.encode_query(params)}"
    end
  end

  def name(%{name: value}), do: Render.render_name(value)
  def address(%{address: value}), do: Render.render_email(value)

  @doc "A time as the pages write it."
  def at(%DateTime{} = at), do: Samen.Format.datetime(at, zone_name: true)
  def at(_none), do: ""

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:page, :map, required: true, doc: "the assigns of the page")
  slot(:inner_block, required: true)

  @doc "The frame: sidebar, title, and the refusals; the inner block is drawn for an admin or the operator plane only."
  def frame(assigns) do
    ~H"""
    <div id={@id}>
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@page.samen_mount} org_id={@page.org_id} user_id={@page.user_id} active={:privacy} />
        </:sidebar>

        <.topbar title={@title} crumbs={[CurrentOrg.name(@page.samen_mount, @page.org_id), gettext("Settings"), gettext("Personal data")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@page.samen_mount} org_id={@page.org_id} acting_as={@page.samen_acting_as} />

        <%= cond do %>
        <% is_nil(@page.org_id) -> %>
          <.no_org_card mount={@page.samen_mount} />
        <% @page.actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@page.actor_state} title={gettext("Personal data")} nothing={gettext("there is nothing to show")} />
        <% not shown?(@page) -> %>
          <div class="wrap">
            <div id="privacy-admin-only" class="card" style="padding:16px">
              <h3>{gettext("Personal data")}</h3>
              <p style="color:var(--muted)">{gettext("Exporting and erasing what this organisation holds about a person is up to its owners and admins.")}</p>
            </div>
          </div>
        <% true -> %>
          <div class="wrap">
            <p :if={@page.notice} id="privacy-notice" role="status" style="color:#26307a">{@page.notice}</p>
            <p :if={operator_plane?(@page.samen_mount)} id="privacy-operator-note" style="color:var(--muted)">{Privacy.message(:operator_plane)}</p>
            {render_slot(@inner_block)}
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  attr(:to, :string, required: true)
  attr(:page, :map, required: true)

  @doc "The hidden fields of a form that posts to `to`. `user` names the person of a disarmed dev page only."
  def hidden(assigns) do
    ~H"""
    <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@to)} />
    <input type="hidden" name="org" value={@page.org_id} />
    <input :if={CurrentOrg.param_trust_disarmed?(@page.samen_mount) and @page.user_id} type="hidden" name="user" value={@page.user_id} />
    """
  end
end
