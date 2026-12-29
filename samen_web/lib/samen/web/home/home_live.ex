defmodule Samen.Web.Home.HomeLive do
  @moduledoc false
  # The page a person lands on after signing in (`GET /home`, mounted by `Samen.Web.Router.samen_home_routes/2`).
  #
  # It names the person's own organisation, the person, and the role they hold there. It is server-rendered HTML
  # that reads the same with and without JavaScript (the dead render is the whole page), and it is the tenant
  # plane's own surface: behind the same gate as every tenant mount (`{Samen.Web.TenantAuthz, :require_tenant}`), so
  # signed out on an enforcing host it is a redirect to the login page and nothing about any organisation is read.
  #
  # ## Which organisation, which person
  #
  # The organisation resolves through `Samen.Web.CurrentOrg` (an explicit `?org=` only selects among the
  # organisations the person belongs to once sign-in is enforced), the person and the role through
  # `Samen.Web.TenantActor` and the settings read layer: the membership role as it is now, never a fixed default.
  # A person who belongs to no organisation sees that said plainly, with no data.
  #
  # ## The operator console
  #
  # A person who is a member of the operator organisation (the id `config otp_app, :operator_org_id` names) and whom the
  # app's operator authority accepts is sent to the console (`/operator/accounts`) when that is the only organisation they
  # belong to, so the first operator lands there after signing in. A person who belongs to the operator organisation and
  # to others keeps their own workspace here, and the page carries a link to the console. Nobody else sees the console
  # anywhere on this page.
  #
  # ## Setup first
  #
  # An administrator (admin rank or above) of an organisation whose setup is not finished is sent to the setup
  # wizard (`:onboarding_path` label, `/onboarding`). "Finished" is the fact the wizard itself records,
  # `Org.onboarded_at` (`Samen.Web.Onboarding.needed?/3` reads the same column); a member below admin rank is not
  # sent anywhere: setup is not theirs to do.
  #
  # ## The person's name is a vault-routed field
  #
  # It is read through `Samen.Web.Settings.Reads.get_user_result/3`, which resolves it on the plane of the scope
  # (clear on the tenant plane, a `%Samen.Masked{}` that renders `••••` anywhere else). This module never
  # reveals, and never builds a mask of its own.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount
  alias Samen.Web.Onboarding
  alias Samen.Web.Settings.Profile
  alias Samen.Web.Settings.Reads
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @default_onboarding_path "/onboarding"
  @console_path "/operator/accounts"

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session, account: false)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    console = console(mount, session)
    org_id = mount |> CurrentOrg.resolve(params, session) |> prefer_tenant(console, mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    # Mount only names who and which organisation; `handle_params/3` (which always follows, on the dead render and
    # on the connected mount) is the one place the page is loaded.
    {:ok,
     socket
     |> assign(org_id: org_id, user_id: user_id, signed_in?: signed_in?(socket), loaded?: false)
     |> assign(console: console)
     |> assign(orgs_read: orgs_read(mount, org_id, session))
     |> blank()}
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{console: :only}} = socket),
    do: {:noreply, push_navigate(socket, to: @console_path)}

  def handle_params(params, _uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    user_id = Reads.reresolve_user(socket, params, org_id)
    socket = load(socket, org_id, user_id)

    if socket.assigns.setup_due? do
      {:noreply, push_navigate(socket, to: onboarding_path(socket.assigns.samen_mount, org_id))}
    else
      {:noreply, socket}
    end
  end

  # A person in the operator organisation and in others, who named no organisation, lands in one of their others: the
  # console is one link away, and which of two organisations comes "first" is not a matter of the clock.
  defp prefer_tenant(org_id, :also, mount, params, session) do
    if org_id == Samen.Web.Operator.configured_org_id(mount) and is_nil(params["org"]) and is_nil(session[CurrentOrg.session_key()]) do
      mount |> CurrentOrg.authorized_orgs(session) |> Enum.find(org_id, &(&1 != org_id))
    else
      org_id
    end
  end

  defp prefer_tenant(org_id, _console, _mount, _params, _session), do: org_id

  # `:only` (the operator organisation is the person's only one), `:also` (it is one of several) or `:none`: asked only when
  # the app names an operator organisation, and only a person the app's operator authority accepts is ever `:only` / `:also`.
  defp console(mount, session) do
    with operator_org when is_binary(operator_org) <- Samen.Web.Operator.configured_org_id(mount),
         otp_app when not is_nil(otp_app) <- Samen.Web.Operator.otp_app(mount),
         [_ | _] = orgs <- CurrentOrg.authorized_orgs(mount, session),
         true <- operator_org in orgs,
         role when not is_nil(role) <-
           Samen.Web.Operator.Authz.app_role(otp_app, Samen.Web.Operator.Authz.principal_id(mount, session)) do
      if orgs == [operator_org], do: :only, else: :also
    else
      _ -> :none
    end
  end

  # With no organisation resolved on an enforcing host, was that "the person has none" or "we could not tell"? The
  # read of the person's organisations answers (`CurrentOrg.authorized_orgs_result/2`); anything but an empty list that
  # was read successfully is the error state. Not asked when an organisation resolved, or when sign-in is not enforced.
  defp orgs_read(mount, nil, session) do
    if CurrentOrg.tenant_gate_armed?(mount), do: CurrentOrg.authorized_orgs_result(mount, session), else: {:ok, []}
  end

  defp orgs_read(_mount, _org_id, _session), do: {:ok, []}

  # A person signed in with an authenticated principal (a spine credential or the legacy user key); the development
  # posture's `?user=` leg is not "signed in".
  defp signed_in?(socket), do: match?({kind, _id} when kind in [:credential, :user], socket.assigns[:principal_ref])

  defp blank(socket),
    do: assign(socket, org: nil, person_name: nil, role: nil, setup_due?: false, load_error: nil, acting_scope: nil, actor_state: :ok)

  @doc false
  def load(socket, org_id, user_id) do
    socket = socket |> blank() |> assign(org_id: org_id, user_id: user_id, loaded?: true)

    if is_nil(org_id) do
      socket
    else
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> read(socket, org_id, user_id)
        {:refused, socket} -> socket
      end
    end
  end

  # The page's three facts, each read under the acting scope. A FAILED read is the error state (retry), never an
  # empty page that reads as "you have no organisation".
  defp read(socket, org_id, user_id) do
    mount = socket.assigns.samen_mount
    scope = socket.assigns.acting_scope
    # On an enforcing host the person is the RESOLVED actor (one principal for the org and the role); the id the
    # mount derived from the session keys is the not-enforcing posture's answer.
    user_id = if Map.get(scope.actor, :resolved), do: scope.actor.id, else: user_id

    with {:ok, org} <- found(Onboarding.org_result(mount, scope, org_id)),
         {:ok, role} <- membership_role(mount, scope, user_id, org_id),
         {:ok, name} <- person_name(mount, scope, user_id) do
      assign(socket,
        org: org,
        role: role,
        person_name: name,
        user_id: user_id,
        setup_due?: setup_due?(mount, scope, org_id, role)
      )
    else
      :unavailable -> assign(socket, load_error: Samen.Web.Reads.Guard.message())
      :none -> socket
    end
  end

  defp found({:ok, org}), do: {:ok, org}
  defp found({:error, :not_found}), do: :none
  defp found({:error, :unavailable}), do: :unavailable

  # No user resolved for this organisation (a person looking at an organisation they hold no membership in, on a
  # host that does not enforce sign-in) is a page with the organisation and no person; a failed lookup is the error state.
  defp membership_role(_mount, _scope, nil, _org_id), do: {:ok, nil}

  defp membership_role(mount, scope, user_id, org_id) do
    case Reads.current_membership_result(mount, scope, user_id, org_id) do
      {:ok, %{role: role}} -> {:ok, role}
      {:error, :not_found} -> {:ok, nil}
      {:error, :unavailable} -> :unavailable
    end
  end

  defp person_name(_mount, _scope, nil), do: {:ok, nil}

  defp person_name(mount, scope, user_id) do
    case Reads.get_user_result(mount, scope, user_id) do
      {:ok, user} -> {:ok, Profile.display_name(user)}
      {:error, :not_found} -> {:ok, nil}
      {:error, :unavailable} -> :unavailable
    end
  end

  # The wizard is offered by `Onboarding.needed?/3` (the fact it records); it is an administrator's to do.
  defp setup_due?(_mount, _scope, _org_id, nil), do: false

  defp setup_due?(mount, scope, org_id, role),
    do: Samen.Scope.Role.at_least?(role, :admin) and Onboarding.needed?(mount, scope, org_id)

  # The setup wizard, naming the organisation that needs it (URL-encoded), so it opens that one.
  defp onboarding_path(mount, org_id),
    do: "#{Mount.label(mount, :onboarding_path, @default_onboarding_path)}?org=#{URI.encode_www_form(org_id)}"

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(socket), do: blank(socket)

  @impl true
  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="home" class="wrap" style="max-width:560px;margin:60px auto">
      <%= cond do %>
        <% is_nil(@org_id) and @orgs_read != {:ok, []} -> %>
          <.error_state class="home-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
        <% is_nil(@org_id) -> %>
          <.no_workspace signed_in?={@signed_in?} mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Home")} nothing={gettext("there is nothing to show here")} />
        <% @load_error != nil -> %>
          <.error_state class="home-error" body={@load_error} retry_event="retry_load" />
        <% is_nil(@org) -> %>
          <.no_workspace signed_in?={@signed_in?} mount={@samen_mount} />
        <% true -> %>
          <div id="home-summary" class="card" style="padding:28px 24px">
            <p style="margin:0 0 4px;color:var(--muted);font-size:13px">{if @signed_in?, do: gettext("Your workspace"), else: gettext("A development view of")}</p>
            <h1 id="home-org" style="margin:0 0 18px;font-size:24px">{@org.name}</h1>
            <dl style="margin:0">
              <div :if={@person_name} style="margin:0 0 8px">
                <dt style="display:inline;color:var(--muted)">{if @signed_in?, do: gettext("Signed in as"), else: gettext("Person")}</dt>
                <dd id="home-person" style="display:inline;margin:0 0 0 6px;font-weight:600">{@person_name}</dd>
              </div>
              <div :if={@role} style="margin:0">
                <dt style="display:inline;color:var(--muted)">{gettext("Role")}</dt>
                <dd id="home-role" style="display:inline;margin:0 0 0 6px;font-weight:600">{Samen.UI.Names.name(@role)}</dd>
              </div>
            </dl>
            <nav :if={surface_links(@samen_mount, @org_id) != []} id="home-modules" aria-label={gettext("Your workspace")} style="margin-top:18px">
              <p style="margin:0 0 6px;color:var(--muted);font-size:13px">{gettext("Go to")}</p>
              <a :for={{label, href} <- surface_links(@samen_mount, @org_id)} href={href} style="display:inline-block;margin:0 12px 6px 0">{label}</a>
            </nav>
            <p :if={assigns[:console] == :also} style="margin:18px 0 0"><a id="home-console" href="/operator/accounts">{gettext("Operator console")}</a></p>
            <div style="margin-top:18px"><.sign_out_form mount={@samen_mount} /></div>
          </div>
      <% end %>
    </div>
    """
  end

  attr :signed_in?, :boolean, required: true
  attr :mount, :any, default: nil

  defp no_workspace(assigns) do
    ~H"""
    <div id="home-no-workspace" class="card" style="padding:28px 24px">
      <h1 :if={@signed_in?} style="margin:0 0 6px;font-size:22px">{gettext("You're signed in")}</h1>
      <p style="margin:0 0 14px;color:var(--muted)">{gettext("No workspace is linked to this account yet.")}</p>
      <Samen.Web.SuspendedHint.suspended_hint />
      <.sign_out_form mount={@mount} />
    </div>
    """
  end
end
