defmodule Samen.Web.Settings.MembersLive do
  @moduledoc false
  # The framework MEMBERS settings surface: `Samen.UI`-composed, mounted by `samen_settings_routes` at
  # `/settings/members`.
  #
  # An owner or an admin sees everyone in the organisation with their role, changes a role and removes a person; a member
  # or a viewer sees that the page is an admin's. The page itself writes nothing: every change is a plain
  # `<form method="post">` to `Samen.Web.Settings.MembersController`, the same with and without JavaScript. A removal is
  # confirmed on the page first (`?confirm=<membership id>`, a link).
  #
  # The controls shown follow the rule the server applies again on every POST (`Samen.Scope.Role.may_manage?/2`): only a
  # person below one's own role, only a role below one's own. On the operator plane the page is read-only and names and
  # addresses are masked.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.Live, only: [settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1]

  alias Samen.Identity.Members, as: Core
  alias Samen.Scope.Role
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Operator.Live, as: Render
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Members
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)

    user_id = Reads.current_user_id(mount, params, session)
    {:ok, socket |> assign(notice: nil, cursor: nil, confirm_id: nil) |> LoadOnce.mounted(session, {org_id, user_id, nil, nil}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    user_id = Reads.reresolve_user(socket, params, org_id)

    {:noreply,
     socket
     |> assign(notice: Members.message(Samen.Web.Outcome.code(socket, :members, org_id, params)), cursor: params["after"], confirm_id: params["confirm"])
     |> LoadOnce.params({org_id, user_id, params["after"], params["confirm"]}, &load(&1, org_id, user_id))}
  end

  @doc false
  def load(socket, org_id, user_id) do
    socket = socket |> assign(org_id: org_id, user_id: user_id) |> assign(blank())

    if is_nil(org_id) do
      assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    else
      # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`). A denial or a failed lookup is
      # a STATE of the page: nobody is listed.
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> load_people(socket)
        {:refused, socket} -> socket
      end
    end
  end

  defp blank, do: [people: [], next: nil, confirm: nil, open_invitations: nil, people_failed: false]

  # The list is an admin's; the operator plane reads it masked. Anybody else is told so and nothing is read for them.
  defp load_people(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket) do
    if shown?(mount, socket.assigns.can_admin) do
      case Members.page_result(mount, scope, socket.assigns[:cursor]) do
        {:ok, page} -> socket |> assign(people: page.rows, next: page.next) |> load_confirm(mount, scope) |> load_invitations(mount, scope)
        {:error, _} -> assign(socket, people_failed: true)
      end
    else
      socket
    end
  end

  defp load_confirm(%{assigns: %{confirm_id: id, can_admin: true}} = socket, mount, scope) when is_binary(id) do
    case Members.get_result(mount, scope, id) do
      {:ok, row} -> if manageable?(true, scope.actor.role, row.membership), do: assign(socket, confirm: row), else: socket
      {:error, _} -> socket
    end
  end

  defp load_confirm(socket, _mount, _scope), do: socket

  defp load_invitations(socket, mount, scope) do
    case Members.open_invitations(mount, scope) do
      {:ok, n} -> assign(socket, open_invitations: n)
      # the link below stands without its number
      {:error, _} -> socket
    end
  end

  defp shown?(mount, can_admin), do: can_admin or operator_plane?(mount)

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: assign(socket, [notice: nil] ++ blank())

  @impl true
  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :path, "#{Mount.label(assigns.samen_mount, :settings_path, "/settings")}/members")

    ~H"""
    <div id="settings-members">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:members} />
        </:sidebar>

        <.topbar title={gettext("Members")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("Members")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% is_nil(@org_id) -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Members")} nothing={gettext("there is nobody to show")} />
        <% not shown?(@samen_mount, @can_admin) -> %>
          <div class="wrap">
            <div id="members-admin-only" class="card" style="padding:16px">
              <h3>{gettext("Members")}</h3>
              <p style="color:var(--muted)">{gettext("The people of this organisation are managed by its owners and admins. Ask one of them to change a role.")}</p>
            </div>
          </div>
        <% true -> %>
          <div class="wrap">
            <div id="members-panel">
              <p :if={@notice} id="members-notice" role="status" style="color:#26307a">{@notice}</p>

              <p :if={operator_plane?(@samen_mount)} id="members-operator-note" style="color:var(--muted)">
                {Members.message(:operator_plane)}
              </p>

              <.confirm_card :if={@confirm} row={@confirm} path={@path} org_id={@org_id} user_id={@user_id} mount={@samen_mount} />

              <p id="members-invitations" style="margin-bottom:12px">
                <a href={link_to(String.replace_suffix(@path, "/members", "/invitations"), org: @org_id)} id="members-invitations-link">{invitations_text(@open_invitations)}</a>
              </p>

              <table id="members-table" class="tbl">
                <thead>
                  <tr>
                    <th scope="col">{gettext("Name")}</th>
                    <th scope="col">{gettext("Email")}</th>
                    <th scope="col">{gettext("Role")}</th>
                    <th scope="col">{gettext("Status")}</th>
                    <th scope="col"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={row <- @people} class="member-row" id={"member-#{row.membership.id}"}>
                    <td class="member-name">{name(row)}</td>
                    <td class="member-email">{email(row)}</td>
                    <td class="member-role">
                      <.role_form
                        :if={manageable?(@can_admin, my_role(@acting_scope), row.membership) and active?(row.membership)}
                        membership={row.membership}
                        my_role={my_role(@acting_scope)}
                        path={@path}
                        org_id={@org_id}
                        user_id={@user_id}
                        mount={@samen_mount}
                      />
                      <span :if={not (manageable?(@can_admin, my_role(@acting_scope), row.membership) and active?(row.membership))}>{Samen.UI.Names.name(row.membership.role)}</span>
                    </td>
                    <td>
                      <span class={"status-pill status-#{status(row.membership)}"}>{Samen.UI.Names.name(status(row.membership))}</span>
                    </td>
                    <td>
                      <a
                        :if={manageable?(@can_admin, my_role(@acting_scope), row.membership)}
                        href={link_to(@path, org: @org_id, confirm: row.membership.id)}
                        class="btn"
                        id={"member-remove-#{row.membership.id}"}
                      >{gettext("Remove")}</a>
                      <span :if={row.membership.user_id == @user_id} class="member-self" style="color:var(--muted)">{gettext("you")}</span>
                    </td>
                  </tr>
                  <tr :if={@people_failed} id="members-unavailable">
                    <td colspan="5">
                      <.error_state class="members-error" body={Guard.message()} retry_event="retry_load" />
                    </td>
                  </tr>
                  <tr :if={@people == [] and not @people_failed}>
                    <td colspan="5" id="members-empty" style="color:var(--muted)">{gettext("There is nobody on this page of the list.")}</td>
                  </tr>
                </tbody>
              </table>

              <p :if={@next} style="margin-top:12px">
                <a href={link_to(@path, org: @org_id, after: @next)} class="btn" id="members-next">{gettext("Next page")}</a>
              </p>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  attr(:membership, :any, required: true)
  attr(:my_role, :any, required: true)
  attr(:path, :string, required: true)
  attr(:org_id, :string, required: true)
  attr(:user_id, :string, default: nil)
  attr(:mount, :any, required: true)

  defp role_form(assigns) do
    assigns = assign(assigns, :to, "#{assigns.path}/#{assigns.membership.id}/role")

    ~H"""
    <form id={"member-role-form-#{@membership.id}"} method="post" action={@to} style="display:inline">
      <.hidden to={@to} org_id={@org_id} user_id={@user_id} from={@membership.role} mount={@mount} />
      <select name="role" id={"member-role-#{@membership.id}"} aria-label={gettext("Role")}>
        <option :for={role <- Role.all()} :if={Role.may_manage?(@my_role, role)} value={role} selected={role == @membership.role}>{Samen.UI.Names.name(role)}</option>
      </select>
      <button type="submit" class="btn" id={"member-role-save-#{@membership.id}"}>{gettext("Change role")}</button>
    </form>
    """
  end

  attr(:row, :any, required: true)
  attr(:path, :string, required: true)
  attr(:org_id, :string, required: true)
  attr(:user_id, :string, default: nil)
  attr(:mount, :any, required: true)

  defp confirm_card(assigns) do
    assigns = assign(assigns, :to, "#{assigns.path}/#{assigns.row.membership.id}/remove")

    ~H"""
    <div id="member-confirm" class="card" style="padding:16px;margin-bottom:16px">
      <h3>{gettext("Remove %{name} from this organisation?", name: name(@row))}</h3>
      <p style="color:var(--muted)">
        {gettext("They lose access here at once, their API keys here stop working for good, and open invitations to their address are withdrawn. What they made stays, their other organisations are not touched, and you can invite them again.")}
      </p>
      <form id="member-remove-form" method="post" action={@to} style="display:inline">
        <.hidden to={@to} org_id={@org_id} user_id={@user_id} from={@row.membership.role} mount={@mount} />
        <button type="submit" class="btn" id="member-remove-confirm">{gettext("Remove")}</button>
      </form>
      <a href={link_to(@path, org: @org_id)} class="btn" id="member-remove-cancel">{gettext("Cancel")}</a>
    </div>
    """
  end

  attr(:to, :string, required: true)
  attr(:org_id, :string, required: true)
  attr(:user_id, :string, default: nil)
  attr(:from, :any, required: true)
  attr(:mount, :any, required: true)

  # `user` names the person of a disarmed dev page (`?user=`); an armed host never reads it.
  defp hidden(assigns) do
    ~H"""
    <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@to)} />
    <input type="hidden" name="org" value={@org_id} />
    <input type="hidden" name="from" value={@from} />
    <input :if={CurrentOrg.param_trust_disarmed?(@mount) and @user_id} type="hidden" name="user" value={@user_id} />
    """
  end

  defp my_role(%Samen.Scope{actor: %{role: role}}), do: role
  # a replayed page holds no scope: it shows the list without its controls
  defp my_role(_scope), do: nil

  defp manageable?(can_admin, my_role, membership), do: can_admin == true and Role.may_manage?(my_role, membership.role)
  defp active?(membership), do: Core.standing(membership.status) == :active
  defp status(membership), do: Core.standing(membership.status)

  defp name(%{user: %{full_name: name}}), do: Render.render_name(name)
  defp name(_row), do: "—"
  defp email(%{user: %{emails: emails}}), do: Render.render_email(emails)
  defp email(_row), do: "—"

  defp invitations_text(1), do: gettext("1 open invitation")
  defp invitations_text(n) when is_integer(n) and n > 0, do: gettext("%{count} open invitations", count: n)
  defp invitations_text(0), do: gettext("No open invitations. Invite somebody")
  defp invitations_text(_unknown), do: gettext("Invitations")

  defp link_to(path, params) do
    "#{path}?#{params |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> URI.encode_query()}"
  end
end
